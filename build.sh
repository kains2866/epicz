#!/bin/bash
# 构建 epicz.app：swift build + 手工组装 .app bundle + 临时签名
set -euo pipefail
cd "$(dirname "$0")"

EPICZ_SPARKLE=0 swift build -c release

APP_NAME=$(/usr/libexec/PlistBuddy -c "Print CFBundleName" Resources/Info.plist)
APP="build/$APP_NAME.app"
rm -rf "$APP"
bash scripts/assemble_app_bundle.sh .build/release/Flipic "$APP"
strip -x "$APP/Contents/MacOS/Flipic" 2>/dev/null || true
codesign --force --options runtime --entitlements Flipic-standalone.entitlements --sign - "$APP"
echo "✔ 构建完成: $APP"
