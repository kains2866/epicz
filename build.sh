#!/bin/bash
# 构建 epicz.app：swift build + 手工组装 .app bundle + 临时签名
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release

APP_NAME=$(/usr/libexec/PlistBuddy -c "Print CFBundleName" Resources/Info.plist)
APP="build/$APP_NAME.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp ".build/release/Flipic" "$APP/Contents/MacOS/Flipic"
strip -x "$APP/Contents/MacOS/Flipic" 2>/dev/null || true
cp "Resources/Info.plist" "$APP/Contents/Info.plist"
cp LICENSE "$APP/Contents/Resources/"
cp Resources/ContentLabels.json "$APP/Contents/Resources/"
if [ -f "Resources/Flipic.icns" ]; then
    cp "Resources/Flipic.icns" "$APP/Contents/Resources/"
fi
LANGS="zh-Hans zh-Hant en ja ko fr de es it pt-BR ru ar tr vi"
for lang in $LANGS; do
    mkdir -p "$APP/Contents/Resources/$lang.lproj"
    cp "Resources/$lang.lproj/"{Localizable,InfoPlist}.strings "$APP/Contents/Resources/$lang.lproj/"
done
codesign --force --options runtime --entitlements Flipic-standalone.entitlements --sign - "$APP"
echo "✔ 构建完成: $APP"
