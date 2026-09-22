#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
normalizer="$repo_root/Scripts/normalize-endpoint-update-window.sh"
temporary_root=$(mktemp -d "${TMPDIR:-/tmp}/brewmdm-endpoint-update-window.XXXXXX")
trap 'rm -rf -- "$temporary_root"' EXIT HUP INT TERM

run() {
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
    0.3.17-wave8.e764f85 0.3.15 0.3.17

# A floor already written in the prerelease-inclusive form is left alone, and an
# operator who wants a genuinely higher floor can still express one.
expect_window explicit-floor-untouched 0.3.15-0 0.3.17 \
    0.3.17-wave8.e764f85 0.3.15-0 0.3.17
expect_window narrower-floor-untouched 0.3.16-wave8 0.3.17 \
    0.3.17-wave8.e764f85 0.3.16-wave8 0.3.17

# The ceiling must NOT be normalised: a bare X.Y.Z already outranks every
# prerelease of X.Y.Z, so appending -0 would exclude the builds it must admit.
expect_window ceiling-untouched 0.3.15-0 0.3.17 \
    0.3.17-wave8.e764f85 0.3.15 0.3.17

# The window has to admit the version it ships, because the endpoint re-checks
# it against the newly running agent when it reports the terminal outcome.
expect_rejection ceiling-below-shipped-version 'falls outside its own window' \
    0.3.17-wave8.e764f85 0.3.15 0.3.16
expect_rejection floor-above-shipped-version 'falls outside its own window' \
    0.3.17-wave8.e764f85 0.3.18 0.3.19

# A shipped version equal to the ceiling's core is the normal case: the built
# agent is a prerelease and therefore below it.
expect_window shipped-prerelease-under-ceiling 0.3.17-0 0.3.17 \
    0.3.17-wave8.e764f85 0.3.17 0.3.17

# An inverted window admits nothing and must not reach a notarisation.
expect_rejection inverted-window 'is above maximum_agent_version' \
    0.3.17-wave8.e764f85 0.3.18-0 0.3.16
expect_rejection inverted-macos-window 'is above maximum_macos_version' \
    0.3.17-wave8.e764f85 0.3.15 0.3.17 27.0 26.0
expect_rejection macos-floor-below-27 'requires macOS 27 or later' \
    0.3.17-wave8.e764f85 0.3.15 0.3.17 26.0 27.9

# Forms the agent's comparator cannot parse, or parses differently from how they
# read. Each one silently makes the window match nothing.
expect_rejection build-metadata-floor \
    'minimum_agent_version="0.3.15+build" is not a version' \
    0.3.17-wave8.e764f85 0.3.15+build 0.3.17
expect_rejection underscore-ceiling \
    'maximum_agent_version="0.3.17_beta" is not a version' \
    0.3.17-wave8.e764f85 0.3.15 0.3.17_beta
expect_rejection empty-identifier \
    'minimum_agent_version="0.3.15-." is not a version' \
    0.3.17-wave8.e764f85 0.3.15-. 0.3.17
expect_rejection non-numeric-core-in-shipped-version \
    'BREWMDM_VERSION="0.3.17.wave8" is not a version' \
    0.3.17.wave8 0.3.15 0.3.17
expect_rejection oversized-numeric-component 'ten or more digits' \
    0.3.17-wave8.e764f85 0.3.12345678901 0.3.17

# macOS bounds are plain versions; a prerelease there is always a mistake and an
# upper bound carrying one would exclude the release it names.
expect_rejection prerelease-macos-ceiling 'macOS versions are never prereleases' \
    0.3.17-wave8.e764f85 0.3.15 0.3.17 27.0 27.9-0

# Ordering rules the agent relies on, asserted through the accept/reject
# boundary rather than by reaching into the comparison directly.
# A numeric prerelease identifier sorts below a text one, which is the whole
# reason -0 works as a floor.
expect_window numeric-identifier-below-text 0.3.15-0 0.3.17 \
    0.3.15-wave7.83b8174 0.3.15 0.3.17
# A longer prerelease outranks its own prefix.
expect_rejection prefix-floor-excludes-nothing-shorter 'falls outside its own window' \
    0.3.15-wave7 0.3.15-wave7.1 0.3.17

echo 'endpoint update window normalisation tests passed'
