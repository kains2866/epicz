#!/bin/bash
# Developer ID 签名前的检查：通用 Release 构建 + 组包 + strip + 应用标识与打包检查
# 只做 ad-hoc 签名，不需要证书和公证凭据。build_devid.sh 和回归脚本共用这一步。
# 用法: bash scripts/release_preflight.sh [输出目录]
#   省略输出目录时使用临时目录；检查通过后仅替换 <输出目录>/epicz.app
set -euo pipefail
cd "$(dirname "$0")/.."

APP_NAME=$(/usr/libexec/PlistBuddy -c "Print CFBundleName" Resources/Info.plist)
if (( $# > 0 )); then
    [[ -n "$1" ]] || { echo "输出目录不能为空" >&2; exit 2; }
    OUT=$1
    [[ $OUT == /* ]] || OUT="$PWD/$OUT"
    mkdir -p "$OUT"
else
    OUT=$(mktemp -d "$(getconf DARWIN_USER_TEMP_DIR)epicz-release-preflight.XXXXXX")
fi
DEST="$OUT/$APP_NAME.app"
if [[ -L "$DEST" || ( -e "$DEST" && ! -d "$DEST" ) ]]; then
    echo "拒绝替换链接或非目录：$DEST" >&2
    exit 2
fi
if [[ -d "$DEST" ]]; then
    expected=$(plutil -extract CFBundleIdentifier raw -o - Resources/Info.plist)
    if [[ ! -f "$DEST/Contents/Info.plist" ]] ||
       [[ $(plutil -extract CFBundleIdentifier raw -o - "$DEST/Contents/Info.plist") != "$expected" ]]; then
        echo "拒绝替换无法识别的应用：$DEST" >&2
        exit 2
    fi
fi
WORK=$(mktemp -d "$OUT/.preflight.XXXXXX")
cleanup() {
    if [[ -d "$WORK/previous" && ! -e "$DEST" ]] && ! mv "$WORK/previous" "$DEST"; then
        echo "旧版本保留在 $WORK/previous" >&2
        return
    fi
    rm -rf "$WORK"
}
trap cleanup EXIT
APP="$WORK/$APP_NAME.app"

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

# 在同一文件系统内移动。若恢复失败，保留备份供手动恢复。
if [[ -d "$DEST" ]]; then
    mv "$DEST" "$WORK/previous"
fi
mv "$APP" "$DEST"
printf '%s\n' "$DEST"
