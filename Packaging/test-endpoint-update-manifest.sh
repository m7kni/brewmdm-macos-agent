#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
protocol_root=${BREWMDM_PROTOCOL_ROOT:-"$repo_root/.build/checkouts/protocol"}
limits="$protocol_root/schema/endpoint-update-limits.v1.json"
roots_source="$protocol_root/schema/endpoint-update-trust-roots.v1.json"
signer="$repo_root/Packaging/generate-endpoint-update-manifest.swift"
temporary_directory=$(mktemp -d "${TMPDIR:-/tmp}/brewmdm-endpoint-update-manifest.XXXXXX")
trap 'rm -rf -- "$temporary_directory"' EXIT HUP INT TERM
umask 077

test -f "$limits"
test -f "$roots_source"
test -f "$signer"

package="$temporary_directory/BrewMDM-0.3.0-test.pkg"
printf 'endpoint update package fixture\n' > "$package"
BREWMDM_RELEASE_PACKAGE="$package" \
BREWMDM_VERSION=0.3.0 \
BREWMDM_BUILD_VARIANT=test \
BREWMDM_PRODUCT_IDENTIFIER_PREFIX=uk.brewmdm \
BREWMDM_SOURCE_REVISION=0123456789abcdef0123456789abcdef01234567 \
BREWMDM_BUILD_TIMESTAMP=2026-08-07T10:00:00Z \
BREWMDM_ENDPOINT_UPDATE_LIMITS="$limits" \
    "$repo_root/Packaging/generate-release-metadata.sh"

private_key="$temporary_directory/release-private.pem"
/usr/bin/openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 \
    -out "$private_key" 2>/dev/null
public_key=$(
    /usr/bin/openssl pkey -in "$private_key" -pubout -outform DER 2>/dev/null \
        | /usr/bin/tail -c 65 \
        | /usr/bin/openssl base64 -A \
        | /usr/bin/tr '+/' '-_' \
        | /usr/bin/tr -d '='
)
roots="$temporary_directory/roots.json"
# Exercise a valid dual-variant artifact with production listed first.
python3 -I - "$roots_source" "$roots" <<'PY'
import json
import sys

with open(sys.argv[1]) as source:
    artifact = json.load(source)
for role in ("projectRelease", "rollback"):
    active = artifact["official"][role]["active"]
    if sum(root["eligibility"] == "production" for root in active) != 1:
        sys.exit(f"expected one active production {role} root in the fixture")
    active.sort(key=lambda root: root["eligibility"] != "production")
with open(sys.argv[2], "w") as fixture:
    json.dump(artifact, fixture)
PY
# `active` is a list carrying one root per eligibility. Assert which slot the
# test-only lineage occupies rather than assuming, so a reordered file fails
# loudly here instead of quietly signing under the production root.
test "$(/usr/bin/plutil -extract official.projectRelease.active.0.eligibility raw -o - "$roots")" = test-only || {
    echo 'base fixture requires test-only projectRelease at active index 0' >&2
    exit 1
}
/usr/bin/plutil -replace official.projectRelease.active.0.publicKey -string "$public_key" "$roots"

run_signer() {
    BREWMDM_RELEASE_PACKAGE="$package" \
    BREWMDM_RELEASE_PROVENANCE="$package.provenance.json" \
    BREWMDM_ENDPOINT_UPDATE_LIMITS="$limits" \
    BREWMDM_ENDPOINT_UPDATE_TRUST_ROOTS="$roots" \
    BREWMDM_ENDPOINT_UPDATE_RELEASE_PRIVATE_KEY="$private_key" \
    BREWMDM_ENDPOINT_UPDATE_MANIFEST_OUTPUT="$temporary_directory/manifest.json" \
    BREWMDM_ENDPOINT_UPDATE_MINIMUM_AGENT_VERSION="${test_minimum_agent_version:-0.2.0-0}" \
    BREWMDM_ENDPOINT_UPDATE_MAXIMUM_AGENT_VERSION=0.3.0 \
    BREWMDM_ENDPOINT_UPDATE_MINIMUM_MACOS_VERSION=27.0 \
    BREWMDM_ENDPOINT_UPDATE_MAXIMUM_MACOS_VERSION=27.99 \
    BREWMDM_ENDPOINT_UPDATE_DEVELOPER_TEAM_IDENTIFIER=YU65KTP3N8 \
    BREWMDM_ENDPOINT_UPDATE_CHANNEL=stable \
    BREWMDM_ENDPOINT_UPDATE_ROLLOUT_RING="${test_rollout_ring:-canary}" \
    BREWMDM_ENDPOINT_UPDATE_ROLLBACK_FLOOR=300 \
    BREWMDM_VERSION=0.3.0 \
    BREWMDM_BUILD_VARIANT="${test_build_variant:-test}" \
        /usr/bin/xcrun swift "$signer"
}

if run_signer >"$temporary_directory/default.stdout" 2>"$temporary_directory/default.stderr"; then
    echo 'endpoint update signer unexpectedly accepted test-only roots by default' >&2
    exit 1
fi
test ! -s "$temporary_directory/default.stdout"
test "$(cat "$temporary_directory/default.stderr")" = \
    'endpoint update manifest generation failed'
