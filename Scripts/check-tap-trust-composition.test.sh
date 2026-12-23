#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
checker="$repo_root/Scripts/check-tap-trust-composition.sh"
daemon="$repo_root/Sources/BrewMDMDaemon/main.swift"
executor="$repo_root/Sources/BrewMDMContainmentExecutor/main.swift"
temporary_root=$(mktemp -d "${TMPDIR:-/tmp}/brewmdm-tap-trust-composition.XXXXXX")
trap 'rm -rf -- "$temporary_root"' EXIT HUP INT TERM

expect_refused() {
    if "$checker" "$1" "$2" > "$temporary_root/stdout" 2> "$temporary_root/stderr"; then
        echo "policy accepted: $3" >&2
        exit 1
    fi
    test ! -s "$temporary_root/stdout"
    test "$(cat "$temporary_root/stderr")" = "tap trust composition policy failed: $3"
}

"$checker" "$daemon" "$executor"

# Each call is removed, then commented out.
for edit in '/ManagedTapTrustEnrolment\.use(/d' 's|ManagedTapTrustEnrolment\.use(|// &|'; do
    sed "$edit" "$daemon" > "$temporary_root/daemon.swift"
    expect_refused "$temporary_root/daemon.swift" "$executor" 'daemon does not name its enrolment'

    sed "$edit" "$executor" > "$temporary_root/executor.swift"
    expect_refused "$daemon" "$temporary_root/executor.swift" 'containment executor does not name its enrolment'
done

echo 'tap trust composition policy tests passed'
