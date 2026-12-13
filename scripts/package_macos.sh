#!/usr/bin/env bash
# Build both executable slices and package the verified universal Rime runtime.
set -euo pipefail
cd "$(dirname "$0")/.."
tag="${1:-v$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)}"
[[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]
mkdir -p build/rime-deps build/vendor
archive=build/vendor/librime.tar.bz2
curl -fsSL --retry 3 https://github.com/rime/librime/releases/download/1.18.0/rime-1.18.0-macOS-universal.tar.bz2 -o "$archive"
echo "e82c4986b4efae96887d25097cbf712b6f47ab1cb27a36d4222dff9ff597568e  $archive" | shasum -a 256 -c -
tar -xjf "$archive" -C build/vendor
cp -L build/vendor/dist/lib/librime.1.dylib build/rime-deps/
for arch in arm64 x86_64; do
  TYPEFLOW_MACOS_ARCH="$arch" bash scripts/build_and_install.sh --build-only
  cp build/TypeFlow.app/Contents/MacOS/TypeFlow "build/TypeFlow-$arch"
done
app=build/TypeFlow.app
lipo -create build/TypeFlow-arm64 build/TypeFlow-x86_64 -output "$app/Contents/MacOS/TypeFlow"
for binary in "$app/Contents/MacOS/TypeFlow" "$app/Contents/Frameworks/librime.1.dylib"; do
  lipo "$binary" -verify_arch arm64
  lipo "$binary" -verify_arch x86_64
done
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${tag#v}" "$app/Contents/Info.plist"
ice=build/vendor/rime-ice
resources="$app/Contents/Resources/rime"
cp -R "$ice/cn_dicts" "$ice/en_dicts" "$resources/"
cp "$ice/rime_ice.dict.yaml" "$ice/default.yaml" "$ice"/symbols_*.yaml "$resources/"
cp "$ice/melt_eng.dict.yaml" "$ice/melt_eng.schema.yaml" "$resources/"
cp "$ice/LICENSE" "$resources/LICENSE-rime-ice"
curl -fsSL --retry 3 https://raw.githubusercontent.com/rime/librime/1.18.0/LICENSE -o "$app/Contents/Resources/LICENSE-librime"
codesign --force --deep --sign - "$app"
codesign --verify --deep --strict "$app"
python3 -c 'import ctypes; ctypes.CDLL("build/TypeFlow.app/Contents/Frameworks/librime.1.dylib")'
ditto -c -k --keepParent "$app" build/TypeFlow-macOS-universal.zip
