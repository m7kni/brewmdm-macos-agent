#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
normalizer="$repo_root/Scripts/normalize-endpoint-update-window.sh"
temporary_root=$(mktemp -d "${TMPDIR:-/tmp}/brewmdm-endpoint-update-window.XXXXXX")
trap 'rm -rf -- "$temporary_root"' EXIT HUP INT TERM

# A ledger older than every version these cases ship, so the ordering check
# passes unless a case supplies its own through `ledger_under_test`.
default_ledger="$temporary_root/ledger.md"
cat >"$default_ledger" <<'LEDGER'
| Date | Version | `rollback_floor` | Outcome |
| --- | --- | --- | --- |
| 2026-08-01 | `0.3.10-wave.5.aaaaaaa-test` | 400 | fixture |
LEDGER
ledger_under_test=$default_ledger

run() {
    BREWMDM_RELEASE_LEDGER=$ledger_under_test \
    BREWMDM_VERSION_INPUT=$1 \
    BREWMDM_ENDPOINT_UPDATE_MINIMUM_AGENT_VERSION_INPUT=$2 \
    BREWMDM_ENDPOINT_UPDATE_MAXIMUM_AGENT_VERSION_INPUT=$3 \
    BREWMDM_ENDPOINT_UPDATE_MINIMUM_MACOS_VERSION=${4:-27.0} \
    BREWMDM_ENDPOINT_UPDATE_MAXIMUM_MACOS_VERSION=${5:-27.9} \
        "$normalizer" >"$temporary_root/stdout" 2>"$temporary_root/stderr"
}

expect_window() {
    name=$1
    shift
    expected_minimum=$1
    expected_maximum=$2
    shift 2
    if ! run "$@"; then
        echo "window normalisation unexpectedly rejected $name" >&2
        cat "$temporary_root/stderr" >&2
        exit 1
    fi
    test "$(cat "$temporary_root/stdout")" = "BREWMDM_ENDPOINT_UPDATE_MINIMUM_AGENT_VERSION=$expected_minimum
BREWMDM_ENDPOINT_UPDATE_MAXIMUM_AGENT_VERSION=$expected_maximum" || {
        echo "window normalisation produced the wrong bounds for $name" >&2
        cat "$temporary_root/stdout" >&2
        exit 1
    }
}

expect_rejection() {
    name=$1
    needle=$2
    shift 2
    if run "$@"; then
        echo "window normalisation unexpectedly accepted $name" >&2
        exit 1
    fi
    test ! -s "$temporary_root/stdout" || {
        echo "window normalisation emitted bounds while rejecting $name" >&2
        exit 1
    }
    grep -Fq "$needle" "$temporary_root/stderr" || {
        echo "window normalisation rejected $name without naming '$needle'" >&2
        cat "$temporary_root/stderr" >&2
        exit 1
    }
}

# The live case from macos-agent#40, and the reason this script exists: the
# obvious plain floor must come out as the prerelease-inclusive form.
expect_window bare-floor-normalised 0.3.15-0 0.3.17 \
    0.3.17-wave.8.e764f85 0.3.15 0.3.17

# A floor already written in the prerelease-inclusive form is left alone, and an
# operator who wants a genuinely higher floor can still express one.
expect_window explicit-floor-untouched 0.3.15-0 0.3.17 \
    0.3.17-wave.8.e764f85 0.3.15-0 0.3.17
expect_window narrower-floor-untouched 0.3.16-wave.8 0.3.17 \
    0.3.17-wave.8.e764f85 0.3.16-wave.8 0.3.17

# The ceiling must NOT be normalised: a bare X.Y.Z already outranks every
# prerelease of X.Y.Z, so appending -0 would exclude the builds it must admit.
expect_window ceiling-untouched 0.3.15-0 0.3.17 \
    0.3.17-wave.8.e764f85 0.3.15 0.3.17

# The window has to admit the version it ships, because the endpoint re-checks
# it against the newly running agent when it reports the terminal outcome.
expect_rejection ceiling-below-shipped-version 'falls outside its own window' \
    0.3.17-wave.8.e764f85 0.3.15 0.3.16
