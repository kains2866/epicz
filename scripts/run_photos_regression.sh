#!/bin/bash
# Run the Photos and related viewer self-tests in isolated Debug app homes.
set -euo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd -P)
fixture_source=
suites=(
    packaging
    lut-core
    photo-search-index
    library-picks-core
    library-batch-core
    photokit-protocol-core
    export-preset-core
    folder-cleanup
    cleanup-core
    cleanup-window-test
    cleanup-mutation-test
    trashtest
    rawpairtest
    inspecttest
    live-photo-core
    project-desk-test
    system-photo-library-test
    system-photo-library-viewer-test
    system-photo-library-preview-test
    system-photo-library-compare-test
    system-photo-library-edit-test
    system-photo-library-membership-test
    system-photo-library-deletion-test
    system-photo-library-picks-test
    system-photo-library-share-test
    system-photo-library-handoff-test
    system-photo-library-live-test
    system-photo-library-video-test
    system-photo-library-lut-test
    system-photo-library-lut-layout-test
    epicz-lut-keyboard-test
    epicz-lut-viewer-test
    epicz-export-preset-test
    epicz-export-preset-native-test
    epicz-photo-search-test
    epicz-library-search-test
    epicz-search-chrome-test
    epicz-search-index-settings-test
    filmstrip-center-test
    thumbnail-gallery-test
)
usage() {
    cat <<'HELP'
Usage: bash scripts/run_photos_regression.sh [--fixtures DIRECTORY] [SUITE ...]
       bash scripts/run_photos_regression.sh --list

Run all listed suites by default, or name a subset in the order to run it.
Media suites copy their samples from the workspace's assets/photos-library-acceptance
folder by default. Use --fixtures to select another copy of those samples.
The native export preset test requires Accessibility access for the test runner.
Logs and test outputs are retained in the temporary directory printed at startup.
HELP
}

# 不启动隔离应用的套件：packaging 自己做 Release 构建，其余是 SwiftPM 测试，套件名后接 XCTest 的筛选名
standalone_suites=(
    packaging
    lut-core:EpiczLUTCoreTests
    photo-search-index:PhotoSearchIndexCoreTests
    library-picks-core:LibraryPicksCoreTests
    library-batch-core:LibrarySelectionBatchCoreTests
    photokit-protocol-core:PhotoKitProtocolCoreTests
    export-preset-core:EpiczExportPresetsCoreTests
    folder-cleanup:FolderCleanupTests
    cleanup-core:CleanupCoreTests
    live-photo-core:LivePhotoTests
)

# 请求里有不在 standalone_suites 中的套件（即隔离 Debug 应用里的自测）时返回 0
uses_isolated_app() {
    local suite entry standalone
    for suite in "${requested[@]}"; do
        standalone=1
        for entry in "${standalone_suites[@]}"; do
            if [[ "${entry%%:*}" == "$suite" ]]; then standalone=0; break; fi
        done
        if (( standalone )); then return 0; fi
    done
    return 1
}

is_suite() {
    local suite
    for suite in "${suites[@]}"; do
        if [[ "$suite" == "$1" ]]; then return 0; fi
    done
    return 1
}

requested=()
while (( $# > 0 )); do
    case "$1" in
        --list) printf '%s\n' "${suites[@]}"; exit 0 ;;
        --help|-h) usage; exit 0 ;;
        --fixtures)
            if [[ -z "${2:-}" || "${2:-}" == -* ]]; then
                printf '%s\n' '--fixtures requires a directory path.' >&2
                exit 2
            fi
            fixture_source=$2
            shift
            ;;
        *)
            if ! is_suite "$1"; then
                printf 'Unknown suite: %q. Use --list to see the available suites.\n' "$1" >&2
                exit 2
            fi
            requested+=("$1")
            ;;
    esac
    shift
