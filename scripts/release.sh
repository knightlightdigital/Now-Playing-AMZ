#!/usr/bin/env bash
set -euo pipefail

# Build, Developer ID code-sign (with App Sandbox + Hardened Runtime),
# package into a .dmg, notarize, and staple "Now Playing AMZ" for direct distribution.
#
# Required environment variables:
#   SIGN_IDENTITY   e.g. "Developer ID Application: Your Name (TEAMID1234)"
#   NOTARY_PROFILE  Keychain profile created via `xcrun notarytool store-credentials`
#                   (not required if --skip-notarize is passed)
#
# Optional environment variables:
#   APP_NAME        Default: "Now Playing AMZ"
#   BUNDLE_ID       Default: "com.knightlightdigital.now-playing-amz"
#   APP_VERSION     Default: contents of ./VERSION
#   APP_BUILD       Default: "1"

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"
PACKAGING_DIR="$ROOT_DIR/packaging"

DEFAULT_VERSION="2.0.0-beta.1"
if [[ -f "$ROOT_DIR/VERSION" ]]; then
  DEFAULT_VERSION="$(tr -d '[:space:]' < "$ROOT_DIR/VERSION")"
fi

APP_NAME="${APP_NAME:-Now Playing AMZ}"
BUNDLE_ID="${BUNDLE_ID:-com.knightlightdigital.now-playing-amz}"
APP_VERSION="${APP_VERSION:-$DEFAULT_VERSION}"
APP_BUILD="${APP_BUILD:-1}"
SIGN_IDENTITY="${SIGN_IDENTITY:-}"
NOTARY_PROFILE="${NOTARY_PROFILE:-}"

UNIVERSAL=1
SKIP_NOTARIZE=0

for arg in "$@"; do
  case "$arg" in
    --native-only)
      UNIVERSAL=0
      ;;
    --skip-notarize)
      SKIP_NOTARIZE=1
      ;;
    -h|--help)
      echo "Usage: SIGN_IDENTITY=\"Developer ID Application: ...\" NOTARY_PROFILE=\"AC_PASSWORD\" $0 [--native-only] [--skip-notarize]"
      exit 0
      ;;
    *)
      echo "Unknown option: $arg" >&2
      exit 1
      ;;
  esac
done

if [[ -z "$SIGN_IDENTITY" ]]; then
  echo "Error: SIGN_IDENTITY is required." >&2
  echo "Find your installed Developer ID certificate with:" >&2
  echo "  security find-identity -v -p codesigning" >&2
  exit 1
fi

if [[ "$SKIP_NOTARIZE" -eq 0 && -z "$NOTARY_PROFILE" ]]; then
  echo "Error: NOTARY_PROFILE is required (or pass --skip-notarize)." >&2
  echo "Store one-time notarization credentials with:" >&2
  echo "  xcrun notarytool store-credentials \"AC_PASSWORD\" --apple-id \"you@example.com\" --team-id \"YOURTEAMID\" --password \"app-specific-password\"" >&2
  exit 1
fi

# 1. Build native Swift app bundle
BUILD_FLAGS=()
if [[ "$UNIVERSAL" -eq 1 ]]; then
  BUILD_FLAGS+=(--universal)
fi

APP_NAME="$APP_NAME" BUNDLE_ID="$BUNDLE_ID" APP_VERSION="$APP_VERSION" APP_BUILD="$APP_BUILD" \
  "$ROOT_DIR/scripts/build-app.sh" "${BUILD_FLAGS[@]}"

BUNDLE="$DIST_DIR/${APP_NAME}.app"
DMG_PATH="$DIST_DIR/NowPlayingAMZ-${APP_VERSION}.dmg"

# 2. Code-sign with Hardened Runtime + App Sandbox entitlements + secure timestamp
echo "==> Signing main Swift executable..."
codesign --force --options runtime --timestamp \
  --entitlements "$PACKAGING_DIR/entitlements-app.plist" \
  --sign "$SIGN_IDENTITY" \
  "$BUNDLE/Contents/MacOS/NowPlayingAMZ"

echo "==> Signing app bundle..."
codesign --force --options runtime --timestamp \
  --entitlements "$PACKAGING_DIR/entitlements-app.plist" \
  --sign "$SIGN_IDENTITY" \
  "$BUNDLE"

echo "==> Verifying code signature..."
codesign --verify --deep --strict --verbose=2 "$BUNDLE"

# 3. Create drag-to-Applications DMG
echo "==> Creating DMG at $DMG_PATH..."
DMG_STAGING="$(mktemp -d)"
cp -R "$BUNDLE" "$DMG_STAGING/"
ln -s /Applications "$DMG_STAGING/Applications"
rm -f "$DMG_PATH"

hdiutil create \
  -volname "$APP_NAME" \
  -srcfolder "$DMG_STAGING" \
  -ov \
  -format UDZO \
  "$DMG_PATH"

rm -rf "$DMG_STAGING"

echo "==> Signing DMG..."
codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG_PATH"

# 4. Notarize & staple
if [[ "$SKIP_NOTARIZE" -eq 0 ]]; then
  echo "==> Submitting DMG for Apple notarization (this may take 1-3 minutes)..."
  xcrun notarytool submit "$DMG_PATH" \
    --keychain-profile "$NOTARY_PROFILE" \
    --wait

  echo "==> Stapling notarization ticket to DMG..."
  xcrun stapler staple "$DMG_PATH"
  xcrun stapler validate "$DMG_PATH"

  echo "==> Checking Gatekeeper assessment..."
  spctl -a -vvv -t open --context context:primary-signature "$DMG_PATH" || true
else
  echo "==> Skipping notarization (--skip-notarize)."
fi

echo ""
echo "==> Release ready for direct distribution:"
echo "    $DMG_PATH"
