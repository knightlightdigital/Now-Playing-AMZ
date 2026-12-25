#!/usr/bin/env bash
set -euo pipefail

# Build, App Sandbox code-sign, and package "Now Playing AMZ" as a Mac App Store .pkg
# ready for upload via Apple Transporter or `xcrun altool`.
#
# Required environment variables:
#   APP_SIGN_IDENTITY        e.g. "Apple Distribution: Your Name (TEAMID1234)"
#                            (or "3rd Party Mac Developer Application: ...")
#   INSTALLER_SIGN_IDENTITY  e.g. "3rd Party Mac Developer Installer: Your Name (TEAMID1234)"
#   PROVISIONING_PROFILE     Path to your Mac App Store .provisionprofile file
#
# Optional environment variables:
#   APP_NAME                 Default: "Now Playing AMZ"
#   BUNDLE_ID                Default: "com.knightlightdigital.now-playing-amz"
#   APP_VERSION              Default: contents of ./VERSION (stripped of prerelease suffix for MAS)
#   APP_BUILD                Default: "1" (must strictly increment on each App Store Connect upload)

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"
PACKAGING_DIR="$ROOT_DIR/packaging"

DEFAULT_VERSION="2.0.0"
if [[ -f "$ROOT_DIR/VERSION" ]]; then
  # MAS CFBundleShortVersionString must be numeric (e.g. 2.0.0, no -beta.1 suffix)
  DEFAULT_VERSION="$(tr -d '[:space:]' < "$ROOT_DIR/VERSION" | sed 's/-.*$//')"
fi

APP_NAME="${APP_NAME:-Now Playing AMZ}"
BUNDLE_ID="${BUNDLE_ID:-com.knightlightdigital.now-playing-amz}"
APP_VERSION="${APP_VERSION:-$DEFAULT_VERSION}"
APP_BUILD="${APP_BUILD:-1}"
APP_SIGN_IDENTITY="${APP_SIGN_IDENTITY:-}"
INSTALLER_SIGN_IDENTITY="${INSTALLER_SIGN_IDENTITY:-}"
PROVISIONING_PROFILE="${PROVISIONING_PROFILE:-}"

UNIVERSAL=1

for arg in "$@"; do
  case "$arg" in
    --native-only)
      UNIVERSAL=0
      ;;
    -h|--help)
      echo "Usage: APP_SIGN_IDENTITY=\"Apple Distribution: ...\" INSTALLER_SIGN_IDENTITY=\"3rd Party Mac Developer Installer: ...\" PROVISIONING_PROFILE=\"/path/to/profile.provisionprofile\" $0 [--native-only]"
      exit 0
      ;;
    *)
      echo "Unknown option: $arg" >&2
      exit 1
      ;;
  esac
done

if [[ -z "$APP_SIGN_IDENTITY" ]]; then
  echo "Error: APP_SIGN_IDENTITY is required (e.g. 'Apple Distribution: ...')." >&2
  exit 1
fi

if [[ -z "$INSTALLER_SIGN_IDENTITY" ]]; then
  echo "Error: INSTALLER_SIGN_IDENTITY is required (e.g. '3rd Party Mac Developer Installer: ...')." >&2
  exit 1
fi

if [[ -z "$PROVISIONING_PROFILE" || ! -f "$PROVISIONING_PROFILE" ]]; then
  echo "Error: PROVISIONING_PROFILE must point to a valid Mac App Store .provisionprofile file." >&2
  exit 1
fi

# 1. Build universal native Swift .app bundle with embedded provisioning profile
BUILD_FLAGS=()
if [[ "$UNIVERSAL" -eq 1 ]]; then
  BUILD_FLAGS+=(--universal)
fi

APP_NAME="$APP_NAME" \
BUNDLE_ID="$BUNDLE_ID" \
APP_VERSION="$APP_VERSION" \
APP_BUILD="$APP_BUILD" \
PROVISIONING_PROFILE="$PROVISIONING_PROFILE" \
  "$ROOT_DIR/scripts/build-app.sh" "${BUILD_FLAGS[@]}"

BUNDLE="$DIST_DIR/${APP_NAME}.app"
PKG_PATH="$DIST_DIR/NowPlayingAMZ-${APP_VERSION}-build${APP_BUILD}-MAS.pkg"

# 2. Code-sign with App Sandbox entitlements for Mac App Store
echo "==> Signing main Swift executable for Mac App Store..."
codesign --force --timestamp \
  --entitlements "$PACKAGING_DIR/entitlements-app.plist" \
  --sign "$APP_SIGN_IDENTITY" \
  "$BUNDLE/Contents/MacOS/NowPlayingAMZ"

echo "==> Signing app bundle for Mac App Store..."
codesign --force --timestamp \
  --entitlements "$PACKAGING_DIR/entitlements-app.plist" \
  --sign "$APP_SIGN_IDENTITY" \
  "$BUNDLE"

echo "==> Verifying code signature..."
codesign --verify --deep --strict --verbose=2 "$BUNDLE"

# 3. Build signed installer .pkg for App Store Connect / Transporter
echo "==> Building Mac App Store installer package at $PKG_PATH..."
rm -f "$PKG_PATH"
productbuild \
  --component "$BUNDLE" /Applications \
  --sign "$INSTALLER_SIGN_IDENTITY" \
  "$PKG_PATH"

echo "==> Verifying package signature..."
pkgutil --check-signature "$PKG_PATH"

echo ""
echo "==> Mac App Store package ready for Transporter / App Store Connect:"
echo "    $PKG_PATH"