test ! -e "$temporary_directory/manifest.json"

for test_rollout_ring in canary early broad; do
    export test_rollout_ring
    BREWMDM_ENDPOINT_UPDATE_ALLOW_TEST_ONLY=1 run_signer
    test "$(/usr/bin/plutil -extract rolloutRing raw -o - "$temporary_directory/manifest.json")" = \
        "$test_rollout_ring"
    /bin/rm -f "$temporary_directory/manifest.json"
done
unset test_rollout_ring
BREWMDM_ENDPOINT_UPDATE_ALLOW_TEST_ONLY=1 run_signer
test "$(/usr/bin/plutil -extract projectTrustRootId raw -o - "$temporary_directory/manifest.json")" = \
    "$(/usr/bin/plutil -extract official.projectRelease.active.0.id raw -o - "$roots")"
test "$(/usr/bin/plutil -extract packageIdentifier raw -o - "$temporary_directory/manifest.json")" = \
    uk.brewmdm.agent.test
test "$(/usr/bin/plutil -extract releaseVersion raw -o - "$temporary_directory/manifest.json")" = \
    0.3.0-test
test "$(/usr/bin/plutil -extract packageSizeBytes raw -o - "$temporary_directory/manifest.json")" = \
    "$(/usr/bin/stat -f '%z' "$package")"
issued_at=$(/usr/bin/plutil -extract issuedAt raw -o - "$temporary_directory/manifest.json")
expires_at=$(/usr/bin/plutil -extract expiresAt raw -o - "$temporary_directory/manifest.json")
validity=$(/usr/bin/plutil -extract manifestValiditySeconds raw -o - "$limits")
test "$((expires_at - issued_at))" -eq "$validity"
signature=$(/usr/bin/plutil -extract signature raw -o - "$temporary_directory/manifest.json")
test "${#signature}" -eq \
    "$(/usr/bin/plutil -extract signatureBase64urlCharacters raw -o - "$limits")"

/bin/rm -f "$temporary_directory/manifest.json"
/bin/chmod 0644 "$private_key"
if BREWMDM_ENDPOINT_UPDATE_ALLOW_TEST_ONLY=1 run_signer \
    >"$temporary_directory/permissions.stdout" 2>"$temporary_directory/permissions.stderr"; then
    echo 'endpoint update signer accepted a group-readable private key' >&2
    exit 1
fi
test ! -s "$temporary_directory/permissions.stdout"
test "$(cat "$temporary_directory/permissions.stderr")" = \
    'endpoint update manifest generation failed'
test ! -e "$temporary_directory/manifest.json"

/bin/chmod 0600 "$private_key"
# A plain X.Y.Z floor excludes every X.Y.Z-wave.N.<sha> agent, which is every
# agent there is, and the endpoint rejects it silently on each poll. The window
# is inside the signed bytes, so this must fail here rather than after a
# notarisation. Unlike every other rejection, it names the correct form: the
# operator can act on it and no key material is involved.
/bin/rm -f "$temporary_directory/manifest.json"
test_minimum_agent_version=0.2.0
export test_minimum_agent_version
if BREWMDM_ENDPOINT_UPDATE_ALLOW_TEST_ONLY=1 run_signer \
    >"$temporary_directory/bare-floor.stdout" 2>"$temporary_directory/bare-floor.stderr"; then
    echo 'endpoint update signer accepted a floor that excludes every agent' >&2
    exit 1
fi
unset test_minimum_agent_version
test ! -s "$temporary_directory/bare-floor.stdout"
grep -Fq 'Use 0.2.0-0.' "$temporary_directory/bare-floor.stderr"
test ! -e "$temporary_directory/manifest.json"

# A bound the comparator cannot parse makes the window match nothing, with no
# signal anywhere. Build metadata is excluded from semver precedence, so it
# looks meaningful and changes nothing.
test_minimum_agent_version=0.2.0+build
export test_minimum_agent_version
if BREWMDM_ENDPOINT_UPDATE_ALLOW_TEST_ONLY=1 run_signer \
    >"$temporary_directory/metadata-floor.stdout" 2>"$temporary_directory/metadata-floor.stderr"; then
    echo 'endpoint update signer accepted a floor carrying build metadata' >&2
    exit 1
fi
unset test_minimum_agent_version
test ! -s "$temporary_directory/metadata-floor.stdout"
test "$(cat "$temporary_directory/metadata-floor.stderr")" = \
    'endpoint update manifest generation failed'
test ! -e "$temporary_directory/manifest.json"

test_build_variant=production
export test_build_variant
if BREWMDM_ENDPOINT_UPDATE_ALLOW_TEST_ONLY=1 run_signer \
    >"$temporary_directory/production.stdout" 2>"$temporary_directory/production.stderr"; then
    echo 'endpoint update signer accepted test-only roots for a production build' >&2
    exit 1
fi
unset test_build_variant
test ! -s "$temporary_directory/production.stdout"
test "$(cat "$temporary_directory/production.stderr")" = \
    'endpoint update manifest generation failed'
test ! -e "$temporary_directory/manifest.json"

echo 'endpoint update manifest signer tests passed'
