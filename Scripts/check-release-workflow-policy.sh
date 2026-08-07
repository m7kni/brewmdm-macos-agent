#!/bin/sh
set -eu

fail() {
    echo 'restricted release workflow policy failed' >&2
    exit 1
}

test "$#" -eq 2 || fail
workflow=$1
packager=$2
test -f "$workflow" || fail
test -f "$packager" || fail

protocol_revision='183d92d45b86670a36061a100797f6231214c36b'
checkout_action='actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1'
upload_action='actions/upload-artifact@ea165f8d65b6e75b540449e92b4886f43607fa02'

trigger_count=$(
    /usr/bin/awk '
        /^on:$/ { in_triggers = 1; next }
        in_triggers && /^[^ ]/ { exit }
        in_triggers && /^  [A-Za-z0-9_-]+:$/ { count += 1 }
        END { print count + 0 }
    ' "$workflow"
)
test "$trigger_count" -eq 1 || fail
test "$(grep -Fxc '  workflow_dispatch:' "$workflow")" -eq 1 || fail

test "$(grep -Ec '^[[:space:]]*permissions:' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '  contents: read' "$workflow")" -eq 1 || fail
if grep -Eq '^[[:space:]]+[A-Za-z0-9_-]+:[[:space:]]+(write|write-all)$|^[[:space:]]*permissions:[[:space:]]*(write-all|read-all)$' "$workflow"; then
    fail
fi
test "$(grep -Fxc "    if: github.ref == 'refs/heads/main' && github.actor == 'rknightion'" "$workflow")" -eq 1 || fail
test "$(grep -Fxc '    runs-on: macos-26' "$workflow")" -eq 1 || fail

test "$(grep -Fc "uses: $checkout_action" "$workflow")" -eq 2 || fail
test "$(grep -Fc "uses: $upload_action" "$workflow")" -eq 1 || fail
test "$(grep -Fc 'uses:' "$workflow")" -eq 3 || fail
test "$(grep -Fxc '          persist-credentials: false' "$workflow")" -eq 2 || fail
test "$(grep -Fxc '          repository: brewmdm/protocol' "$workflow")" -eq 1 || fail
test "$(grep -Fxc "          ref: $protocol_revision" "$workflow")" -eq 1 || fail
test "$(grep -Fxc "            '$protocol_revision'" "$workflow")" -eq 1 || fail
test "$(grep -Fxc '          ssh-key: ${{ secrets.BREWMDM_PROTOCOL_DEPLOY_KEY }}' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '          BREWMDM_ENDPOINT_UPDATE_LIMITS="$GITHUB_WORKSPACE/.private-dependencies/protocol/schema/endpoint-update-limits.v1.json" \' "$workflow")" -eq 2 || fail
test "$(grep -Fxc '          BREWMDM_CONTAINMENT_RUNTIME_LIMITS="$GITHUB_WORKSPACE/.private-dependencies/protocol/schema/homebrew-containment-runtime-limits.v1.json" \' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '          BREWMDM_ENDPOINT_UPDATE_TRUST_ROOTS="$GITHUB_WORKSPACE/.private-dependencies/protocol/schema/endpoint-update-trust-roots.v1.json" \' "$workflow")" -eq 1 || fail

test "$(grep -Fo '${{ secrets.' "$workflow" | wc -l | tr -d ' ')" -eq 8 || fail
for secret in \
    BREWMDM_SIGNING_CERTIFICATES_P12_BASE64 \
    BREWMDM_SIGNING_CERTIFICATES_PASSWORD \
    BREWMDM_DAEMON_PROVISIONING_PROFILE_BASE64 \
    BREWMDM_NOTARY_KEY_BASE64 \
    BREWMDM_NOTARY_KEY_ID \
    BREWMDM_NOTARY_ISSUER \
    BREWMDM_ENDPOINT_UPDATE_RELEASE_PRIVATE_KEY_BASE64
