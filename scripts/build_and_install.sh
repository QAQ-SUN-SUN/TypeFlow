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

echo "==> [1/4] Compiling CRimeShim + ${APP_NAME} (release)..."
mkdir -p "$ROOT_DIR/build" "$CACHE_DIR"
BIN_PATH="$ROOT_DIR/build/${APP_NAME}"
SHIM_OBJ="$ROOT_DIR/build/rime_shim.o"
SDK_PATH="$(xcrun --show-sdk-path)"
ARCH="${TYPEFLOW_MACOS_ARCH:-arm64}"

clang -c -O2 -std=c11 \
  -arch "$ARCH" \
  -isysroot "$SDK_PATH" \
  -mmacosx-version-min=14.0 \
  -Wall -Wextra \
  -I "$ROOT_DIR/Sources/CRimeShim/include" \
  "$ROOT_DIR/Sources/CRimeShim/rime_shim.c" \
  -o "$SHIM_OBJ"

CLANG_MODULE_CACHE_PATH="$CACHE_DIR" swiftc \
  -O \
  -swift-version 5 \
  -module-name "$APP_NAME" \
  -sdk "$SDK_PATH" \
  -target "${ARCH}-apple-macosx14.0" \
  -module-cache-path "$CACHE_DIR" \
  -I "$ROOT_DIR/Sources/CRimeShim/include" \
  -framework AppKit \
  -framework SwiftUI \
  -framework InputMethodKit \
  -framework Carbon \
  "$SHIM_OBJ" \
  "$ROOT_DIR"/Sources/TypeFlow/*.swift \
  -o "$BIN_PATH"

echo "==> [2/4] Assembling ${BUILD_APP}..."
rm -rf "$BUILD_APP"
mkdir -p "$BUILD_APP/Contents/MacOS" "$BUILD_APP/Contents/Resources/rime" "$BUILD_APP/Contents/Frameworks"
mv "$BIN_PATH" "$BUILD_APP/Contents/MacOS/${APP_NAME}"
cp "$ROOT_DIR/Resources/Info.plist" "$BUILD_APP/Contents/Info.plist"
# Include both system input-switcher and app icons before signing.
cp "$ROOT_DIR/Resources/TypeFlowInputTemplate.tiff" "$ROOT_DIR/Resources/TypeFlow.icns" "$BUILD_APP/Contents/Resources/"
# macOS can retain the previous input-source URL until it refreshes its registry.
cp "$ROOT_DIR/Resources/TypeFlowTemplate.pdf" "$BUILD_APP/Contents/Resources/"

# Bundle Stage 1 unified Rime schema & config pack
if [[ -d "$ROOT_DIR/rime" ]]; then
  cp -R "$ROOT_DIR/rime/"*.yaml "$BUILD_APP/Contents/Resources/rime/" 2>/dev/null || true
fi

# Bundle optional pre-fetched rime-ice / n-gram assets if present
if [[ -d "$ROOT_DIR/build/rime-assets" ]]; then
  cp -R "$ROOT_DIR/build/rime-assets/"* "$BUILD_APP/Contents/Resources/rime/" 2>/dev/null || true
fi

# Bundle librime.1.dylib if available locally (pre-fetched or Homebrew)
for candidate in \
  "$ROOT_DIR/build/rime-deps/librime.1.dylib" \
  "/opt/homebrew/opt/librime/lib/librime.1.dylib" \
  "/usr/local/opt/librime/lib/librime.1.dylib"; do
  if [[ -f "$candidate" ]]; then
    echo "    Bundling librime from: $candidate"
    cp -L "$candidate" "$BUILD_APP/Contents/Frameworks/librime.1.dylib"
    break
  fi
done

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
# Refresh cached input-source metadata, including the icon URL used by Fn.
swift -module-cache-path "$CACHE_DIR" -e '
import Carbon
import Foundation
let app = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let result = TISRegisterInputSource(app as CFURL)
if result != noErr { print("TypeFlow 输入源刷新失败（\(result)），请注销并重新登录。") }
' "$INSTALL_APP"

echo ""
echo "✅ ${APP_NAME} 已安装到: ${INSTALL_APP}"
echo "首次安装请前往：系统设置 → 键盘 → 输入法（编辑）→ 左下角「+」→ 简体中文 → 添加「TypeFlow」"
echo "若列表中暂未刷新，请注销并重新登录一次 macOS（系统机制要求首次加载新 IMK）。"
