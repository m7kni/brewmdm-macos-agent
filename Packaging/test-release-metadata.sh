#!/bin/sh
set -eu

# Under `set -e`, a bare failing `test`/command exits silently with no
# diagnostic at all -- CI then shows only "Process completed with exit
# code 1" (see Scripts/resolve-protocol-root.sh's header). Name the exact
# command and line that failed before the shell unwinds.
set -o errtrace
trap 'case $- in *e*) echo "test-release-metadata: FAILED at line $LINENO: $BASH_COMMAND (exit $?)" >&2;; esac' ERR

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
temporary_directory=$(mktemp -d "${TMPDIR:-/tmp}/brewmdm-release-metadata-test.XXXXXX")
trap 'rm -rf -- "$temporary_directory"' EXIT HUP INT TERM
protocol_root=${BREWMDM_PROTOCOL_ROOT:-"$repo_root/.build/checkouts/brewmdm-protocol"}
limits="$protocol_root/schema/endpoint-update-limits.v1.json"
test -f "$limits"
maximum_package_size=$(/usr/bin/plutil -extract maximumPackageSizeBytes raw -o - "$limits")

missing_limits_package="$temporary_directory/BrewMDM-missing-limits.pkg"
printf 'fixture\n' > "$missing_limits_package"
if BREWMDM_RELEASE_PACKAGE="$missing_limits_package" \
    BREWMDM_VERSION=0.0.0 \
    BREWMDM_BUILD_VARIANT=production \
    BREWMDM_PRODUCT_IDENTIFIER_PREFIX=app.brewmdm \
    BREWMDM_SOURCE_REVISION=0123456789abcdef0123456789abcdef01234567 \
    BREWMDM_BUILD_TIMESTAMP=2026-08-05T12:34:56Z \
        "$repo_root/Packaging/generate-release-metadata.sh" \
        >"$temporary_directory/missing-limits.stdout" \
        2>"$temporary_directory/missing-limits.stderr"; then
    echo 'release metadata unexpectedly accepted missing endpoint-update limits' >&2
    exit 1
fi
test ! -s "$temporary_directory/missing-limits.stdout"
test -s "$temporary_directory/missing-limits.stderr"

generate_metadata() {
    package=$1
    BREWMDM_RELEASE_PACKAGE="$package" \
    BREWMDM_VERSION=0.0.0 \
    BREWMDM_BUILD_VARIANT=production \
    BREWMDM_PRODUCT_IDENTIFIER_PREFIX=app.brewmdm \
    BREWMDM_SOURCE_REVISION=0123456789abcdef0123456789abcdef01234567 \
    BREWMDM_BUILD_TIMESTAMP=2026-08-05T12:34:56Z \
    BREWMDM_ENDPOINT_UPDATE_LIMITS="$limits" \
        "$repo_root/Packaging/generate-release-metadata.sh"
}

package="$temporary_directory/BrewMDM-0.0.0-production.pkg"
printf 'signed and stapled package fixture\n' > "$package"

generate_metadata "$package"

digest=$(/usr/bin/shasum -a 256 "$package" | /usr/bin/awk '{ print $1 }')
byte_size=$(/usr/bin/stat -f '%z' "$package")
sidecar="$package.sha256"
provenance="$package.provenance.json"

test "$(/usr/bin/awk '{ print $1 }' "$sidecar")" = "$digest"
test "$(/usr/bin/awk '{ print $2 }' "$sidecar")" = "$(basename "$package")"
test "$(/usr/bin/plutil -extract schemaVersion raw -o - "$provenance")" = brewmdm.release-provenance/v1
test "$(/usr/bin/plutil -extract package.filename raw -o - "$provenance")" = "$(basename "$package")"
test "$(/usr/bin/plutil -extract package.identifier raw -o - "$provenance")" = app.brewmdm.agent.production
test "$(/usr/bin/plutil -extract package.version raw -o - "$provenance")" = 0.0.0-production
test "$(/usr/bin/plutil -extract package.sha256 raw -o - "$provenance")" = "$digest"
test "$(/usr/bin/plutil -extract package.byteSize raw -o - "$provenance")" = "$byte_size"
test "$(/usr/bin/plutil -extract source.repository raw -o - "$provenance")" = m7kni/brewmdm-macos-agent
test "$(/usr/bin/plutil -extract source.revision raw -o - "$provenance")" = 0123456789abcdef0123456789abcdef01234567
test "$(/usr/bin/plutil -extract build.timestamp raw -o - "$provenance")" = 2026-08-05T12:34:56Z
test "$(/usr/bin/plutil -extract build.variant raw -o - "$provenance")" = production

below_maximum="$temporary_directory/BrewMDM-below-maximum.pkg"
exact_maximum="$temporary_directory/BrewMDM-exact-maximum.pkg"
above_maximum="$temporary_directory/BrewMDM-above-maximum.pkg"
/usr/sbin/mkfile -n "$((maximum_package_size - 1))" "$below_maximum"
/usr/sbin/mkfile -n "$maximum_package_size" "$exact_maximum"
/usr/sbin/mkfile -n "$((maximum_package_size + 1))" "$above_maximum"

BREWMDM_RELEASE_PACKAGE="$below_maximum" \
BREWMDM_ENDPOINT_UPDATE_LIMITS="$limits" \
    "$repo_root/Packaging/generate-release-metadata.sh" --validate-size
test ! -e "$below_maximum.sha256"
test ! -e "$below_maximum.provenance.json"
BREWMDM_RELEASE_PACKAGE="$exact_maximum" \
BREWMDM_ENDPOINT_UPDATE_LIMITS="$limits" \
    "$repo_root/Packaging/generate-release-metadata.sh" --validate-size
test ! -e "$exact_maximum.sha256"
test ! -e "$exact_maximum.provenance.json"

if generate_metadata "$above_maximum"; then
    echo 'release metadata unexpectedly accepted an oversized package' >&2
    exit 1
fi
test ! -e "$above_maximum.sha256"
test ! -e "$above_maximum.provenance.json"

echo 'release metadata test passed'
