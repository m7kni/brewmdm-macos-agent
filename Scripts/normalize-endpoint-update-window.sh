#!/bin/sh
set -eu

# Validates the dispatched endpoint-update compatibility window and prints the
# EFFECTIVE agent-version bounds as `NAME=value` lines for the manifest signer.
#
# Why this exists: every BrewMDM agent version is a semver PRERELEASE
# (`X.Y.Z-wave.N.<sha>`), and a prerelease sorts BELOW the same release. A window
# whose floor is a plain `X.Y.Z` therefore excludes the entire fleet, and the
# agent rejects it silently on every poll. Release b79f3e8a shipped that way and
# sat `assigned` for two hours with zero package requests. See macos-agent#40.
#
# So a bare `X.Y.Z` floor is normalised to `X.Y.Z-0` -- the lowest prerelease of
# that version -- and anything whose meaning is not decidable is rejected here,
# BEFORE the build and the Apple notarisation, rather than after signing.
#
# The comparison below mirrors `parseVersion`/`compare` in
# `Sources/BrewMDMEndpointUpdate/EndpointUpdateTestRootVerifier.swift`, which is
# the authority. Changing one without the other reintroduces exactly the class of
# silently-unmatchable manifest this guards.

# Byte-order comparison, so text prerelease identifiers order the same way here
# as they do against Swift's `String` comparison in the agent.
LC_ALL=C
export LC_ALL

: "${BREWMDM_VERSION_INPUT:?set BREWMDM_VERSION_INPUT}"
: "${BREWMDM_ENDPOINT_UPDATE_MINIMUM_AGENT_VERSION_INPUT:?set BREWMDM_ENDPOINT_UPDATE_MINIMUM_AGENT_VERSION_INPUT}"
: "${BREWMDM_ENDPOINT_UPDATE_MAXIMUM_AGENT_VERSION_INPUT:?set BREWMDM_ENDPOINT_UPDATE_MAXIMUM_AGENT_VERSION_INPUT}"
: "${BREWMDM_ENDPOINT_UPDATE_MINIMUM_MACOS_VERSION:?set BREWMDM_ENDPOINT_UPDATE_MINIMUM_MACOS_VERSION}"
: "${BREWMDM_ENDPOINT_UPDATE_MAXIMUM_MACOS_VERSION:?set BREWMDM_ENDPOINT_UPDATE_MAXIMUM_MACOS_VERSION}"

fail() {
    echo "endpoint update compatibility window rejected: $1" >&2
    exit 1
}

# The grammar the agent's comparator can actually parse. Build metadata (`+`)
# is refused rather than ignored: semver excludes it from precedence, so a bound
# carrying it does not mean what it appears to. An underscore is refused because
# the comparator fails to parse it, and a bound it cannot parse makes the window
# match nothing at all -- with no signal anywhere.
check_grammar() {
    if ! printf '%s\n' "$2" | /usr/bin/grep -Eq \
        '^[0-9]+(\.[0-9]+)*(-[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?$'
    then
        fail "$1=\"$2\" is not a version this update path can compare. Use X.Y.Z or X.Y.Z-<prerelease>; build metadata (+...) and underscores are refused because they make the window match nothing."
    fi
    # The comparison below evaluates numeric runs as awk numbers, which are
    # doubles. Bound their width so every comparison it performs is exact.
    if printf '%s\n' "$2" | /usr/bin/grep -Eq '(^|[.-])[0-9]{10,}([.-]|$)'; then
        fail "$1=\"$2\" carries a numeric component of ten or more digits, which cannot be compared exactly."
    fi
}

is_bare() {
    case $1 in
        *-*) return 1 ;;
        *) return 0 ;;
    esac
}

