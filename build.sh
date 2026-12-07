#!/bin/bash
# 仅需 Command Line Tools：  ./build.sh   （UNIVERSAL=1 ./build.sh 生成通用二进制）
set -euo pipefail
cd "$(dirname "$0")"
APP="build/PanoiseHDR.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
FLAGS=(-O -wmo -swift-version 5 -parse-as-library)
if [[ "${UNIVERSAL:-0}" == "1" ]]; then
  swiftc "${FLAGS[@]}" -target arm64-apple-macos15.0  Sources/*.swift -o build/PanoiseHDR-arm64
  swiftc "${FLAGS[@]}" -target x86_64-apple-macos15.0 Sources/*.swift -o build/PanoiseHDR-x86_64
  lipo -create build/PanoiseHDR-arm64 build/PanoiseHDR-x86_64 -output "$APP/Contents/MacOS/PanoiseHDR"
  rm build/PanoiseHDR-arm64 build/PanoiseHDR-x86_64
else
  swiftc "${FLAGS[@]}" -target "$(uname -m)-apple-macos15.0" Sources/*.swift -o "$APP/Contents/MacOS/PanoiseHDR"
fi
cp Info.plist "$APP/Contents/Info.plist"
# 图标：Resources/AppIcon.icns
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/panoisehdr-build.XXXXXX")"
cp -R "$APP" "$STAGE_DIR/PanoiseHDR.app"
xattr -cr "$STAGE_DIR/PanoiseHDR.app" 2>/dev/null || true
codesign --force --deep --sign - "$STAGE_DIR/PanoiseHDR.app"
rm -rf "$APP"
ditto --noextattr --norsrc "$STAGE_DIR/PanoiseHDR.app" "$APP"
rm -rf "$STAGE_DIR"
# LSEnvironment（Info.plist）由 LaunchServices 缓存，重新登记才会生效
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP" || true
echo "✅ 已生成 $APP"
