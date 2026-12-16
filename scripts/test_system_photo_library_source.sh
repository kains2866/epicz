#!/bin/bash
# Exercise the same Debug provider used by the app, excluding its main entry point.
set -euo pipefail
cd "$(dirname "$0")/.."
home=$(mktemp -d "$(getconf DARWIN_USER_TEMP_DIR)epicz-provider.XXXXXX")
trap 'rm -rf -- "$home"' EXIT
mkdir -p "$home/Library/Preferences" "$home/tmp"

# Give SwiftPM both targets so it owns package access, module paths and the
# exact link inputs. Keep the generated package stable for incremental builds.
checkout=$(printf '%s' "$PWD" | shasum -a 256 | cut -c1-16)
package="${SWIFTPM_BUILD_DIR:-.build}/provider-checks-$checkout"
unset SWIFTPM_BUILD_DIR  # Keep SwiftPM's cache inside this package, separate from the app.
mkdir -p "$package/Checks"
link_source() {
    [[ -e "$2" ]] || ln -s "$PWD/$1" "$2"
    [[ "$2" -ef "$1" ]] || { printf 'Unexpected provider source at %s\n' "$2" >&2; exit 1; }
}
link_source Sources "$package/Sources"
link_source scripts/test_system_photo_library_source.swift "$package/Checks/ProviderTests.swift"
cp Package.swift "$home/Package.swift"
cat >> "$home/Package.swift" <<'SWIFT'

let app = package.targets.first { $0.name == "Flipic" }!
package.targets.removeAll { $0.type == .test || $0 === app }
package.targets.append(.target(name: app.name, dependencies: app.dependencies, path: app.path,
                               exclude: app.exclude + ["main.swift"], swiftSettings: app.swiftSettings,
                               linkerSettings: app.linkerSettings))
package.targets.append(.executableTarget(name: "ProviderTests", dependencies: ["Flipic"], path: "Checks",
    swiftSettings: [.unsafeFlags(["-Xfrontend", "-enable-actor-data-race-checks"])]))
SWIFT
cmp -s "$home/Package.swift" "$package/Package.swift" || mv "$home/Package.swift" "$package/Package.swift"
args=(--package-path "$package" -c debug)
swift build "${args[@]}" --product ProviderTests
bin=$(swift build "${args[@]}" --show-bin-path)
FLIPIC_QUIET_TEST=1 CFFIXED_USER_HOME="$home" TMPDIR="$home/tmp" "$bin/ProviderTests" "$@"
