#!/usr/bin/env zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/.native_build"
DIST_DIR="$ROOT_DIR/dist"

RAW_VERSION="${1:-v1.0.1}"
if [[ "$RAW_VERSION" == v* ]]; then
    VERSION_TAG="$RAW_VERSION"
    SEMVER="${RAW_VERSION#v}"
else
    VERSION_TAG="v${RAW_VERSION}"
    SEMVER="$RAW_VERSION"
fi

APP_NAME="EverythingMac"
APP_BUNDLE="$DIST_DIR/${APP_NAME}.app"
DMG_NAME="${APP_NAME}-${VERSION_TAG}.dmg"
DMG_PATH="$DIST_DIR/$DMG_NAME"
STAGING_DIR="$BUILD_DIR/dmg_staging"

echo "========================================================"
echo "  Packaging ${APP_NAME} ${VERSION_TAG} Release DMG"
echo "========================================================"

# 1. Build latest Release app & CLI
APP_VERSION="$SEMVER" /bin/zsh "$ROOT_DIR/scripts/build_app.sh"

# 2. Prepare clean DMG staging directory
echo "==> Preparing DMG staging directory..."
rm -rf "$STAGING_DIR"
mkdir -p "$STAGING_DIR/CLI"

/usr/bin/ditto "$APP_BUNDLE" "$STAGING_DIR/${APP_NAME}.app"
ln -s /Applications "$STAGING_DIR/Applications"

cp "$DIST_DIR/es" "$STAGING_DIR/CLI/es"
chmod +x "$STAGING_DIR/CLI/es"
cat > "$STAGING_DIR/CLI/INSTALL_CLI.txt" << EOF
EverythingMac 命令行工具 (es) ${VERSION_TAG} 安装说明
==================================================

1. 先将 EverythingMac.app 拖入 Applications（应用程序）目录。
2. 如需在终端任意位置使用 es 命令，可执行以下软链命令：

   sudo ln -sf /Applications/EverythingMac.app/Contents/MacOS/es /usr/local/bin/es

3. 验证版本：

   es --version
   es --stat
EOF

cp "$ROOT_DIR/README.md" "$STAGING_DIR/README.md"

# Apply custom volume icon if SetFile is present
ICON_SRC="$APP_BUNDLE/Contents/Resources/AppIcon.icns"
SETFILE_BIN="/Library/Developer/CommandLineTools/usr/bin/SetFile"
if [[ -f "$ICON_SRC" ]]; then
    cp "$ICON_SRC" "$STAGING_DIR/.VolumeIcon.icns"
    if [[ -x "$SETFILE_BIN" ]]; then
        "$SETFILE_BIN" -c icnC "$STAGING_DIR/.VolumeIcon.icns" || true
        "$SETFILE_BIN" -a C "$STAGING_DIR" || true
    fi
fi

# 3. Create compressed UDZO DMG image
echo "==> Creating compressed DMG: $DMG_PATH..."
rm -f "$DMG_PATH" "${DMG_PATH}.sha256"

/usr/bin/hdiutil create \
    -volname "${APP_NAME} ${VERSION_TAG}" \
    -srcfolder "$STAGING_DIR" \
    -fs HFS+ \
    -ov \
    -format UDZO \
    -imagekey zlib-level=9 \
    "$DMG_PATH"

/usr/bin/codesign --force --sign - "$DMG_PATH" >/dev/null 2>&1 || true

# 4. Generate SHA-256 checksum
(cd "$DIST_DIR" && /usr/bin/shasum -a 256 "$DMG_NAME" > "${DMG_NAME}.sha256")
rm -rf "$STAGING_DIR"

echo ""
echo "DMG packaging complete!"
echo "  Version:  ${VERSION_TAG}"
echo "  DMG Path: ${DMG_PATH}"
echo "  SHA-256:  $(cat "${DMG_PATH}.sha256")"
