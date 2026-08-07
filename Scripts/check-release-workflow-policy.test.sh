#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
checker="$repo_root/Scripts/check-release-workflow-policy.sh"
workflow="$repo_root/.github/workflows/release-package.yml"
packager="$repo_root/Packaging/build-package.sh"
temporary_root=$(mktemp -d "${TMPDIR:-/tmp}/brewmdm-release-workflow-policy.XXXXXX")
trap 'rm -rf -- "$temporary_root"' EXIT HUP INT TERM

expect_failure() {
    name=$1
    candidate_workflow=$2
    candidate_packager=$3
    if "$checker" "$candidate_workflow" "$candidate_packager" \
        >"$temporary_root/$name.stdout" 2>"$temporary_root/$name.stderr"; then
        echo "release workflow policy unexpectedly accepted $name" >&2
        exit 1
    fi
    test ! -s "$temporary_root/$name.stdout"
    test "$(cat "$temporary_root/$name.stderr")" = 'restricted release workflow policy failed'
}

"$checker" "$workflow" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/workflow_dispatch:/workflow_dispatch:\n  push:/' "$temporary_root/workflow.yml"
expect_failure added-push-trigger "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e "s/github\.actor == 'rknightion'/github.actor == 'someone-else'/" \
    "$temporary_root/workflow.yml"
expect_failure changed-actor "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e "s#refs/heads/main#refs/heads/release#" "$temporary_root/workflow.yml"
expect_failure changed-branch "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/contents: read/contents: write/' "$temporary_root/workflow.yml"
expect_failure write-permission "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e \
    's/4e2a82435568e641d254467054db777024baa0ce/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/' \
    "$temporary_root/workflow.yml"
expect_failure changed-protocol-revision "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e \
    's/^          BREWMDM_SIGNING_CERTIFICATES_P12_BASE64:/      BREWMDM_SIGNING_CERTIFICATES_P12_BASE64:/m' \
    "$temporary_root/workflow.yml"
expect_failure job-scoped-signing-secret "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/if: always\(\)/if: success()/' "$temporary_root/workflow.yml"
expect_failure conditional-cleanup "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e \
    's/xcrun swift Packaging\/generate-endpoint-update-manifest\.swift/true/' \
    "$temporary_root/workflow.yml"
expect_failure missing-update-manifest-signing "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e \
    's/BREWMDM_VERSION="\$BREWMDM_VERSION_INPUT" \\/BREWMDM_ENDPOINT_UPDATE_ALLOW_TEST_ONLY=1 \\/' \
    "$temporary_root/workflow.yml"
expect_failure test-root-release-signing "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e \
    's/BREWMDM_ENDPOINT_UPDATE_RELEASE_PRIVATE_KEY_BASE64/BREWMDM_ENDPOINT_UPDATE_ROLLBACK_PRIVATE_KEY_BASE64/g' \
    "$temporary_root/workflow.yml"
expect_failure automated-rollback-private-key "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e \
    's/actions\/upload-artifact\@ea165f8d65b6e75b540449e92b4886f43607fa02/actions\/upload-artifact\@main/' \
    "$temporary_root/workflow.yml"
expect_failure mutable-action "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's/if-no-files-found: error/if-no-files-found: warn/' \
    "$temporary_root/workflow.yml"
expect_failure optional-artifact "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's#\.private-dependencies/protocol/schema/endpoint-update-limits\.v1\.json#wrong/limits.json#' \
    "$temporary_root/workflow.yml"
expect_failure changed-package-limits-source "$temporary_root/workflow.yml" "$packager"

cp "$workflow" "$temporary_root/workflow.yml"
perl -0pi -e 's#\.private-dependencies/protocol/schema/homebrew-containment-runtime-limits\.v1\.json#wrong/containment-limits.json#' \
    "$temporary_root/workflow.yml"
expect_failure changed-containment-limits-source "$temporary_root/workflow.yml" "$packager"

cp "$packager" "$temporary_root/build-package.sh"
perl -0pi -e 's/--key "\$BREWMDM_NOTARY_KEY"/--keychain-profile legacy/' \
    "$temporary_root/build-package.sh"
expect_failure keychain-profile "$workflow" "$temporary_root/build-package.sh"

cp "$packager" "$temporary_root/build-package.sh"
printf '\nxcrun notarytool store-credentials legacy\n' >> "$temporary_root/build-package.sh"
expect_failure stored-notary-credentials "$workflow" "$temporary_root/build-package.sh"

echo 'restricted release workflow policy tests passed'
