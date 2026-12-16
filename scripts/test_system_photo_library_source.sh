#!/bin/bash
# Exercise the same Debug provider used by the app, excluding its main entry point.
set -euo pipefail
cd "$(dirname "$0")/.."
build=${SWIFTPM_BUILD_DIR:-.build}
swift build -c debug --scratch-path "$build"
bin=$(swift build -c debug --scratch-path "$build" --show-bin-path)
arch=$(uname -m)
objects=()
if [[ -d "$bin/Modules" ]]; then
    module="$bin/Modules"
    for file in "$bin"/*.build/*.swift.o; do
        case "$file" in */main.swift.o|*Tests.build/*) continue ;; esac
        objects+=("$file")
    done
else
    module="$build/out/Intermediates.noindex/Flipic.build/Debug/Flipic-p.build/Objects-normal/$arch"
    for file in "$module"/*.o "$bin"/*.o; do
        [[ "${file##*/}" == main.o ]] || objects+=("$file")
    done
fi
home=$(mktemp -d "$(getconf DARWIN_USER_TEMP_DIR)epicz-provider.XXXXXX")
mkdir -p "$home/Library/Preferences" "$home/tmp"
swiftc -parse-as-library -package-name epicz -target "$arch-apple-macos13.0" \
    -Xfrontend -enable-actor-data-race-checks -I "$module" -I "$bin" \
    scripts/test_system_photo_library_source.swift "${objects[@]}" -o "$home/provider-test"
FLIPIC_QUIET_TEST=1 CFFIXED_USER_HOME="$home" TMPDIR="$home/tmp" "$home/provider-test" "$@"
