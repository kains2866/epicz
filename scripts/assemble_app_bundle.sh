#!/bin/bash
# Assemble the standalone app bundle from an already-built Flipic executable.
set -euo pipefail

binary=$1
app=$2
cd "$(dirname "$0")/.."

resources="$app/Contents/Resources"
mkdir -p "$app/Contents/MacOS" "$resources"
cp "$binary" "$app/Contents/MacOS/Flipic"
cp Resources/Info.plist "$app/Contents/Info.plist"
cp LICENSE Resources/ContentLabels.json "$resources/"
if [[ -f Resources/Flipic.icns ]]; then
    cp Resources/Flipic.icns "$resources/"
fi
for lang in zh-Hans zh-Hant en ja ko fr de es it pt-BR ru ar tr vi; do
    mkdir -p "$resources/$lang.lproj"
    cp "Resources/$lang.lproj/"{Localizable,InfoPlist}.strings "$resources/$lang.lproj/"
done
