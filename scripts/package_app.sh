#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

CONFIGURATION="${1:-release}"
APP_NAME="Furlr"
BUILD_DIR="$ROOT_DIR/build"
APP_BUNDLE="$BUILD_DIR/${APP_NAME}.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

if [[ -z "${CODESIGN_IDENTITY:-}" ]]; then
  AUTO_ID="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Furlr Local Dev|Apple Development|Developer ID Application/{print $2; exit}')"
  CODESIGN_IDENTITY="${AUTO_ID:--}"
fi

echo "==> Building ${APP_NAME} (${CONFIGURATION})..."
swift build -c "$CONFIGURATION" --product "$APP_NAME"
BIN_DIR="$(swift build -c "$CONFIGURATION" --show-bin-path)"
EXECUTABLE="$BIN_DIR/$APP_NAME"

if [[ ! -x "$EXECUTABLE" ]]; then
  echo "error: built executable not found at $EXECUTABLE" >&2
  exit 1
fi

ICON_FILE="$ROOT_DIR/Sources/Furlr/Resources/AppIcon.icns"
if [[ ! -f "$ICON_FILE" ]]; then
  echo "==> Generating AppIcon.icns..."
  swiftc -module-cache-path /tmp/cmc "$ROOT_DIR/scripts/generate_icon.swift" -o /tmp/furlr_generate_icon
  /tmp/furlr_generate_icon "$ICON_FILE"
fi

echo "==> Assembling ${APP_BUNDLE}..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$EXECUTABLE" "$MACOS_DIR/$APP_NAME"
chmod +x "$MACOS_DIR/$APP_NAME"
cp "$ROOT_DIR/Sources/Furlr/Resources/Info.plist" "$CONTENTS_DIR/Info.plist"
cp "$ICON_FILE" "$RESOURCES_DIR/AppIcon.icns"
printf 'APPL????' > "$CONTENTS_DIR/PkgInfo"

echo "==> Validating Info.plist..."
plutil -lint "$CONTENTS_DIR/Info.plist"

echo "==> Signing ${APP_BUNDLE} (identity: ${CODESIGN_IDENTITY})..."
codesign --force --deep --sign "$CODESIGN_IDENTITY" "$APP_BUNDLE"

echo "==> Verifying signature..."
codesign --verify --deep --strict "$APP_BUNDLE"

echo "==> Packaged successfully: ${APP_BUNDLE}"
ls -lh "$MACOS_DIR/$APP_NAME"
