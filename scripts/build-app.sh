#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="$ROOT_DIR/app"
BRIDGE_DIR="$ROOT_DIR/bridge"
DIST_DIR="$ROOT_DIR/dist"
CACHE_DIR="$ROOT_DIR/.cache"

APP_NAME="${APP_NAME:-Now Playing AMZ}"
BUNDLE_ID="${BUNDLE_ID:-now-playing-amz}"
APP_VERSION="${APP_VERSION:-1.0.1}"
APP_BUILD="${APP_BUILD:-1}"
NODE_VERSION="${NODE_VERSION:-22.14.0}"

UNIVERSAL=0

for arg in "$@"; do
  case "$arg" in
    --universal)
      UNIVERSAL=1
      ;;
    -h|--help)
      echo "Usage: $0 [--universal]"
      echo "  --universal  Build universal (arm64 + x86_64) Swift & Node binaries"
      exit 0
      ;;
    *)
      echo "Unknown option: $arg" >&2
      exit 1
      ;;
  esac
done

BUNDLE="$DIST_DIR/${APP_NAME}.app"

download_node_arch() {
  local arch="$1" # arm64 or x64
  local tarball="node-v${NODE_VERSION}-darwin-${arch}.tar.gz"
  local url="https://nodejs.org/dist/v${NODE_VERSION}/${tarball}"
  local out_dir="$CACHE_DIR/node/v${NODE_VERSION}/${arch}"
  local bin_path="$out_dir/bin/node"

  if [[ -x "$bin_path" ]]; then
    echo "$bin_path"
    return 0
  fi

  mkdir -p "$out_dir"
  echo "==> Downloading Node.js v${NODE_VERSION} (${arch})..." >&2
  curl -fL --progress-bar "$url" -o "$CACHE_DIR/node/${tarball}"
  tar -xzf "$CACHE_DIR/node/${tarball}" -C "$out_dir" --strip-components=1
  rm -f "$CACHE_DIR/node/${tarball}"
  chmod +x "$bin_path"
  echo "$bin_path"
}

generate_icns() {
  local svg_path="$1"
  local icns_out="$2"
  local tmp_dir
  tmp_dir="$(mktemp -d)"

  # Rasterize SVG at 1024x1024 via QuickLook
  qlmanage -t -s 1024 -o "$tmp_dir" "$svg_path" >/dev/null 2>&1 || true
  local base_png="$tmp_dir/$(basename "$svg_path").png"
  if [[ ! -f "$base_png" ]]; then
    echo "Warning: Could not rasterize $svg_path; skipping AppIcon.icns" >&2
    rm -rf "$tmp_dir"
    return 0
  fi

  local iconset="$tmp_dir/AppIcon.iconset"
  mkdir -p "$iconset"
  for size in 16 32 128 256 512; do
    sips -z "$size" "$size" "$base_png" --out "$iconset/icon_${size}x${size}.png" >/dev/null
    local dbl=$((size * 2))
    sips -z "$dbl" "$dbl" "$base_png" --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
  done

  iconutil -c icns "$iconset" -o "$icns_out"
  rm -rf "$tmp_dir"
}

echo "==> Installing bridge dependencies..."
(cd "$BRIDGE_DIR" && npm install --omit=dev --no-audit --no-fund)

echo "==> Building Swift release binary..."
if [[ "$UNIVERSAL" -eq 1 ]]; then
  (cd "$APP_DIR" && swift build -c release --arch arm64 --arch x86_64)
  BINARY="$APP_DIR/.build/apple/Products/Release/NowPlayingAMZ"
  if [[ ! -x "$BINARY" ]]; then
    BINARY="$(cd "$APP_DIR" && swift build -c release --arch arm64 --arch x86_64 --show-bin-path)/NowPlayingAMZ"
  fi
else
  (cd "$APP_DIR" && swift build -c release)
  BINARY="$APP_DIR/.build/release/NowPlayingAMZ"
fi

if [[ ! -x "$BINARY" ]]; then
  echo "Error: compiled binary not found at $BINARY" >&2
  exit 1
fi

echo "==> Assembling $BUNDLE..."
rm -rf "$BUNDLE"
mkdir -p "$BUNDLE/Contents/MacOS" "$BUNDLE/Contents/Resources/bridge" "$BUNDLE/Contents/Resources/node"

cp "$BINARY" "$BUNDLE/Contents/MacOS/NowPlayingAMZ"
chmod +x "$BUNDLE/Contents/MacOS/NowPlayingAMZ"

# Bundle standalone official Node.js runtime (avoids Homebrew dylib dependencies)
BUNDLED_NODE="$BUNDLE/Contents/Resources/node/node"
if [[ "$UNIVERSAL" -eq 1 ]]; then
  NODE_ARM64="$(download_node_arch arm64)"
  NODE_X64="$(download_node_arch x64)"
  echo "==> Creating universal Node.js binary..."
  lipo -create "$NODE_ARM64" "$NODE_X64" -output "$BUNDLED_NODE"
  chmod +x "$BUNDLED_NODE"
else
  HOST_ARCH="$(uname -m)"
  NODE_ARCH="arm64"
  [[ "$HOST_ARCH" == "x86_64" ]] && NODE_ARCH="x64"
  NODE_BIN="$(download_node_arch "$NODE_ARCH")"
  cp "$NODE_BIN" "$BUNDLED_NODE"
  chmod +x "$BUNDLED_NODE"
fi

# Copy bridge JS runtime into app bundle resources
rsync -a --exclude 'test' "$BRIDGE_DIR/" "$BUNDLE/Contents/Resources/bridge/"

# Generate AppIcon.icns from assets/icon.svg
ICON_PLIST_ENTRY=""
if [[ -f "$ROOT_DIR/assets/icon.svg" ]]; then
  generate_icns "$ROOT_DIR/assets/icon.svg" "$BUNDLE/Contents/Resources/AppIcon.icns"
  if [[ -f "$BUNDLE/Contents/Resources/AppIcon.icns" ]]; then
    ICON_PLIST_ENTRY=$'    <key>CFBundleIconFile</key>\n    <string>AppIcon</string>'
  fi
fi

cat > "$BUNDLE/Contents/Info.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>NowPlayingAMZ</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleDisplayName</key>
    <string>${APP_NAME}</string>
${ICON_PLIST_ENTRY}
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${APP_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${APP_BUILD}</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsLocalNetworking</key>
        <true/>
    </dict>
</dict>
</plist>
EOF

echo "==> Built: $BUNDLE"
echo "    Bundle ID: $BUNDLE_ID"
echo "    App Name:  $APP_NAME"
echo "    Node:      $("$BUNDLED_NODE" --version)"
echo "    Launch:    open \"$BUNDLE\""
