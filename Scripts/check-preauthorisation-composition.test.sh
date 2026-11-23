#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
checker="$repo_root/Scripts/check-preauthorisation-composition.sh"
lifecycle="$repo_root/Sources/BrewMDMDaemon/BrewMDMInstallLifecycleMain.swift"
daemon="$repo_root/Sources/BrewMDMDaemon/main.swift"
temporary_root=$(mktemp -d "${TMPDIR:-/tmp}/brewmdm-preauthorisation-composition.XXXXXX")
trap 'rm -rf -- "$temporary_root"' EXIT HUP INT TERM

expect_refused() {
    if "$checker" "$1" "$2" > "$temporary_root/stdout" 2> "$temporary_root/stderr"; then
        echo "$3" >&2
        exit 1
    fi
    test ! -s "$temporary_root/stdout"
    test "$(cat "$temporary_root/stderr")" = 'pre-authorisation composition policy failed'
}

"$checker" "$lifecycle" "$daemon"

sed 's/try lifecycle.install()/try lifecycle.install(); try DarwinBrewMDMPreauthorisationHandoff().transferIfPresent()/' \
    "$lifecycle" > "$temporary_root/lifecycle.swift"
expect_refused "$temporary_root/lifecycle.swift" "$daemon" 'policy accepted the wired handoff'

sed 's/BrewMDMAbsentPreauthorisationConsumer()/DarwinBrewMDMPreauthorisationConsumer()/' \
    "$daemon" > "$temporary_root/daemon.swift"
expect_refused "$lifecycle" "$temporary_root/daemon.swift" 'policy accepted the Darwin consumer'

echo 'pre-authorisation composition policy tests passed'