expect_rejection floor-above-shipped-version 'falls outside its own window' \
    0.3.17-wave.8.e764f85 0.3.18 0.3.19

# A shipped version equal to the ceiling's core is the normal case: the built
# agent is a prerelease and therefore below it.
expect_window shipped-prerelease-under-ceiling 0.3.17-0 0.3.17 \
    0.3.17-wave.8.e764f85 0.3.17 0.3.17

# An inverted window admits nothing and must not reach a notarisation.
expect_rejection inverted-window 'is above maximum_agent_version' \
    0.3.17-wave.8.e764f85 0.3.18-0 0.3.16
expect_rejection inverted-macos-window 'is above maximum_macos_version' \
    0.3.17-wave.8.e764f85 0.3.15 0.3.17 27.0 26.0
expect_rejection macos-floor-below-27 'requires macOS 27 or later' \
    0.3.17-wave.8.e764f85 0.3.15 0.3.17 26.0 27.9

# Forms the agent's comparator cannot parse, or parses differently from how they
# read. Each one silently makes the window match nothing.
expect_rejection build-metadata-floor \
    'minimum_agent_version="0.3.15+build" is not a version' \
    0.3.17-wave.8.e764f85 0.3.15+build 0.3.17
expect_rejection underscore-ceiling \
    'maximum_agent_version="0.3.17_beta" is not a version' \
    0.3.17-wave.8.e764f85 0.3.15 0.3.17_beta
expect_rejection empty-identifier \
    'minimum_agent_version="0.3.15-." is not a version' \
    0.3.17-wave.8.e764f85 0.3.15-. 0.3.17
expect_rejection non-numeric-core-in-shipped-version \
    'BREWMDM_VERSION="0.3.17.wave.8" is not a version' \
    0.3.17.wave.8 0.3.15 0.3.17
expect_rejection oversized-numeric-component 'ten or more digits' \
    0.3.17-wave.8.e764f85 0.3.12345678901 0.3.17

# macOS bounds are plain versions; a prerelease there is always a mistake and an
# upper bound carrying one would exclude the release it names.
expect_rejection prerelease-macos-ceiling 'macOS versions are never prereleases' \
    0.3.17-wave.8.e764f85 0.3.15 0.3.17 27.0 27.9-0

# Ordering rules the agent relies on, asserted through the accept/reject
# boundary rather than by reaching into the comparison directly.
# A numeric prerelease identifier sorts below a text one, which is the whole
# reason -0 works as a floor.
expect_window numeric-identifier-below-text 0.3.15-0 0.3.17 \
    0.3.15-wave.7.83b8174 0.3.15 0.3.17
# A longer prerelease outranks its own prefix.
expect_rejection prefix-floor-excludes-nothing-shorter 'falls outside its own window' \
    0.3.15-wave.7.83b8174 0.3.15-wave.7.83b8174.1 0.3.17

# The release version must be the shape whose wave is a numeric identifier, so
# semver precedence orders releases by wave number. Everything else is refused
# before anything is signed.
shape_needle='version must be X.Y.Z-wave.N.<sha>'
expect_rejection old-textual-wave-shape "$shape_needle" \
    0.3.17-wave8.e764f85 0.3.15 0.3.17
expect_rejection variant-suffix-in-version "$shape_needle" \
    0.3.17-wave.8.e764f85-test 0.3.15 0.3.17
expect_rejection bare-release-version "$shape_needle" \
    0.3.17 0.3.15 0.3.17
expect_rejection non-hex-commit "$shape_needle" \
    0.3.17-wave.8.zzzzzzz 0.3.15 0.3.17
expect_rejection short-commit "$shape_needle" \
    0.3.17-wave.8.abc123 0.3.15 0.3.17
expect_window new-shape-accepted 0.3.15-0 0.3.17 \
    0.3.17-wave.8.e764f85 0.3.15 0.3.17

