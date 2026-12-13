#!/bin/bash
# Developer ID 签名前的检查：通用 Release 构建 + 组包 + strip + 应用标识与打包检查
# 只做 ad-hoc 签名，不需要证书和公证凭据。build_devid.sh 和回归脚本共用这一步。
# 用法: bash scripts/release_preflight.sh [输出目录]
#   输出目录留空时放在临时目录，检查完保留；指定时清空后写入 <输出目录>/epicz.app
set -euo pipefail
cd "$(dirname "$0")/.."

APP_NAME=$(/usr/libexec/PlistBuddy -c "Print CFBundleName" Resources/Info.plist)
if (( $# > 0 )); then
    [[ -n "$1" ]] || { echo "输出目录不能为空" >&2; exit 2; }
    rm -rf "${1:?}"
    OUT=$1
else
    OUT=$(mktemp -d "$(getconf DARWIN_USER_TEMP_DIR)epicz-release-preflight.XXXXXX")
fi
APP="$OUT/$APP_NAME.app"

release_args=(-c release --arch arm64 --arch x86_64)
swift build "${release_args[@]}"
bin_dir=$(swift build "${release_args[@]}" --show-bin-path)

xcrun lipo "$bin_dir/Flipic" -verify_arch arm64
xcrun lipo "$bin_dir/Flipic" -verify_arch x86_64
test -s Resources/Flipic.icns
bash scripts/assemble_app_bundle.sh "$bin_dir/Flipic" "$APP"
cmp Resources/Flipic.icns "$APP/Contents/Resources/Flipic.icns"
strip -x "$APP/Contents/MacOS/Flipic"
bash scripts/test_app_identity.sh "$APP"
bash scripts/test_content_labels.sh "$APP"
codesign --force --options runtime --entitlements Flipic-standalone.entitlements --sign - "$APP"
python3 scripts/test_photo_library_packaging.py manual "$APP"

printf '%s\n' "$APP"
