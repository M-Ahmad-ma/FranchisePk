#!/usr/bin/env bash
#
# Build and validate an unsigned, sideload-ready iOS IPA.
#
# Run on macOS with Xcode and CocoaPods installed:
#   ./scripts/ios-test-ipa.sh            # build + package + validate
#   ./scripts/ios-test-ipa.sh --skip-build  # validate the existing archive
#
# No Apple Developer account is required for this build. The resulting IPA is
# unsigned and must be re-signed by a sideloading tool (Sideloadly / AltStore)
# using your free Apple ID, or by a paid developer certificate.

set -euo pipefail

SCHEME="FranchiseHub"
PRODUCT_APP="franchisepakistan.app"
EXPECTED_BUNDLE_ID="com.franchisepakistan"
EXPECTED_DISPLAY_NAME="Franchise Pakistan"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
IOS_DIR="$ROOT_DIR/ios"
WORKSPACE="$IOS_DIR/$SCHEME.xcworkspace"
BUILD_DIR="$ROOT_DIR/build/ios-test-ipa"
ARCHIVE_PATH="$BUILD_DIR/$SCHEME.xcarchive"
BUILD_LOG="$BUILD_DIR/xcodebuild.log"
IPA_PATH="$BUILD_DIR/$SCHEME-unsigned.ipa"

SKIP_BUILD=0

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]

Builds a Release iOS archive with code signing disabled, packages it into an
unsigned IPA for sideload testing, then unpacks and validates the result.

Options:
  --skip-build   Reuse the existing archive; only repackage and validate
  -h, --help     Show this help

Output: $IPA_PATH
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --skip-build) SKIP_BUILD=1 ;;
    -h|--help) usage; exit 0 ;;
    *) printf 'Unknown option: %s\n\n' "$1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

if [ -t 1 ]; then
  BLUE='\033[1;34m'; GREEN='\033[1;32m'; RED='\033[1;31m'; YELLOW='\033[1;33m'; RESET='\033[0m'
else
  BLUE=''; GREEN=''; RED=''; YELLOW=''; RESET=''
fi

info() { printf "${BLUE}==>${RESET} %s\n" "$*"; }
ok()   { printf "${GREEN}  ✓${RESET} %s\n" "$*"; }
warn() { printf "${YELLOW}  !${RESET} %s\n" "$*"; }
fail() { printf "${RED}  ✗${RESET} %s\n" "$*"; }
die()  { printf "${RED}error:${RESET} %s\n" "$*" >&2; exit 1; }

# ---------------------------------------------------------------- prerequisites
if [ "$(uname -s)" != "Darwin" ]; then
  die "iOS builds require macOS with Xcode. Run this script on your Mac (current OS: $(uname -s))."
fi

command -v xcodebuild >/dev/null 2>&1 || \
  die "xcodebuild not found. Install Xcode from the App Store and run: sudo xcode-select -s /Applications/Xcode.app"
xcodebuild -version | head -1 || true

command -v node >/dev/null 2>&1 || die "node not found in PATH. Install Node.js >= 22.11."
NODE_VERSION="$(node -v | sed 's/^v//')"
NODE_MAJOR="${NODE_VERSION%%.*}"
if [ "${NODE_MAJOR:-0}" -lt 22 ]; then
  die "Node.js >= 22.11 is required (found v$NODE_VERSION)."
fi
ok "Node v$NODE_VERSION"

for tool in plutil lipo zip unzip codesign; do
  command -v "$tool" >/dev/null 2>&1 || die "Required tool '$tool' not found."
done

if [ "$SKIP_BUILD" -eq 0 ] && [ ! -d "$WORKSPACE" ]; then
  die "Missing $WORKSPACE. Run 'cd ios && pod install' (or 'bundle exec pod install') first."
fi

mkdir -p "$BUILD_DIR"

# ------------------------------------------------------------------- build IPAs
if [ "$SKIP_BUILD" -eq 0 ]; then
  info "Building unsigned Release archive (no Apple Developer account needed)..."
  rm -rf "$ARCHIVE_PATH" "$BUILD_DIR/DerivedData" "$BUILD_DIR/Payload" "$IPA_PATH"

  if ! (cd "$IOS_DIR" && xcodebuild \
      -workspace "$WORKSPACE" \
      -scheme "$SCHEME" \
      -configuration Release \
      -sdk iphoneos \
      -destination "generic/platform=iOS" \
      -derivedDataPath "$BUILD_DIR/DerivedData" \
      -archivePath "$ARCHIVE_PATH" \
      archive \
      CODE_SIGNING_ALLOWED=NO \
      CODE_SIGNING_REQUIRED=NO) > "$BUILD_LOG" 2>&1; then
    tail -n 40 "$BUILD_LOG" >&2 || true
    die "xcodebuild failed. Full log: $BUILD_LOG"
  fi
  ok "Archive built: $ARCHIVE_PATH"
else
  info "Skipping build (--skip-build); using existing archive."
fi

[ -d "$ARCHIVE_PATH" ] || die "Archive not found: $ARCHIVE_PATH"

SRC_APP="$ARCHIVE_PATH/Products/Applications/$PRODUCT_APP"
if [ ! -d "$SRC_APP" ]; then
  ls -la "$ARCHIVE_PATH/Products/Applications" >&2 || true
  die "Expected app not found at $SRC_APP (check PRODUCT_NAME in Xcode)."
fi