# Prints -1, 0 or 1 for left below, equal to, or above right.
semver_compare() {
    /usr/bin/awk -v left="$1" -v right="$2" '
        function core_of(v,   dash) {
            dash = index(v, "-")
            return dash ? substr(v, 1, dash - 1) : v
        }
        function pre_of(v,    dash) {
            dash = index(v, "-")
            return dash ? substr(v, dash + 1) : ""
        }
        function compare_core(a, b,   ai, bi, an, bn, i, x, y) {
            an = split(a, ai, ".")
            bn = split(b, bi, ".")
            for (i = 1; i <= an || i <= bn; i++) {
                x = (i <= an) ? ai[i] + 0 : 0
                y = (i <= bn) ? bi[i] + 0 : 0
                if (x < y) return -1
                if (x > y) return 1
            }
            return 0
        }
        function compare_pre(a, b,   ai, bi, an, bn, i, x, y, xn, yn) {
            if (a == "" && b == "") return 0
            # A release outranks any prerelease of the same core version. This
            # single rule is what made the plain X.Y.Z floor exclude the fleet.
            if (a == "") return 1
            if (b == "") return -1
            an = split(a, ai, ".")
            bn = split(b, bi, ".")
            for (i = 1; i <= an && i <= bn; i++) {
                x = ai[i]
                y = bi[i]
                xn = (x ~ /^[0-9]+$/)
                yn = (y ~ /^[0-9]+$/)
                if (xn && yn) {
                    if (x + 0 < y + 0) return -1
                    if (x + 0 > y + 0) return 1
                } else if (xn) {
                    return -1
                } else if (yn) {
                    return 1
                } else {
                    if (x < y) return -1
                    if (x > y) return 1
                }
            }
            if (an == bn) return 0
            return (an < bn) ? -1 : 1
        }
        BEGIN {
            result = compare_core(core_of(left), core_of(right))
            if (result == 0) result = compare_pre(pre_of(left), pre_of(right))
            print result
        }
    '
}

check_grammar BREWMDM_VERSION "$BREWMDM_VERSION_INPUT"

# The shipped version has one shape: the wave is its own NUMERIC identifier, so
# semver precedence orders releases by wave number (`wave.102` above `wave.91`).
# The old `waveN` text identifier compared as text, which put `wave102` below
# `wave91`. The build variant is appended by the packager and is not part of it.
if ! printf '%s\n' "$BREWMDM_VERSION_INPUT" | /usr/bin/grep -Eq \
    '^[0-9]+\.[0-9]+\.[0-9]+-wave\.[0-9]+\.[0-9a-f]{7,12}$'
then
    fail "version=\"$BREWMDM_VERSION_INPUT\" is not a release version shape this update path orders. The version must be X.Y.Z-wave.N.<sha>: N a number, <sha> 7 to 12 lowercase hex digits, and no build variant suffix."
fi

# A release must sort above every one already in the ledger, compared without the
# commit so a repeated wave is refused rather than ordered by hex text. The first
# release in the new shape therefore also raises Z: `wave.N` sorts below the old
# `waveM` at the same X.Y.Z. Every concrete shape the ledger records counts, the
# `stage.<sha>` and `root.<sha>` labels as well as the wave ones, because an
# endpoint can be running any of them and the agent refuses a non-forward update.
release_ledger=${BREWMDM_RELEASE_LEDGER:-$(dirname -- "$0")/../docs/endpoint-update-release.md}
[ -r "$release_ledger" ] || fail "release ledger \"$release_ledger\" is not readable, so the version cannot be checked against earlier releases."
ledger_versions=$(/usr/bin/grep -Eo \
    '`[0-9]+\.[0-9]+\.[0-9]+-[a-z]+(\.?[0-9]+)?\.[0-9a-f]{7,12}(-(test|production))?`' \
    "$release_ledger" | tr -d '`' | /usr/bin/sed -E 's/-(test|production)$//; s/\.[0-9a-f]+$//' || true)
latest_released=
for ledger_version in $ledger_versions; do
    if [ -z "$latest_released" ] \
        || [ "$(semver_compare "$ledger_version" "$latest_released")" = 1 ]
    then
        latest_released=$ledger_version
    fi
done
if [ -n "$latest_released" ] \
    && [ "$(semver_compare "${BREWMDM_VERSION_INPUT%.*}" "$latest_released")" != 1 ]
then
    fail "version=\"$BREWMDM_VERSION_INPUT\" does not sort above the newest released version \"$latest_released\" in docs/endpoint-update-release.md. Raise the wave number, or X.Y.Z when the newest release is in the old waveN shape."
fi
check_grammar minimum_agent_version "$BREWMDM_ENDPOINT_UPDATE_MINIMUM_AGENT_VERSION_INPUT"
check_grammar maximum_agent_version "$BREWMDM_ENDPOINT_UPDATE_MAXIMUM_AGENT_VERSION_INPUT"
check_grammar minimum_macos_version "$BREWMDM_ENDPOINT_UPDATE_MINIMUM_MACOS_VERSION"
check_grammar maximum_macos_version "$BREWMDM_ENDPOINT_UPDATE_MAXIMUM_MACOS_VERSION"

