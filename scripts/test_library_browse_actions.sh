#!/bin/bash
# Run the native editor fixture in a temporary test bundle and app home.
set -euo pipefail
cd "$(dirname "$0")/.."
swift build --arch arm64
binary="$(swift build --arch arm64 --show-bin-path)/Flipic"
run_dir=$(mktemp -d "${TMPDIR%/}/epicz-browse-actions.XXXXXX")
app="$run_dir/Fixture.app/Contents"
fixture_home="$run_dir/home"
fixtures="$fixture_home/fixtures"
mkdir -p "$app/MacOS" "$app/Resources" "$fixtures" "$fixture_home/Library/Preferences"
cp "$binary" "$app/MacOS/Flipic"
cp Resources/Info.plist "$app/Info.plist"
cp -R Resources/*.lproj "$app/Resources/"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier io.github.kains2866.epicz.rawpair-test.$(uuidgen)" "$app/Info.plist"
codesign --force --sign - "$run_dir/Fixture.app"
echo "Synthetic fixtures and captures: $fixtures"
FLIPIC_QUIET_TEST=1 CFFIXED_USER_HOME="$fixture_home" "$app/MacOS/Flipic" --system-photo-library-edit-test "$fixtures" "$@"