# --------------------------------------------------------------- package the IPA
info "Packaging IPA..."
PAYLOAD_DIR="$BUILD_DIR/Payload"
rm -rf "$PAYLOAD_DIR" "$IPA_PATH"
mkdir -p "$PAYLOAD_DIR"
cp -R "$SRC_APP" "$PAYLOAD_DIR/"
(cd "$BUILD_DIR" && zip -qr "$IPA_PATH" Payload)
ok "IPA packaged: $IPA_PATH"

# ------------------------------------------------------------------ validate IPA
info "Validating IPA..."
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/ios-ipa-check.XXXXXX")"
cleanup() { rm -rf "$TMP_DIR"; }
trap cleanup EXIT

unzip -q "$IPA_PATH" -d "$TMP_DIR" || die "Could not unzip IPA."
APP_DIR="$TMP_DIR/Payload/$PRODUCT_APP"
if [ ! -d "$APP_DIR" ]; then
  die "IPA does not contain Payload/$PRODUCT_APP."
fi

FAILURES=0
PLIST="$APP_DIR/Info.plist"

plist_value() {
  /usr/libexec/PlistBuddy -c "Print :$1" "$PLIST" 2>/dev/null || true
}

if plutil -lint "$PLIST" >/dev/null 2>&1; then
  ok "Info.plist is valid"
else
  fail "Info.plist is invalid"
  FAILURES=$((FAILURES + 1))
fi

BUNDLE_ID="$(plist_value CFBundleIdentifier)"
if [ "$BUNDLE_ID" = "$EXPECTED_BUNDLE_ID" ]; then
  ok "Bundle ID: $BUNDLE_ID"
else
  fail "Bundle ID is '$BUNDLE_ID' (expected '$EXPECTED_BUNDLE_ID')"
  FAILURES=$((FAILURES + 1))
fi

DISPLAY_NAME="$(plist_value CFBundleDisplayName)"
if [ "$DISPLAY_NAME" = "$EXPECTED_DISPLAY_NAME" ]; then
  ok "Display name: $DISPLAY_NAME"
else
  fail "Display name is '$DISPLAY_NAME' (expected '$EXPECTED_DISPLAY_NAME')"
  FAILURES=$((FAILURES + 1))
fi

VERSION="$(plist_value CFBundleShortVersionString)"
BUILD_NUMBER="$(plist_value CFBundleVersion)"
ok "Version: ${VERSION:-unknown} (build ${BUILD_NUMBER:-unknown})"

PHOTO_PERMISSION="$(plist_value NSPhotoLibraryUsageDescription)"
if [ -n "$PHOTO_PERMISSION" ]; then
  ok "NSPhotoLibraryUsageDescription present"
else
  fail "NSPhotoLibraryUsageDescription is missing (photo picker will crash on iOS)"
  FAILURES=$((FAILURES + 1))
fi

EXEC_NAME="$(plist_value CFBundleExecutable)"
EXEC_PATH="$APP_DIR/$EXEC_NAME"
if [ -n "$EXEC_NAME" ] && [ -x "$EXEC_PATH" ]; then
  ok "Executable: $EXEC_NAME"

  ARCHS="$(lipo -archs "$EXEC_PATH" 2>/dev/null || true)"
  case " $ARCHS " in
    *" arm64 "*)
      ok "Architectures: $ARCHS"
      ;;
    *)
      fail "IPA must contain arm64 (found: ${ARCHS:-none})"
      FAILURES=$((FAILURES + 1))
      ;;
  esac
else
  fail "Executable missing or not executable (CFBundleExecutable='$EXEC_NAME')"
  FAILURES=$((FAILURES + 1))
fi

if [ -s "$APP_DIR/main.jsbundle" ]; then
  JS_SIZE="$(du -h "$APP_DIR/main.jsbundle" | cut -f1)"
  ok "Embedded JS bundle: main.jsbundle ($JS_SIZE)"
else
  fail "main.jsbundle is missing — the Release JS bundle was not embedded"
  FAILURES=$((FAILURES + 1))
fi

if codesign -dv "$APP_DIR" >/dev/null 2>&1; then
  warn "Bundle has a code signature (expected unsigned); sideload tools can still re-sign it."
else
  ok "Bundle is unsigned (expected for a sideload build)"
fi

IPA_SIZE="$(du -h "$IPA_PATH" | cut -f1)"

echo
if [ "$FAILURES" -gt 0 ]; then
  die "$FAILURES validation check(s) failed. IPA left at: $IPA_PATH"
fi

info "All checks passed."
printf '  IPA: %s (%s)\n' "$IPA_PATH" "$IPA_SIZE"
printf '  App: %s\n' "$PRODUCT_APP"

cat <<EOF

Next steps to test on a physical iPhone without a paid Apple account:
  1. Install Sideloadly (https://sideloadly.io) or AltStore on macOS/Windows.
  2. Connect your iPhone and drag in: $IPA_PATH
  3. Sign in with your free Apple ID and start the sideload.
  4. Enable Developer Mode on iOS 16+: Settings > Privacy & Security > Developer Mode.
  5. Trust your certificate on the iPhone: Settings > General > VPN & Device Management.
  6. Free-account apps expire after 7 days (max 3 apps at a time); re-sideload to renew.

For a signed development build instead: open ios/FranchiseHub.xcworkspace in
Xcode, choose your Personal Team under Signing & Capabilities, and press Run.
EOF
