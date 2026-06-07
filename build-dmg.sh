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
swift build -c release --arch arm64 2>/dev/null || swift build -c release --arch x86_64 2>/dev/null || swift build -c release

BINARY=$(find "$BUILD_DIR" -name "$APP_NAME" -type f -perm +111 2>/dev/null | head -1)
if [ -z "$BINARY" ]; then
  BINARY=$(find "$BUILD_DIR" -name "$APP_NAME" -type f 2>/dev/null | head -1)
fi
if [ -z "$BINARY" ]; then
  echo "ERROR: Could not find built binary."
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
