#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ $# -eq 0 ]]; then
    printf 'Usage: bash scripts/test_content_labels.sh APP [APP...]\n' >&2
    exit 2
fi

for app in "$@"; do
    catalog="$app/Contents/Resources/ContentLabels.json"
    if [[ ! -f "$catalog" ]] || ! cmp -s Resources/ContentLabels.json "$catalog"; then
        printf 'FAIL: missing or outdated category labels in %s\n' "$app" >&2
        exit 1
    fi
    printf 'PASS: category labels in %s\n' "$app"
done
