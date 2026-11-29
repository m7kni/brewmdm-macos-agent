#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
checker="$repo_root/Scripts/check-containment-composition.sh"
source_file="$repo_root/Sources/BrewMDMContainmentExecutor/main.swift"
temporary_root=$(mktemp -d "${TMPDIR:-/tmp}/brewmdm-containment-composition.XXXXXX")
trap 'rm -rf -- "$temporary_root"' EXIT HUP INT TERM

"$checker" "$source_file"
sed 's/policyProvider: HomebrewPolicyEnforcementContextProvider {/policyProvider: scheduledPolicyProvider, \/\//' \
    "$source_file" > "$temporary_root/main.swift"
if "$checker" "$temporary_root/main.swift" > "$temporary_root/stdout" 2> "$temporary_root/stderr"; then
    echo 'composition policy accepted online-only manual containment' >&2
    exit 1
fi
test ! -s "$temporary_root/stdout"
test "$(cat "$temporary_root/stderr")" = 'containment composition policy failed'

awk '!dropped && /mirrorAdmission: mirrorGuard/ { dropped = 1; next } { print }' \
    "$source_file" > "$temporary_root/unguarded.swift"
if "$checker" "$temporary_root/unguarded.swift" > "$temporary_root/stdout" 2> "$temporary_root/stderr"; then
    echo 'composition policy accepted a runner without the mirror guard' >&2
    exit 1
fi
test ! -s "$temporary_root/stdout"
test "$(cat "$temporary_root/stderr")" = 'containment composition policy failed'

echo 'containment composition policy tests passed'
