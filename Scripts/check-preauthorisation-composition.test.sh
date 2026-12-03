#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
checker="$repo_root/Scripts/check-preauthorisation-composition.sh"
lifecycle="$repo_root/Sources/BrewMDMDaemon/BrewMDMInstallLifecycleMain.swift"
daemon="$repo_root/Sources/BrewMDMDaemon/main.swift"
helper="$repo_root/Sources/BrewMDMRootHelper/RootHelperMain.swift"
temporary_root=$(mktemp -d "${TMPDIR:-/tmp}/brewmdm-preauthorisation-composition.XXXXXX")
trap 'rm -rf -- "$temporary_root"' EXIT HUP INT TERM

expect_refused() {
    if "$checker" "$1" "$2" "$3" > "$temporary_root/stdout" 2> "$temporary_root/stderr"; then
        echo "policy accepted missing $4" >&2
        exit 1
    fi
    test ! -s "$temporary_root/stdout"
    test "$(cat "$temporary_root/stderr")" = "pre-authorisation composition policy failed: $4 missing"
}

"$checker" "$lifecycle" "$daemon" "$helper"

sed '/DarwinBrewMDMPreauthorisationHandoff.*\.install()/d' "$lifecycle" > "$temporary_root/lifecycle.swift"
expect_refused "$temporary_root/lifecycle.swift" "$daemon" "$helper" 'installer handoff'

sed 's/DarwinBrewMDMPreauthorisationConsumer()/BrewMDMAbsentPreauthorisationConsumer()/' \
    "$daemon" > "$temporary_root/daemon.swift"
expect_refused "$lifecycle" "$temporary_root/daemon.swift" "$helper" 'daemon consumer'

sed '/prepareSigner: BrewMDMPreauthorisedPrepareSigner(/,/^                ),/c\
                prepareSigner: nil,
' "$helper" > "$temporary_root/helper.swift"
expect_refused "$lifecycle" "$daemon" "$temporary_root/helper.swift" 'root helper signed prepare custody'

echo 'pre-authorisation composition policy tests passed'
