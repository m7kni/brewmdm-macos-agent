#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
checker="$repo_root/Scripts/check-ci-policy.sh"
temporary_root=$(mktemp -d "${TMPDIR:-/tmp}/brewmdm-ci-policy.XXXXXX")
case "$temporary_root" in
  "${TMPDIR:-/tmp}"/brewmdm-ci-policy.*) ;;
  *) echo 'unexpected temporary path' >&2; exit 1 ;;
esac
trap 'rm -rf -- "$temporary_root"' EXIT HUP INT TERM

expect_failure() {
  name=$1
  workflow=$2
  package_skeleton=${3:-}
  if cmp -s "$repo_root/.github/workflows/ci.yml" "$workflow" && \
      { test -z "$package_skeleton" || cmp -s "$repo_root/Packaging/test-package-skeleton.sh" "$package_skeleton"; }; then
    echo "policy mutation made no change: $name" >&2
    exit 1
  fi
  if test -n "$package_skeleton"; then
    if "$checker" "$workflow" "$package_skeleton" >"$temporary_root/$name.stdout" 2>"$temporary_root/$name.stderr"; then
      echo "policy unexpectedly accepted $name" >&2
      exit 1
    fi
  else
    if "$checker" "$workflow" >"$temporary_root/$name.stdout" 2>"$temporary_root/$name.stderr"; then
      echo "policy unexpectedly accepted $name" >&2
      exit 1
    fi
  fi
  test ! -s "$temporary_root/$name.stdout"
  test "$(cat "$temporary_root/$name.stderr")" = 'private dependency CI policy failed'
}

"$checker" "$repo_root/.github/workflows/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/macos-pool/macos-26-intel/' "$temporary_root/ci.yml"
expect_failure non-arm64-runner "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/^  linux-neutral:\n.*?(?=^  installer:)//ms' "$temporary_root/ci.yml"
expect_failure missing-linux-neutral-job "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/1b8999df67e7f45f3a2b829b042a6509a9a9949d/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/' "$temporary_root/ci.yml"
expect_failure changed-protocol-revision "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/5918583c2af48faa49faf180d95ed2aca39335af/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/' "$temporary_root/ci.yml"
expect_failure changed-agent-core-revision "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/          fetch-depth: 0\n//' "$temporary_root/ci.yml"
expect_failure shallow-protocol-checkout "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/variant: \[production, test\]/variant: [production]/' "$temporary_root/ci.yml"
expect_failure dropped-test-build-variant "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/^        run: Scripts\/reclaim-ci-disk\.sh$/        run: true/m' "$temporary_root/ci.yml"
expect_failure missing-disk-reclamation "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/^          Scripts\/reclaim-ci-disk\.test\.sh\n//m' "$temporary_root/ci.yml"
expect_failure missing-disk-reclamation-test "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/ --disable-dependency-cache//g' "$temporary_root/ci.yml"
expect_failure shared-swiftpm-dependency-cache "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/BREWMDM_PROTOCOL_DEPLOY_KEY/WRONG_DEPLOY_KEY/' "$temporary_root/ci.yml"
expect_failure changed-secret-authority "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/BREWMDM_AGENT_CORE_DEPLOY_KEY/WRONG_DEPLOY_KEY/' "$temporary_root/ci.yml"
expect_failure changed-agent-core-secret-authority "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's#file://\$GITHUB_WORKSPACE/.private-dependencies/protocol-[0-9a-f]+#file:///tmp/protocol#' "$temporary_root/ci.yml"
expect_failure changed-mirror "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/permissions:\n  contents: read/permissions: write-all/' "$temporary_root/ci.yml"
expect_failure write-all-permissions "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/jobs:\n/jobs:\n  permissions: { contents: write }\n/' "$temporary_root/ci.yml"
expect_failure job-permission-escalation "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/pull_request:/pull_request_target:/' "$temporary_root/ci.yml"
expect_failure privileged-pull-request-trigger "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/workflow_dispatch:/workflow_dispatch:\n  workflow_run:/' "$temporary_root/ci.yml"
expect_failure privileged-workflow-run-trigger "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/ssh-strict: true/ssh-strict: false/' "$temporary_root/ci.yml"
expect_failure disabled-strict-ssh "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/ssh-strict: true/ssh-strict: true\n          token: \x24\x7b\x7b secrets.SECOND_SECRET \x7d\x7d/' "$temporary_root/ci.yml"
expect_failure second-secret "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/persist-credentials: false/persist-credentials: true/' "$temporary_root/ci.yml"
expect_failure persisted-credentials "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/325e971b6ba9bfa504672e29be93c24981eeb1c07576d730e9f7c8805afff0c6/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/' "$temporary_root/ci.yml"
expect_failure changed-actionlint-checksum "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's#\"\$RUNNER_TEMP/actionlint/actionlint\" \.github/workflows/\*\.yml#true#' "$temporary_root/ci.yml"
expect_failure skipped-actionlint "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/cache_slot=\$\{RUNNER_NAME%-\*\}/cache_slot=shared/' "$temporary_root/ci.yml"
expect_failure shared-swiftpm-scratch-slot "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/scratch_path_preexisted=%s/scratch_path_preexisted_wrong=%s/' "$temporary_root/ci.yml"
expect_failure missing-swiftpm-scratch-observability "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's#\$HOME/\.brewmdm-swiftpm#\$RUNNER_TEMP/brewmdm-swiftpm#' "$temporary_root/ci.yml"
expect_failure nonpersistent-swiftpm-scratch-root "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/trust_namespace=trusted-main/trust_namespace=shared/' "$temporary_root/ci.yml"
expect_failure shared-untrusted-swiftpm-scratch "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/--scratch-path "\$\{\{ steps\.swiftpm-scratch\.outputs\.path \}\}" //' "$temporary_root/ci.yml"
expect_failure missing-swiftpm-scratch-path "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/(uses: actions\/checkout@[^\n]+)/$1\n      - uses: actions\/setup-node@main/' "$temporary_root/ci.yml"
expect_failure unpinned-extra-action "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/^          Scripts\/check-package-policy\.test\.sh\n//m' "$temporary_root/ci.yml"
expect_failure missing-package-policy-check "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/(  packaging:\n(?:.*\n){0,4}?    timeout-minutes:) 10/$1 5/' "$temporary_root/ci.yml"
expect_failure shortened-packaging-timeout "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/^          Packaging\/test-package-skeleton\.sh$/          BREWMDM_AGENT_CORE_ROOT="$GITHUB_WORKSPACE\/.private-dependencies\/agent-core-5918583c2af48faa49faf180d95ed2aca39335af" Packaging\/test-package-skeleton.sh/m' "$temporary_root/ci.yml"
expect_failure ci-only-agent-core-root "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/^          Packaging\/test-package-skeleton\.sh$/          BREWMDM_PROTOCOL_ROOT="$GITHUB_WORKSPACE\/.private-dependencies\/protocol-1b8999df67e7f45f3a2b829b042a6509a9a9949d" Packaging\/test-package-skeleton.sh/m' "$temporary_root/ci.yml"
expect_failure ci-only-protocol-root "$temporary_root/ci.yml"