do
    test "$(grep -Fxc "          $secret: \${{ secrets.$secret }}" "$workflow")" -eq 1 || fail
done
if grep -Eq '^      [A-Z0-9_]+:.*\$\{\{ secrets\.' "$workflow"; then
    fail
fi

test "$(grep -Fxc '      - name: Run complete repository gate' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '        run: Scripts/check.sh' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '      - name: Upload protected package artifacts' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '          if-no-files-found: error' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '          path: ${{ runner.temp }}/release-artifact/' "$workflow")" -eq 1 || fail

test "$(grep -Fxc '      - name: Remove signing material' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '        if: always()' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '          security delete-keychain "$signing_keychain" >/dev/null 2>&1 || true' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '          rm -rf -- "$RUNNER_TEMP/brewmdm-signing"' "$workflow")" -eq 1 || fail

for input in \
    minimum_agent_version \
    maximum_agent_version \
    minimum_macos_version \
    maximum_macos_version \
    channel \
    rollout_ring \
    rollback_floor
do
    variable=$(printf '%s' "$input" | tr '[:lower:]' '[:upper:]')
    test "$(grep -Fxc "      BREWMDM_ENDPOINT_UPDATE_$variable: \${{ inputs.$input }}" "$workflow")" -eq 1 || fail
done
test "$(grep -Fxc '          - canary' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '          - early' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '          - broad' "$workflow")" -eq 1 || fail
if grep -Fq '          - general' "$workflow"; then
    fail
fi
test "$(grep -Fxc '          test -n "$BREWMDM_ENDPOINT_UPDATE_RELEASE_PRIVATE_KEY_BASE64"' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '          printf '\''%s'\'' "$BREWMDM_ENDPOINT_UPDATE_RELEASE_PRIVATE_KEY_BASE64" | base64 --decode > "$signing_directory/endpoint-update-release-key.pem"' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '          BREWMDM_ENDPOINT_UPDATE_RELEASE_PRIVATE_KEY="$signing_directory/endpoint-update-release-key.pem" \' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '            xcrun swift Packaging/generate-endpoint-update-manifest.swift' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '            "$endpoint_update_manifest" "$artifact_output/"' "$workflow")" -eq 1 || fail

test "$(grep -Fxc '/usr/bin/xcrun notarytool submit "$product_pkg" \' "$packager")" -eq 1 || fail
test "$(grep -Fxc '    --key "$BREWMDM_NOTARY_KEY" \' "$packager")" -eq 1 || fail
test "$(grep -Fxc '    --key-id "$BREWMDM_NOTARY_KEY_ID" \' "$packager")" -eq 1 || fail
test "$(grep -Fxc '    --issuer "$BREWMDM_NOTARY_ISSUER" \' "$packager")" -eq 1 || fail
test "$(grep -Fxc ': "${BREWMDM_ENDPOINT_UPDATE_LIMITS:?set BREWMDM_ENDPOINT_UPDATE_LIMITS}"' "$packager")" -eq 1 || fail
test "$(grep -Fxc ': "${BREWMDM_CONTAINMENT_RUNTIME_LIMITS:?set BREWMDM_CONTAINMENT_RUNTIME_LIMITS}"' "$packager")" -eq 1 || fail
test "$(grep -Fxc 'BREWMDM_ENDPOINT_UPDATE_LIMITS="$BREWMDM_ENDPOINT_UPDATE_LIMITS" \' "$packager")" -eq 1 || fail
test "$(grep -Fxc 'BREWMDM_CONTAINMENT_RUNTIME_LIMITS="$BREWMDM_CONTAINMENT_RUNTIME_LIMITS" \' "$packager")" -eq 1 || fail
if grep -Eiq -- '--keychain-profile|store-credentials|gh[[:space:]]+release|actions/create-release|allow_test_only|rollback.*private|private.*rollback|sign.*rollback|rollback.*sign' "$workflow" "$packager"; then
    fail
fi

echo 'restricted release workflow policy passed'
