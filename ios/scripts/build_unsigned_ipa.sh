#!/usr/bin/env bash
set -euo pipefail

IOS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="$IOS_DIR/build"
DIST_DIR="$IOS_DIR/dist"

if ! command -v xcodegen >/dev/null 2>&1; then
  echo "Error: xcodegen not found. Install via: brew install xcodegen"
  exit 1
fi

echo "==> [1/3] Generating Xcode project via XcodeGen..."
(cd "$IOS_DIR" && xcodegen generate)

echo "==> [2/3] Building unsigned iOS app bundle (Release, iphoneos)..."
rm -rf "$BUILD_DIR" "$DIST_DIR"
mkdir -p "$BUILD_DIR" "$DIST_DIR"

version_args=()
if [[ -n "${TYPEFLOW_RELEASE_TAG:-}" ]]; then
  [[ "$TYPEFLOW_RELEASE_TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]
  version_args+=("MARKETING_VERSION=${TYPEFLOW_RELEASE_TAG#v}")
fi
xcodebuild \
  -project "$IOS_DIR/TypeFlow.xcodeproj" \
  -scheme TypeFlowApp \
  -configuration Release \
  -sdk iphoneos \
  -derivedDataPath "$BUILD_DIR/DerivedData" \
  CODE_SIGN_IDENTITY="" \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGNING_ALLOWED=NO \
  ${version_args[@]+"${version_args[@]}"} \
  build

APP_PATH="$BUILD_DIR/DerivedData/Build/Products/Release-iphoneos/TypeFlowApp.app"
if [[ ! -d "$APP_PATH" ]]; then
  echo "Error: Built .app not found at $APP_PATH"
  exit 1
fi

echo "==> [3/3] Packaging unsigned IPA for sideloading (AltStore / SideStore / Sideloadly / TrollStore)..."
mkdir -p "$BUILD_DIR/Payload"
cp -R "$APP_PATH" "$BUILD_DIR/Payload/TypeFlow.app"
(cd "$BUILD_DIR" && zip -qry "$DIST_DIR/TypeFlow-iOS-unsigned.ipa" Payload)

python3 - "$DIST_DIR/TypeFlow-iOS-unsigned.ipa" "${TYPEFLOW_RELEASE_TAG:-}" "$IOS_DIR/project.yml" <<'PY'
import pathlib, plistlib, re, sys, zipfile

archive, tag, project = sys.argv[1:]
expected = tag.removeprefix("v") if tag else re.search(
    r'MARKETING_VERSION:\s*"([^"]+)"', pathlib.Path(project).read_text()
).group(1)
with zipfile.ZipFile(archive) as ipa:
    app = plistlib.loads(ipa.read("Payload/TypeFlow.app/Info.plist"))
    keyboard = plistlib.loads(ipa.read("Payload/TypeFlow.app/PlugIns/TypeFlowKeyboard.appex/Info.plist"))
for bundle in (app, keyboard):
    assert bundle["CFBundleShortVersionString"] == expected, bundle
    assert bundle["TypeFlowAppGroupID"] == "group.com.local.typeflow"
ext = keyboard["NSExtension"]
assert ext["NSExtensionPointIdentifier"] == "com.apple.keyboard-service"
assert ext["NSExtensionPrincipalClass"] == "TypeFlowKeyboard.KeyboardViewController"
assert ext["NSExtensionAttributes"]["RequestsOpenAccess"] is True
PY

echo ""
echo "Done! Unsigned IPA ready at: $DIST_DIR/TypeFlow-iOS-unsigned.ipa"
