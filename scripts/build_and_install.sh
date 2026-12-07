#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="TypeFlow"
BUILD_APP="$ROOT_DIR/build/${APP_NAME}.app"
INSTALL_DIR="$HOME/Library/Input Methods"
INSTALL_APP="$INSTALL_DIR/${APP_NAME}.app"
CACHE_DIR="${TMPDIR:-/tmp}/typeflow-module-cache"
BUILD_ONLY=false

if [[ "${1:-}" == "--build-only" ]]; then
  BUILD_ONLY=true
fi

echo "==> [1/4] Compiling ${APP_NAME} (release)..."
mkdir -p "$ROOT_DIR/build" "$CACHE_DIR"
BIN_PATH="$ROOT_DIR/build/${APP_NAME}"
SDK_PATH="$(xcrun --show-sdk-path)"

CLANG_MODULE_CACHE_PATH="$CACHE_DIR" swiftc \
  -O \
  -swift-version 5 \
  -module-name "$APP_NAME" \
  -sdk "$SDK_PATH" \
  -target arm64-apple-macosx14.0 \
  -module-cache-path "$CACHE_DIR" \
  -framework AppKit \
  -framework SwiftUI \
  -framework InputMethodKit \
  -framework Carbon \
  "$ROOT_DIR"/Sources/TypeFlow/*.swift \
  -o "$BIN_PATH"

echo "==> [2/4] Assembling ${BUILD_APP}..."
rm -rf "$BUILD_APP"
mkdir -p "$BUILD_APP/Contents/MacOS" "$BUILD_APP/Contents/Resources"
mv "$BIN_PATH" "$BUILD_APP/Contents/MacOS/${APP_NAME}"
cp "$ROOT_DIR/Resources/Info.plist" "$BUILD_APP/Contents/Info.plist"
if [[ -f "$ROOT_DIR/Resources/icon.png" ]]; then
  cp "$ROOT_DIR/Resources/icon.png" "$BUILD_APP/Contents/Resources/icon.png"
fi

echo "==> [3/4] Ad-hoc code signing..."
codesign --force --deep --sign - "$BUILD_APP"

if [[ "$BUILD_ONLY" == "true" ]]; then
  echo "==> Done! App bundle ready at: $BUILD_APP"
  exit 0
fi

echo "==> [4/4] Installing to ${INSTALL_APP}..."
mkdir -p "$INSTALL_DIR"
rm -rf "$INSTALL_APP"
cp -R "$BUILD_APP" "$INSTALL_APP"
pkill -x "$APP_NAME" 2>/dev/null || true

echo ""
echo "✅ ${APP_NAME} 已安装到: ${INSTALL_APP}"
echo "首次安装请前往：系统设置 → 键盘 → 输入法（编辑）→ 左下角「+」→ 简体中文 → 添加「TypeFlow」"
echo "若列表中暂未刷新，请注销并重新登录一次 macOS（系统机制要求首次加载新 IMK）。"