done
if (( ${#requested[@]} == 0 )); then requested=("${suites[@]}"); fi
if [[ -z "$fixture_source" ]]; then
    fixture_source="$(dirname "$repo")/assets/photos-library-acceptance"
    if [[ ! -d "$fixture_source" ]] &&
        git_common=$(git -C "$repo" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) &&
        [[ "${git_common##*/}" == .git ]]; then
        fixture_source="$(dirname "$(dirname "$git_common")")/assets/photos-library-acceptance"
    fi
elif [[ "$fixture_source" != /* ]]; then
    fixture_source="$PWD/$fixture_source"
fi

cd "$repo"
run_root=$(mktemp -d "$(getconf DARWIN_USER_TEMP_DIR)epicz-photos-regression.XXXXXX")
run_root=$(cd "$run_root" && pwd -P)
printf 'Logs and fixtures: %s\n' "$run_root"
# 只有隔离 Debug 应用里的自测需要构建可执行文件，SwiftPM 和打包检查各自构建
binary=
uses_app=0
if uses_isolated_app; then
    uses_app=1
    if ! { swift build -c debug && bin_dir=$(swift build -c debug --show-bin-path); } > "$run_root/build.log" 2>&1; then
        printf 'FAIL build. Log: %s/build.log\n' "$run_root" >&2
        tail -n 40 "$run_root/build.log" >&2
        exit 1
    fi
    binary="$bin_dir/Flipic"
fi

package_checks() {
    # 走正式分发包的 Release 双架构构建、组包和检查，不需要签名与公证凭据
    local script
    while IFS= read -r -d '' script; do
        bash -n -- "$script" || return
    done < <(git ls-files -z '*.sh')
    bash scripts/test_release_preflight.sh || return
    bash scripts/release_preflight.sh "$1/release" > "$1/preflight.log" 2>&1 ||
        { cat "$1/preflight.log" >&2; return 1; }
    local app
    app=$(tail -n 1 "$1/preflight.log") || return
    swift scripts/test_release_launch.swift "$app" || return
    printf '%s\n' "$app"
}

app="$run_root/epicz Tests.app"
app_status=0
ax_status=0
prepare_app() {
    local bundle_id uuid plist="$app/Contents/Info.plist"
    bash scripts/assemble_app_bundle.sh "$binary" "$app" || return
    bundle_id=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$plist") || return
    uuid=$(uuidgen) || return
    /usr/libexec/PlistBuddy -c "Set CFBundleIdentifier ${bundle_id}.rawpair-test.$uuid" "$plist" || return
    if printf '%s\n' "${requested[@]}" | grep -Fx epicz-export-preset-native-test >/dev/null; then
        xcrun swiftc scripts/test_native_save_panel_ax.swift -o "$run_root/NativeSavePanelAX" > "$run_root/ax.log" 2>&1 &&
            mv "$run_root/NativeSavePanelAX" "$app/Contents/MacOS/" >> "$run_root/ax.log" 2>&1 || ax_status=$?
    fi
    codesign --force --entitlements Flipic-standalone.entitlements --sign - "$app" &&
        codesign --verify --strict "$app"
}
if (( uses_app )); then
    prepare_app > "$run_root/sign.log" 2>&1 || app_status=$?
fi

copy_media() {
    local fixtures=$1
    shift
    python3 - "$fixture_source" "$fixtures" "$@" <<'PY'
from pathlib import Path
import shutil
import sys

source, destination = map(Path, sys.argv[1:3])
for name in sys.argv[3:]:
    fixture = source / name
    try:
        resolved = fixture.resolve(strict=True)
        if any(part.casefold().endswith(".photoslibrary") for part in resolved.parts):
            print(f"Media fixture is inside a Photos library: {fixture}", file=sys.stderr)
            sys.exit(2)
        if not resolved.is_file():
            raise OSError("expected a regular file")
        shutil.copyfile(resolved, destination / name)
    except (OSError, RuntimeError) as error:
        print(f"Cannot copy media fixture {fixture}: {error}", file=sys.stderr)
        sys.exit(2)
PY
}

run_app() {
    python3 - "$app/Contents/MacOS/Flipic" "$@" <<'PY'
import subprocess
import sys

try:
    result = subprocess.run(sys.argv[1:], timeout=300)
except subprocess.TimeoutExpired:
    print("Self-test exceeded its 300-second timeout", file=sys.stderr)
    sys.exit(124)
sys.exit(result.returncode if result.returncode >= 0 else 128 - result.returncode)
PY
}

run_xctest() {
    local suite=$1 filter=$2 report="$3/xunit.xml"
    # Parallel SwiftPM reports can omit XCTSkip. Verbose output retains the macOS XCTest verdicts.
    local test_args=(--filter "$filter" --verbose --xunit-output "$report")
    # FolderCleanupTests creates AppKit windows and coordinates main-actor cleanup runs. SwiftPM's
    # per-test parallel processes share enough AppKit state to make this target flaky. A single
    # worker keeps the XCTest xUnit report while preventing those tests from overlapping.
    if [[ "$suite" == folder-cleanup ]]; then
        test_args+=(--parallel --num-workers 1)
    else
        test_args+=(--parallel)
    fi
    swift test "${test_args[@]}" || return
    python3 - "$suite" "$report" "$3/run.log" <<'PY'
import re
import sys
import xml.etree.ElementTree as ET

suite, report, log = sys.argv[1:]
verdict = re.compile(r"^Test Case '-\[(\S+) (\S+)\]' (passed|skipped) ")
outcomes = {}
try:
    results = ET.parse(report)
    with open(log, encoding="utf-8", errors="replace") as lines:
        for line in lines:
            match = verdict.match(line)
            if match:
                outcomes[match[1], match[2]] = match[3]
except (OSError, ET.ParseError) as error:
    sys.exit(f"Cannot read XCTest results for {suite}: {error}")

passed = skipped = 0
for case in results.iter("testcase"):
    key = (case.get("classname"), case.get("name"))
    outcome = outcomes.get(key)
    if case.find("failure") is not None or case.find("error") is not None:
        sys.exit(f"Failed XCTest case for {suite}: {key}")
    if outcome == "skipped" and case.find("skipped") is None:
        ET.SubElement(case, "skipped")
    if case.find("skipped") is not None:
        skipped += 1
    elif outcome == "passed":
        passed += 1
    else:
        sys.exit(f"Missing XCTest verdict for {suite}: {key}. Log: {log}")
if skipped:
    for group in results.iter("testsuite"):
        group.set("skipped", str(len(group.findall("testcase/skipped"))))
    results.write(report, encoding="utf-8", xml_declaration=True)
print(f"{suite} XCTest cases executed: {passed}, skipped: {skipped}. Report: {report}")
if passed == 0:
    sys.exit(f"No XCTest cases were executed for {suite}. Report: {report}")
PY
}

run_suite() {
    local suite=$1 home=$2 fixtures="$2/fixtures" entry
    if [[ "$suite" == packaging ]]; then package_checks "$home"; return; fi
    for entry in "${standalone_suites[@]}"; do
        if [[ "${entry%%:*}" == "$suite" ]]; then run_xctest "$suite" "${entry#*:}" "$home"; return; fi
    done
    if (( ! uses_app )); then
        printf '%s needs the isolated app, but it is not in the suite list that builds one. Log: %s\n' "$suite" "$repo/scripts/run_photos_regression.sh" >&2
        return 1
    fi
    if (( app_status != 0 )); then
        printf 'Could not prepare the isolated app. Log: %s/sign.log\n' "$run_root" >&2
        return "$app_status"
    fi
    if [[ "$suite" == epicz-export-preset-native-test ]] && (( ax_status != 0 )); then
        printf 'Could not prepare NativeSavePanelAX. Log: %s/ax.log\n' "$run_root" >&2
        return "$ax_status"
    fi
    mkdir -p "$fixtures" "$home/Library/Preferences" "$home/tmp" || return
    case "$suite" in
        trashtest)
            printf 'keep' > "$fixtures/trashtest-a.jpg" || return
            printf 'keep' > "$fixtures/trashtest-missing.jpg" || return
            mkdir "$fixtures/restore-check" || return
            printf 'keep' > "$fixtures/restore-check/restore-me.jpg" || return ;;
        thumbnail-gallery-test)
            copy_media "$fixtures" pair.dng LIVE_0001.jpg LIVE_0001.mov independent-video.mp4 || return ;;
        system-photo-library-test|system-photo-library-viewer-test)
            copy_media "$fixtures" pair.dng LIVE_0001.jpg LIVE_0001.mov || return ;;
        system-photo-library-live-test)
            copy_media "$fixtures" LIVE_0001.jpg LIVE_0001.mov || return ;;
        system-photo-library-video-test)
            copy_media "$fixtures" independent-video.mp4 || return ;;
    esac
    unset FLIPIC_LIBRARY_SEARCH_LAYOUT_ONLY FLIPIC_LIBRARY_SEARCH_SCREENSHOTS EPICZ_LUT_SCREENSHOTS
    export FLIPIC_QUIET_TEST=1 CFFIXED_USER_HOME="$home" TMPDIR="$home/tmp"
    run_app "--$suite" "$fixtures" -appLanguage en -AppleLanguages '(en)' || return
    if [[ "$suite" == filmstrip-center-test ]] && grep -Fq 'the item height must be less than the height of the UICollectionView' "$log"; then
        printf '%s\n' 'Invalid filmstrip item height during layout.' >&2
        return 1
    fi
    if [[ "$suite" == trashtest ]]; then
        local fault=0
        run_app --trashtest "$fixtures" --trashtest-block-restore > "$home/conflict.log" 2>&1 || fault=$?
        [[ "$fault" == 1 ]] && grep -Fq 'trashtest injected restore conflict' "$home/conflict.log" &&
            grep -Fq 'trashtest FAIL' "$home/conflict.log" || return 1
        for entry in trashtest-a.jpg trashtest-missing.jpg restore-check/restore-me.jpg; do
            [[ -f "$fixtures/$entry" && $(cat "$fixtures/$entry") == keep ]] || return 1
        done
        grep -Fq 'trashtest done' "$log" || return 1
    fi
    if [[ "$suite" == thumbnail-gallery-test ]]; then
        grep -Eq 'GALLERY summary checks=[1-9][0-9]* failures=0 skipped=0' "$log" || return 1
    fi
    if [[ "$suite" == system-photo-library-handoff-test ]]; then
        run_app --system-photo-library-handoff-readback "$fixtures"
    fi
}

passed=0
failed=0
failed_suites=()
for suite in "${requested[@]}"; do
    printf 'Running %s\n' "$suite"
    log=
    if home=$(mktemp -d "$run_root/$suite.XXXXXX") &&
        log="$home/run.log" && (run_suite "$suite" "$home") > "$log" 2>&1; then
        passed=$((passed + 1))
        printf 'PASS %s\n' "$suite"
    else
        test_exit=$?
        failed=$((failed + 1))
        failed_suites+=("$suite (exit $test_exit)")
        printf 'FAIL %s (exit %s). Log: %s\n' "$suite" "$test_exit" "${log:-unavailable}"
        if [[ -f "$log" ]]; then tail -n 24 "$log" || true; fi
    fi
done
printf '\nPhotos regression: %d passed, %d failed. Logs: %s\n' "$passed" "$failed" "$run_root"
if (( failed > 0 )); then
    printf 'Failed suites:\n'
    printf '  %s\n' "${failed_suites[@]}"
    exit 1
fi
