#!/bin/bash
# Embed the pinned SwiftPM artifact, then sign nested code from the inside out.
set -euo pipefail
app=${1:?Expected an application bundle}
identity=${EPICZ_SIGN_IDENTITY:?Missing distribution signing identity}
[[ $identity != - ]]
artifacts=(.build/artifacts/*/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework)
[[ ${#artifacts[@]} == 1 && -d ${artifacts[0]} ]] || { echo 'Expected one Sparkle framework' >&2; exit 1; }
framework="$app/Contents/Frameworks/Sparkle.framework"
mkdir -p "$app/Contents/Frameworks"
ditto "${artifacts[0]}" "$framework"
cp "${artifacts[0]}/../../../LICENSE" "$app/Contents/Resources/Sparkle-LICENSE"
version="$framework/Versions/B"
options=(--force --sign "$identity" --options runtime)
if [[ ${EPICZ_TIMESTAMP:-0} == 1 ]]; then options+=(--timestamp); fi
for component in "$version"/XPCServices/*.xpc "$version/Autoupdate" "$version/Updater.app" "$framework"; do
    codesign "${options[@]}" "$component"
done
codesign --verify --deep --strict --all-architectures "$framework"
otool -L "$app/Contents/MacOS/Flipic" | grep -F '@rpath/Sparkle.framework/' >/dev/null