# The ordering check reads the newest version in the release ledger. Old-shape
# rows are read too, and a row that is only declared (placeholder commit) is not
# a version.
ledger_under_test="$temporary_root/ledger-ordering.md"
cat >"$ledger_under_test" <<'LEDGER'
| Date | Version | `rollback_floor` | Outcome |
| --- | --- | --- | --- |
| 2026-09-09 | `0.3.19-wave102.7d3ccf8-test` | 400 | old shape |
| 2026-09-04 | `0.3.19-wave91.2af7b88` | 400 | old shape |
| 2026-09-10 | `0.3.20-wave.9.aaaaaaa-test` | 400 | new shape |
| 2026-09-11 | `0.3.99-wave.1.<sha>-test` (declared only) | 400 | placeholder |
LEDGER
expect_window wave-10-above-wave-9 0.3.15-0 0.3.20 \
    0.3.20-wave.10.bbbbbbb 0.3.15 0.3.20
expect_rejection older-wave-refused 'does not sort above' \
    0.3.20-wave.8.bbbbbbb 0.3.15 0.3.20
# A repeated wave is refused even when its commit text sorts higher.
expect_rejection repeated-wave-refused 'does not sort above' \
    0.3.20-wave.9.fffffff 0.3.15 0.3.20
expect_rejection lower-core-refused 'does not sort above' \
    0.3.19-wave.200.bbbbbbb 0.3.15 0.3.20
expect_window higher-core-accepted 0.3.15-0 0.3.21 \
    0.3.21-wave.1.bbbbbbb 0.3.15 0.3.21

ledger_under_test="$temporary_root/ledger-wave-numbers.md"
cat >"$ledger_under_test" <<'LEDGER'
| 2026-09-10 | `0.3.20-wave.91.aaaaaaa-test` | 400 | fixture |
LEDGER
expect_window wave-102-above-wave-91 0.3.15-0 0.3.20 \
    0.3.20-wave.102.bbbbbbb 0.3.15 0.3.20

# The first new-shape release must clear the newest old-shape row by its core
# version, because `wave.N` sorts below `waveM` at one core.
ledger_under_test="$temporary_root/ledger-old-shape.md"
cat >"$ledger_under_test" <<'LEDGER'
| 2026-09-09 | `0.3.19-wave102.7d3ccf8-test` | 400 | fixture |
LEDGER
expect_rejection new-shape-same-core-as-old-refused 'does not sort above' \
    0.3.19-wave.103.bbbbbbb 0.3.15 0.3.19
expect_window new-shape-next-core-accepted 0.3.15-0 0.3.20 \
    0.3.20-wave.1.bbbbbbb 0.3.15 0.3.20

# Releases whose version carries a `stage` or `root` label are in the ledger
# too, and the agent refuses anything not above the newest of them. The scan must
# read every concrete shape, not only the wave ones.
ledger_under_test="$temporary_root/ledger-stage-root.md"
cat >"$ledger_under_test" <<'LEDGER'
| 2026-09-10 | `0.3.55-wave.1.aaaaaaa-test` | 400 | wave shape |
| 2026-09-11 | `0.3.60-stage.645e7a7-test` | 400 | stage shape |
| 2026-09-12 | `0.3.58-root.43fb4be` | 400 | root shape |
LEDGER
expect_rejection below-stage-release-refused 'does not sort above' \
    0.3.59-wave.1.bbbbbbb 0.3.15 0.3.60
# At one core, the text identifier `wave` sorts above `stage`, as the agent compares.
expect_window same-core-wave-above-stage-accepted 0.3.15-0 0.3.60 \
    0.3.60-wave.1.bbbbbbb 0.3.15 0.3.60
expect_window above-stage-release-accepted 0.3.15-0 0.3.61 \
    0.3.61-wave.1.bbbbbbb 0.3.15 0.3.61
ledger_under_test="$temporary_root/ledger-root-only.md"
cat >"$ledger_under_test" <<'LEDGER'
| 2026-09-12 | `0.3.58-root.43fb4be` | 400 | root shape |
LEDGER
expect_rejection below-root-release-refused 'does not sort above' \
    0.3.57-wave.9.bbbbbbb 0.3.15 0.3.58

ledger_under_test="$temporary_root/missing-ledger.md"
expect_rejection missing-ledger 'release ledger' \
    0.3.20-wave.1.bbbbbbb 0.3.15 0.3.20

echo 'endpoint update window normalisation tests passed'
