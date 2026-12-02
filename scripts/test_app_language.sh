#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ $# -ne 1 ]]; then
    printf 'Usage: bash scripts/test_app_language.sh PATH_TO_APP\n' >&2
    exit 2
fi

app="$1"
resources="$app/Contents/Resources"
count=0
for strings in Resources/*.lproj/Localizable.strings; do
    packaged="$resources/${strings#Resources/}"
    for key in set.language set.language.system set.language.restart; do
        value=$(/usr/libexec/PlistBuddy -c "Print :$key" "$strings")
        test -n "$value"
        test "$value" = "$(/usr/libexec/PlistBuddy -c "Print :$key" "$packaged")"
    done
    count=$((count + 1))
done
printf 'Verified language controls in %d shipped localizations\n' "$count"

test_dir=$(mktemp -d "${TMPDIR:-/tmp}/epicz-language.XXXXXX")
test_id="io.github.kains2866.epicz.language-test.$(uuidgen | tr '[:upper:]' '[:lower:]')"
trap 'defaults delete "$test_id" >/dev/null 2>&1 || true; rm -rf "$test_dir"' EXIT
test_app="$test_dir/epicz.app"
ditto "$app" "$test_app"
plist="$test_app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set CFBundleIdentifier $test_id" "$plist"
codesign --force --sign - "$test_app"
executable=$(/usr/libexec/PlistBuddy -c 'Print CFBundleExecutable' "$plist")

run() {
    FLIPIC_QUIET_TEST=1 "$test_app/Contents/MacOS/$executable" --languagetest "$@"
}

run system ar
run ar en
run en zh-Hans
run zh-Hans zh-Hant
run zh-Hant system
run system
defaults write "$test_id" appLanguage -string zz-Invalid
run system
