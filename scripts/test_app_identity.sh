#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

if (($# == 0)); then
    printf 'Usage: bash scripts/test_app_identity.sh PATH_TO_APP [PATH_TO_APP ...]\n' >&2
    exit 2
fi

expect() {
    if [[ "$1" != "$2" ]]; then
        printf '%s: expected %s, got %s\n' "$3" "$2" "$1" >&2
        exit 1
    fi
}

check_plist() {
    local plist="$1"
    expect "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$plist")" io.github.kains2866.epicz "$plist identifier"
    expect "$(/usr/libexec/PlistBuddy -c 'Print CFBundleName' "$plist")" epicz "$plist name"
    expect "$(/usr/libexec/PlistBuddy -c 'Print CFBundleDisplayName' "$plist")" epicz "$plist display name"
    expect "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIconFile' "$plist")" epicz "$plist icon"
    expect "$(/usr/libexec/PlistBuddy -c 'Print EpiczUpdateFeedURL' "$plist")" https://api.github.com/repos/kains2866/epicz/releases/latest "$plist update source"
    for key in SUVerifyUpdateBeforeExtraction SURequireSignedFeed SURequireFeedBundleIdentifier; do
        expect "$(plutil -extract "$key" raw -o - "$plist")" true "$plist $key"
    done
    for key in SUEnableAutomaticChecks SUAutomaticallyUpdate SUEnableSystemProfiling; do
        expect "$(plutil -extract "$key" raw -o - "$plist")" false "$plist $key"
    done
    expect "$(plutil -extract SUPublicEDKey raw -o - "$plist" | base64 -D | wc -c | tr -d ' ')" 32 "$plist public key length"
    expect "$(plutil -extract CFBundleURLTypes raw -expect array -o - "$plist")" 1 "$plist URL type count"
    expect "$(plutil -extract CFBundleURLTypes.0.CFBundleURLSchemes raw -expect array -o - "$plist")" 1 "$plist URL scheme count"
    expect "$(/usr/libexec/PlistBuddy -c 'Print CFBundleURLTypes:0:CFBundleURLSchemes:0' "$plist")" epicz "$plist URL scheme"
    expect "$(/usr/libexec/PlistBuddy -c 'Print CFBundleDocumentTypes:0:LSHandlerRank' "$plist")" Alternate "$plist image handler rank"
}

check_plist Resources/Info.plist
for app in "$@"; do
    expect "$(basename "$app")" epicz.app "bundle filename"
    check_plist "$app/Contents/Info.plist"
    executable=$(/usr/libexec/PlistBuddy -c 'Print CFBundleExecutable' "$app/Contents/Info.plist")
    test -x "$app/Contents/MacOS/$executable"
    cmp LICENSE "$app/Contents/Resources/LICENSE"
    cmp Resources/epicz.icns "$app/Contents/Resources/epicz.icns"
done
printf 'epicz application identity checks passed\n'
