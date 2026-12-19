#!/bin/bash
# Exercise the real packaging scripts in isolation, stopping at Developer ID signing.
set -euo pipefail
cd "$(dirname "$0")/.."
root=$(mktemp -d "$(getconf DARWIN_USER_TEMP_DIR)epicz-release-test.XXXXXX")
trap 'rm -rf "$root"' EXIT
mkdir "$root"/{scripts,Resources,bin}
cp scripts/{release_preflight,build_devid}.sh "$root/scripts/"
cp Resources/{Info.plist,epicz.icns} "$root/Resources/"
cd "$root"
export PATH="$root/bin:$PATH"
unset EPICZ_SIGN_IDENTITY EPICZ_TIMESTAMP
app=$(/usr/libexec/PlistBuddy -c 'Print CFBundleName' Resources/Info.plist).app
cat > bin/swift <<'EOF'
#!/bin/bash
if [[ ${!#} == --show-bin-path ]]; then echo bin; else echo 'Build complete'; exit "${FAIL_BUILD:-0}"; fi
EOF
cat > bin/codesign <<'EOF'
#!/bin/bash
if [[ "$*" == *--timestamp* ]]; then printf '%s' "${!#}" > signed-path; exit 43; fi
EOF
cat > bin/mv <<'EOF'
#!/bin/bash
if [[ ${FAIL_MOVE:-0} == 42 && $1 == */.preflight.*/*.app ]]; then exit 42; fi
exec /bin/mv "$@"
EOF
for tool in xcrun strip; do printf '#!/bin/bash\nexit 0\n' > "bin/$tool"; done
chmod +x bin/*
cat > scripts/assemble_app_bundle.sh <<'EOF'
mkdir -p "$2/Contents/Resources"
cp Resources/Info.plist "$2/Contents/"
cp Resources/epicz.icns "$2/Contents/Resources/"
EOF
echo 'echo identity' > scripts/test_app_identity.sh
echo 'test "$EPICZ_SIGN_IDENTITY" = test && test "$EPICZ_SPARKLE" = 1' > scripts/sign_sparkle.sh
echo 'exit "${FAIL_CHECK:-0}"' > scripts/test_content_labels.sh
touch scripts/test_photo_library_packaging.py

out='existing output'
mkdir -p "$out/$app/Contents"
touch "$out/unrelated" "$out/$app/previous"
status=0
bash scripts/release_preflight.sh "$out" 2>/dev/null || status=$?
[[ $status == 2 ]]
test -f "$out/$app/previous"
cp Resources/Info.plist "$out/$app/Contents/"
for failure in FAIL_BUILD FAIL_CHECK FAIL_MOVE; do
    status=0
    env "$failure=42" bash scripts/release_preflight.sh "$out" || status=$?
    [[ $status == 42 ]]
    test -f "$out/unrelated"
    test -f "$out/$app/previous"
done
for attempt in 1 2; do
    bash scripts/release_preflight.sh "$out"
    test -f "$out/unrelated"
    test ! -e "$out/$app/previous"
    test -f "$out/$app/Contents/Resources/epicz.icns"
done
status=0
IDENTITY=test KEY_ID=test ISSUER=test bash scripts/build_devid.sh || status=$?
[[ $status == 43 && $(cat signed-path) == */build/devid/.preflight.*/"$app" && ! -e "build/devid/$app" ]]
