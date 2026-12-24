#!/bin/zsh
# 仅打包到本地 dist，不安装、不更改偏好或权限。与原 v0.2.0 一样使用 ad hoc 签名。
set -euo pipefail
cd "$(dirname "$0")/.."
[[ "$(uname -m)" == arm64 ]]
RELEASE=1 ./build.sh
.build/miremote --self-test
app="dist/MiRemote.app"
if [[ -e "$app" ]]; then
    mv "$app" "dist/previous-$(date +%Y%m%d-%H%M%S).app"
fi
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
sed 's/@SHORT_VERSION@/v0.2.0-codex.5/g; s/@BUILD_VERSION@/47.5/g' Resources/Info-app.plist > "$app/Contents/Info.plist"
plutil -lint "$app/Contents/Info.plist"
cp .build/miremote "$app/Contents/MacOS/miremote"
cp Resources/AppIcon.icns "$app/Contents/Resources/"
codesign --force --identifier com.miremote.controller --sign - "$app"
codesign --verify --strict --verbose=2 "$app"
file "$app/Contents/MacOS/miremote"
