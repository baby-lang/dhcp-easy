#!/bin/bash
set -e

PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
BUILD_DIR="$PROJECT_DIR/.build"
APP_NAME="DHCPEasy"
APP_BUNDLE="$APP_NAME.app"
DMG_NAME="DHCP-Easy"
STAGING="$PROJECT_DIR/staging"

echo "========================================="
echo "  DHCP Easy - Build & DMG Packager"
echo "========================================="
echo ""

cd "$PROJECT_DIR"

if [ ! -f "$PROJECT_DIR/icon/AppIcon.icns" ]; then
  echo "[0/6] Generating icon..."
  python3 "$PROJECT_DIR/generate-icon.py"
fi

echo "[1/6] Building release binary..."
# shellcheck disable=SC2086
swift build -c release ${SWIFT_BUILD_FLAGS:-}

BIN_DIR=$(swift build -c release ${SWIFT_BUILD_FLAGS:-} --show-bin-path)
BINARY="$BIN_DIR/$APP_NAME"
if [ ! -x "$BINARY" ]; then
  echo "ERROR: Could not find built release binary at $BINARY"
  exit 1
fi

echo "[2/6] Found binary: $BINARY"
echo "[3/6] Creating .app bundle..."
rm -rf "$STAGING"
mkdir -p "$STAGING/$APP_BUNDLE/Contents/MacOS"
mkdir -p "$STAGING/$APP_BUNDLE/Contents/Resources"
cp "$BINARY" "$STAGING/$APP_BUNDLE/Contents/MacOS/$APP_NAME"
chmod +x "$STAGING/$APP_BUNDLE/Contents/MacOS/$APP_NAME"
cp "$PROJECT_DIR/Resources/Info.plist" "$STAGING/$APP_BUNDLE/Contents/Info.plist"
cp "$PROJECT_DIR/icon/AppIcon.icns" "$STAGING/$APP_BUNDLE/Contents/Resources/AppIcon.icns"
printf "APPL????" > "$STAGING/$APP_BUNDLE/Contents/PkgInfo"

echo "[4/6] Signing..."
codesign --force --deep --sign - "$STAGING/$APP_BUNDLE" 2>/dev/null || echo "  Ad-hoc signing skipped"

echo "[5/6] Creating DMG..."
DMG_PATH="$PROJECT_DIR/$DMG_NAME.dmg"
rm -f "$DMG_PATH"
DMG_STAGING="$STAGING/dmg_contents"
mkdir -p "$DMG_STAGING"
cp -R "$STAGING/$APP_BUNDLE" "$DMG_STAGING/"
ln -s /Applications "$DMG_STAGING/Applications"
hdiutil create \
  -volname "$DMG_NAME" \
  -srcfolder "$DMG_STAGING" \
  -ov \
  -format UDZO \
  -imagekey zlib-level=9 \
  "$DMG_PATH" \
  2>/dev/null

echo "[6/6] Cleaning..."
rm -rf "$STAGING"

echo ""
echo "DMG created successfully:"
echo "$DMG_PATH"
ls -lh "$DMG_PATH"
