#!/bin/bash
# Build a signed, non-notarized development distribution. Never publishes or exports private keys.
set -euo pipefail
cd "$(dirname "$0")/.."
: "${EPICZ_SIGN_IDENTITY:?Set EPICZ_SIGN_IDENTITY to the Apple Development signing identity}"
export EPICZ_SIGN_IDENTITY
version=$(plutil -extract CFBundleShortVersionString raw -o - Resources/Info.plist)
build=$(plutil -extract CFBundleVersion raw -o - Resources/Info.plist)
[[ $version =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ && $build =~ ^[1-9][0-9]*$ ]] || {
    echo 'Expected a stable X.Y.Z version and a positive integer build' >&2; exit 2;
}
account=$(plutil -extract CFBundleIdentifier raw -o - Resources/Info.plist)
out=${1:-build/updates-$version}
[[ -n "$out" && ! -e "$out" && ! -L "$out" ]] || { echo 'Use a new output directory' >&2; exit 2; }
mkdir -p "$(dirname "$out")"
work=$(mktemp -d "$(dirname "$out")/.updates.XXXXXX")
trap 'rm -rf "$work"' EXIT
bash scripts/release_preflight.sh "$work/release"
app="$work/release/epicz.app"
tools=(.build/artifacts/*/Sparkle/bin)
[[ ${#tools[@]} == 1 && -x ${tools[0]}/generate_appcast ]]
expected=$(plutil -extract SUPublicEDKey raw -o - "$app/Contents/Info.plist")
[[ $("${tools[0]}/generate_keys" --account "$account" -p) == "$expected" ]] || {
    echo 'The Keychain public key does not match this application' >&2; exit 1;
}
mkdir "$work/files" "$work/disk"
ditto "$app" "$work/disk/epicz.app"
ln -s /Applications "$work/disk/Applications"
zip="epicz-$version.zip"
ditto -c -k --sequesterRsrc --keepParent "$app" "$work/files/$zip"
prefix="https://github.com/kains2866/epicz/releases/download/epicz-v$version/"
"${tools[0]}/generate_appcast" --account "$account" --maximum-deltas 0 --download-url-prefix "$prefix" "$work/files"
feed="$work/files/appcast.xml"
"${tools[0]}/sign_update" --account "$account" --verify "$feed"
signature=$(python3 - "$feed" "$prefix$zip" "$app/Contents/Info.plist" "$work/files/$zip" <<'PY'
import pathlib, plistlib, sys, xml.etree.ElementTree as ET
channel, = ET.parse(sys.argv[1]).findall('./channel')
item, = channel.findall('item')
info = plistlib.loads(pathlib.Path(sys.argv[3]).read_bytes())
if channel.findtext('{*}bundleIdentifier') != info['CFBundleIdentifier']:
    sys.exit('Appcast bundle identifier mismatch')
for tag, key in [('version', 'CFBundleVersion'), ('shortVersionString', 'CFBundleShortVersionString')]:
    if item.findtext('{*}' + tag) != info[key]:
        sys.exit('Appcast version mismatch')
enclosure, = item.findall('enclosure')
if enclosure.get('url') != sys.argv[2]:
    sys.exit('Appcast download URL mismatch')
if enclosure.get('length') != str(pathlib.Path(sys.argv[4]).stat().st_size):
    sys.exit('Appcast archive length mismatch')
print(next(value for key, value in enclosure.attrib.items() if key.endswith('}edSignature')))
PY
)
"${tools[0]}/sign_update" --account "$account" --verify "$work/files/$zip" "$signature"
dmg="$work/files/epicz-$version.dmg"
hdiutil create -volname epicz -srcfolder "$work/disk" -format UDZO "$dmg"
codesign --sign "$EPICZ_SIGN_IDENTITY" "$dmg"
codesign --verify --strict "$dmg"
hdiutil verify -quiet "$dmg"
mv "$work/files" "$out"
shasum -a 256 "$out"/{*.zip,*.dmg,appcast.xml}