# A release-path regression must fail the policy job before CI allocates the
# signing runner: a plain checkout name cannot resolve a revision-named mirror.
cp "$repo_root/Packaging/test-package-skeleton.sh" "$temporary_root/test-package-skeleton.sh"
perl -0pi -e 's#agent_core_checkout=\$\{BREWMDM_AGENT_CORE_ROOT:-\$\("\$repo_root/Scripts/resolve-agent-core-root\.sh"\)\}#agent_core_checkout=\${BREWMDM_AGENT_CORE_ROOT:-"\$repo_root/.build/checkouts/brewmdm-agent-core"}#' "$temporary_root/test-package-skeleton.sh"
expect_failure plain-checkout-regression "$repo_root/.github/workflows/ci.yml" "$temporary_root/test-package-skeleton.sh"

# Likewise, pin matching must remain delegated to the reader that accepts a
# mirror-rewritten identity, rather than reverting to the canonical spelling.
cp "$repo_root/Packaging/test-package-skeleton.sh" "$temporary_root/test-package-skeleton.sh"
perl -0pi -e 's#agent_core_revision=\$\("\$repo_root/Scripts/protocol-pinned-revision\.sh" "\$test_package_root/Package\.resolved" agent-core\)#agent_core_revision=\$(/usr/bin/grep -F brewmdm-agent-core "\$test_package_root/Package.resolved")#' "$temporary_root/test-package-skeleton.sh"
expect_failure plain-identity-regression "$repo_root/.github/workflows/ci.yml" "$temporary_root/test-package-skeleton.sh"

echo 'private dependency CI policy tests passed'