# macOS never ships a semver prerelease, and the agent reports its version as a
# plain `27.0`. A prerelease bound here is always a mistake, and an upper bound
# carrying one would silently exclude the release it names.
for macos_bound in \
    "minimum_macos_version=$BREWMDM_ENDPOINT_UPDATE_MINIMUM_MACOS_VERSION" \
    "maximum_macos_version=$BREWMDM_ENDPOINT_UPDATE_MAXIMUM_MACOS_VERSION"
do
    if ! is_bare "${macos_bound#*=}"; then
        fail "$macos_bound carries a prerelease component. macOS versions are never prereleases; use a plain X.Y."
    fi
done

if [ "$(semver_compare \
    "$BREWMDM_ENDPOINT_UPDATE_MINIMUM_MACOS_VERSION" \
    "$BREWMDM_ENDPOINT_UPDATE_MAXIMUM_MACOS_VERSION")" = 1 ]
then
    fail "minimum_macos_version=\"$BREWMDM_ENDPOINT_UPDATE_MINIMUM_MACOS_VERSION\" is above maximum_macos_version=\"$BREWMDM_ENDPOINT_UPDATE_MAXIMUM_MACOS_VERSION\"."
fi

if [ "$(semver_compare "$BREWMDM_ENDPOINT_UPDATE_MINIMUM_MACOS_VERSION" "27.0")" = -1 ]; then
    fail "minimum_macos_version=\"$BREWMDM_ENDPOINT_UPDATE_MINIMUM_MACOS_VERSION\" requires macOS 27 or later."
fi

# The floor is the direction that breaks. `X.Y.Z-0` is the lowest prerelease of
# X.Y.Z -- a numeric identifier sorts below every text one -- so it admits
# `X.Y.Z` itself and every `X.Y.Z-wave.N.<sha>` built for it, which is what the
# input description has always claimed a bare `X.Y.Z` means.
minimum_agent_version=$BREWMDM_ENDPOINT_UPDATE_MINIMUM_AGENT_VERSION_INPUT
if is_bare "$minimum_agent_version"; then
    minimum_agent_version="$minimum_agent_version-0"
    echo "endpoint update compatibility window: minimum_agent_version=\"$BREWMDM_ENDPOINT_UPDATE_MINIMUM_AGENT_VERSION_INPUT\" normalised to \"$minimum_agent_version\" so it admits that version's prereleases." >&2
fi

# The ceiling needs no normalisation and must not get one: a bare `X.Y.Z`
# already outranks every `X.Y.Z-wave.N.<sha>`, so it admits them and the release
# itself. Appending `-0` here would exclude every prerelease it is meant to
# cover, which is the same defect facing the other way.
maximum_agent_version=$BREWMDM_ENDPOINT_UPDATE_MAXIMUM_AGENT_VERSION_INPUT

if [ "$(semver_compare "$minimum_agent_version" "$maximum_agent_version")" = 1 ]; then
    fail "minimum_agent_version=\"$minimum_agent_version\" is above maximum_agent_version=\"$maximum_agent_version\"; the window admits nothing."
fi

# The manifest must admit the version it ships. `EndpointUpdateStager.staged()`
# range-checks the RUNNING agent against this window and is called on every poll
# by `stageForward`, so an endpoint that has just applied this package and still
# holds the staged slot re-reads the same window as its NEW version. A ceiling
# below the shipped version makes that read throw, and #39's empty catch makes it
# silent -- the ceiling's version of the floor defect. The terminal-outcome read
# is deliberately exempt: `stagedForTerminalOutcome()` skips target matching, so
# the outcome report itself survives a window it no longer fits.
if [ "$(semver_compare "$BREWMDM_VERSION_INPUT" "$minimum_agent_version")" = -1 ] \
    || [ "$(semver_compare "$BREWMDM_VERSION_INPUT" "$maximum_agent_version")" = 1 ]
then
    fail "version=\"$BREWMDM_VERSION_INPUT\" falls outside its own window [$minimum_agent_version, $maximum_agent_version]. After applying this package the endpoint runs that version and re-checks the window to report the outcome, so it must be inside it."
fi

echo "endpoint update compatibility window: agent [$minimum_agent_version, $maximum_agent_version], macOS [$BREWMDM_ENDPOINT_UPDATE_MINIMUM_MACOS_VERSION, $BREWMDM_ENDPOINT_UPDATE_MAXIMUM_MACOS_VERSION], shipping $BREWMDM_VERSION_INPUT." >&2

printf 'BREWMDM_ENDPOINT_UPDATE_MINIMUM_AGENT_VERSION=%s\n' "$minimum_agent_version"
printf 'BREWMDM_ENDPOINT_UPDATE_MAXIMUM_AGENT_VERSION=%s\n' "$maximum_agent_version"
