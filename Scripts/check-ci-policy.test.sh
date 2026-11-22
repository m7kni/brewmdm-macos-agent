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
  justfile=${4:-}
  if { cmp -s "$repo_root/.github/workflows/ci.yml" "$workflow" || cmp -s "$repo_root/.github/workflows/pr-metadata.yml" "$workflow"; } && \
      { test -z "$package_skeleton" || cmp -s "$repo_root/Packaging/test-package-skeleton.sh" "$package_skeleton"; } && \
      { test -z "$justfile" || cmp -s "$repo_root/justfile" "$justfile"; }; then
    echo "policy mutation made no change: $name" >&2
    exit 1
  fi
  if test -n "$package_skeleton"; then
    if test -n "$justfile"; then
      if "$checker" "$workflow" "$package_skeleton" "$justfile" >"$temporary_root/$name.stdout" 2>"$temporary_root/$name.stderr"; then
        echo "policy unexpectedly accepted $name" >&2
        exit 1
      fi
    elif "$checker" "$workflow" "$package_skeleton" >"$temporary_root/$name.stdout" 2>"$temporary_root/$name.stderr"; then
      echo "policy unexpectedly accepted $name" >&2
      exit 1
    fi
  elif test -n "$justfile"; then
    if "$checker" "$workflow" "" "$justfile" >"$temporary_root/$name.stdout" 2>"$temporary_root/$name.stderr"; then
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
"$checker" "$repo_root/.github/workflows/pr-metadata.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/27\|28\|29\|\[3-9\]\[0-9\]\|\[1-9\]\[0-9\]\[0-9\]/26|28|29|[3-9][0-9]|[1-9][0-9][0-9]/g' "$temporary_root/ci.yml"
expect_failure macos-26-floor-check "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/macos-pool/macos-26-intel/' "$temporary_root/ci.yml"
expect_failure non-arm64-runner "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/^  linux-neutral:\n.*?(?=^  installer:)//ms' "$temporary_root/ci.yml"
expect_failure missing-linux-neutral-job "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/(library\/swift:6\.4\@sha256:)[0-9a-f]{64}/${1}aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/' "$temporary_root/ci.yml"
expect_failure changed-linux-neutral-swift-image-digest "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/7e3224ba0713e32e55981de3d0d8649557a0efbe/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/' "$temporary_root/ci.yml"
expect_failure changed-protocol-revision "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/441b1aa7af1a2f5bb3c7a65226aa214c523c62d8/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/' "$temporary_root/ci.yml"
expect_failure changed-agent-core-revision "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/          fetch-depth: 0\n//' "$temporary_root/ci.yml"
expect_failure shallow-protocol-checkout "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/variant: \[production, test\]/variant: [production]/' "$temporary_root/ci.yml"
expect_failure dropped-test-build-variant "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/^        run: just reclaim-disk$/        run: true/m' "$temporary_root/ci.yml"
expect_failure missing-disk-reclamation "$temporary_root/ci.yml"

cp "$repo_root/justfile" "$temporary_root/justfile"
perl -0pi -e 's/^    Scripts\/reclaim-ci-disk\.test\.sh\n//m; s/\z/\n# decoy recipe must not satisfy policy\ndecoy-reclaim:\n    Scripts\/reclaim-ci-disk.test.sh\n/' "$temporary_root/justfile"
expect_failure missing-disk-reclamation-test "$repo_root/.github/workflows/ci.yml" "" "$temporary_root/justfile"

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
perl -0pi -e "s#just --version \\| grep -Fx 'just 1\\.58\\.0'#just --version | grep -Fx 'just 0.0.0'#" "$temporary_root/ci.yml"
expect_failure changed-baked-just-version "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/if \[ "\$\{just_have\}" != "just 1\.58\.0" \]; then/if [ "${just_have}" != "just 0.0.0" ]; then/' "$temporary_root/ci.yml"
expect_failure changed-actionlint-baked-just-version "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/if \[ "\$\{actionlint_have\}" != "v1\.7\.12" \]; then/if [ "${actionlint_have}" != "v0.0.0" ]; then/' "$temporary_root/ci.yml"
expect_failure changed-baked-actionlint-version "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's#(  actionlint:\n)#$1      - name: Reinstall task tools\n        run: go install example.invalid/actionlint\n#' "$temporary_root/ci.yml"
expect_failure duplicate-runner-tool-install "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's#^        run: just lint-workflows$#        run: true#m' "$temporary_root/ci.yml"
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
perl -0pi -e 's/--scratch-path "\$SWIFTPM_SCRATCH_PATH" //' "$temporary_root/ci.yml"
expect_failure missing-swiftpm-scratch-path "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/(uses: actions\/checkout@[^\n]+)/$1\n      - uses: actions\/setup-node@main/' "$temporary_root/ci.yml"
expect_failure unpinned-extra-action "$temporary_root/ci.yml"

cp "$repo_root/justfile" "$temporary_root/justfile"
perl -0pi -e 's/^    Scripts\/check-package-policy\.test\.sh\n//m' "$temporary_root/justfile"
expect_failure missing-package-policy-check "$repo_root/.github/workflows/ci.yml" "" "$temporary_root/justfile"

cp "$repo_root/justfile" "$temporary_root/justfile"
perl -0pi -e 's/^    Packaging\/test-package-skeleton\.sh\n//m; s/\z/\n# decoy recipe must not satisfy packaging-check\ndecoy-packaging:\n    Packaging\/test-package-skeleton.sh\n/' "$temporary_root/justfile"
expect_failure misplaced-package-skeleton "$repo_root/.github/workflows/ci.yml" "" "$temporary_root/justfile"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/(  packaging:\n(?:.*\n){0,4}?    timeout-minutes:) 20/$1 5/' "$temporary_root/ci.yml"
expect_failure shortened-packaging-timeout "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/(  swift-test:\n(?:.*\n){0,4}?    timeout-minutes:) 30/$1 20/' "$temporary_root/ci.yml"
expect_failure shortened-swift-test-timeout "$temporary_root/ci.yml"

cp "$repo_root/justfile" "$temporary_root/justfile"
perl -0pi -e 's/^    Packaging\/test-package-skeleton\.sh$/    BREWMDM_AGENT_CORE_ROOT="\/tmp\/agent-core" Packaging\/test-package-skeleton.sh/m' "$temporary_root/justfile"
expect_failure ci-only-agent-core-root "$repo_root/.github/workflows/ci.yml" "" "$temporary_root/justfile"

cp "$repo_root/justfile" "$temporary_root/justfile"
perl -0pi -e 's/^    Packaging\/test-package-skeleton\.sh$/    BREWMDM_PROTOCOL_ROOT="\/tmp\/protocol" Packaging\/test-package-skeleton.sh/m' "$temporary_root/justfile"
expect_failure ci-only-protocol-root "$repo_root/.github/workflows/ci.yml" "" "$temporary_root/justfile"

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

# ci-success covers the heavy jobs only: a dropped need must fail the checker.
cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/, packaging, swift-test\]/, packaging]/' "$temporary_root/ci.yml"
expect_failure dropped-ci-success-need "$temporary_root/ci.yml"

# The metadata jobs run in pr-metadata.yml under pr-metadata-success: each assertion the checker
# makes about them has a mutation against a copy of that file.
cp "$repo_root/.github/workflows/pr-metadata.yml" "$temporary_root/pr-metadata.yml"
perl -0pi -e 's/needs: \[ac-evidence, backlog-freeze, zizmor\]/needs: [ac-evidence, backlog-freeze]/' "$temporary_root/pr-metadata.yml"
expect_failure dropped-zizmor-need "$temporary_root/pr-metadata.yml"

cp "$repo_root/.github/workflows/pr-metadata.yml" "$temporary_root/pr-metadata.yml"
perl -0pi -e 's/needs: \[ac-evidence, backlog-freeze, zizmor\]/needs: [backlog-freeze, zizmor]/' "$temporary_root/pr-metadata.yml"
expect_failure dropped-ac-evidence-need "$temporary_root/pr-metadata.yml"

cp "$repo_root/.github/workflows/pr-metadata.yml" "$temporary_root/pr-metadata.yml"
perl -0pi -e 's/needs: \[ac-evidence, backlog-freeze, zizmor\]/needs: [ac-evidence, zizmor]/' "$temporary_root/pr-metadata.yml"
expect_failure dropped-backlog-freeze-need "$temporary_root/pr-metadata.yml"

cp "$repo_root/.github/workflows/pr-metadata.yml" "$temporary_root/pr-metadata.yml"
perl -0pi -e 's/ac-evidence\.yml\@[0-9a-f]{40} # v[0-9]+\.[0-9]+\.[0-9]+/ac-evidence.yml\@main/' "$temporary_root/pr-metadata.yml"
expect_failure floating-ac-evidence-pin "$temporary_root/pr-metadata.yml"

cp "$repo_root/.github/workflows/pr-metadata.yml" "$temporary_root/pr-metadata.yml"
perl -0pi -e 's/zizmor\.yml\@[0-9a-f]{40} # v[0-9]+\.[0-9]+\.[0-9]+/zizmor.yml\@main/' "$temporary_root/pr-metadata.yml"
expect_failure floating-zizmor-pin "$temporary_root/pr-metadata.yml"

# pr-metadata.yml has no per-job event guard: pull_request is its only trigger and no job is
# conditional. A job gated off, or a second trigger, lets the sentinel pass without the check.
cp "$repo_root/.github/workflows/pr-metadata.yml" "$temporary_root/pr-metadata.yml"
perl -0pi -e 's/^  ac-evidence:\n/  ac-evidence:\n    if: github.event_name == \x27push\x27\n/m' "$temporary_root/pr-metadata.yml"
expect_failure ac-evidence-runs-off-pull-request "$temporary_root/pr-metadata.yml"

cp "$repo_root/.github/workflows/pr-metadata.yml" "$temporary_root/pr-metadata.yml"
perl -0pi -e 's/^  backlog-freeze:\n/  backlog-freeze:\n    if: github.event_name == \x27push\x27\n/m' "$temporary_root/pr-metadata.yml"
expect_failure backlog-freeze-runs-off-pull-request "$temporary_root/pr-metadata.yml"

cp "$repo_root/.github/workflows/pr-metadata.yml" "$temporary_root/pr-metadata.yml"
perl -0pi -e 's/^  zizmor:\n/  zizmor:\n    if: github.event_name == \x27push\x27\n/m' "$temporary_root/pr-metadata.yml"
expect_failure zizmor-runs-off-pull-request "$temporary_root/pr-metadata.yml"

cp "$repo_root/.github/workflows/pr-metadata.yml" "$temporary_root/pr-metadata.yml"
perl -0pi -e 's/^  pull_request:\n/  push:\n    branches: [main]\n  pull_request:\n/m' "$temporary_root/pr-metadata.yml"
expect_failure metadata-extra-trigger "$temporary_root/pr-metadata.yml"

cp "$repo_root/.github/workflows/pr-metadata.yml" "$temporary_root/pr-metadata.yml"
perl -0pi -e 's/      enforce: true/      enforce: false/' "$temporary_root/pr-metadata.yml"
expect_failure advisory-zizmor "$temporary_root/pr-metadata.yml"

cp "$repo_root/.github/workflows/pr-metadata.yml" "$temporary_root/pr-metadata.yml"
perl -0pi -e 's/(      enforce: true\n      runs-on: )ci-fleet-x64-small/$1arc-arm64/' "$temporary_root/pr-metadata.yml"
expect_failure zizmor-off-the-fleet "$temporary_root/pr-metadata.yml"

cp "$repo_root/.github/workflows/pr-metadata.yml" "$temporary_root/pr-metadata.yml"
perl -0pi -e 's/(      enforce: true\n      runs-on: ci-fleet-x64-small\n      harden: )false/$1true/' "$temporary_root/pr-metadata.yml"
expect_failure zizmor-hardened-on-self-hosted "$temporary_root/pr-metadata.yml"

cp "$repo_root/.github/workflows/pr-metadata.yml" "$temporary_root/pr-metadata.yml"
perl -0pi -e 's/(  ac-evidence:\n(?:.*\n)*?      runs-on: )ci-fleet-x64-small/$1arc-arm64/' "$temporary_root/pr-metadata.yml"
expect_failure ac-evidence-off-the-fleet "$temporary_root/pr-metadata.yml"

cp "$repo_root/.github/workflows/pr-metadata.yml" "$temporary_root/pr-metadata.yml"
perl -0pi -e 's/      enforce-all-prs: true\n//' "$temporary_root/pr-metadata.yml"
expect_failure ac-evidence-not-enforced-on-all-prs "$temporary_root/pr-metadata.yml"

cp "$repo_root/.github/workflows/pr-metadata.yml" "$temporary_root/pr-metadata.yml"
perl -0pi -e 's/(      pull-requests: read\n    steps:)/      pull-requests: write\n    steps:/' "$temporary_root/pr-metadata.yml"
expect_failure metadata-extra-write-permission "$temporary_root/pr-metadata.yml"

cp "$repo_root/.github/workflows/pr-metadata.yml" "$temporary_root/pr-metadata.yml"
perl -0pi -e 's/^(  pr-metadata-success:\n(?:.*\n)*?    runs-on: )ci-fleet-x64-small/${1}ubuntu-latest/m' "$temporary_root/pr-metadata.yml"
expect_failure moved-metadata-sentinel-off-ephemeral-runner "$temporary_root/pr-metadata.yml"

cp "$repo_root/.github/workflows/pr-metadata.yml" "$temporary_root/pr-metadata.yml"
perl -0pi -e 's/ \|\| \[ "\$ZIZMOR" != "success" \]//' "$temporary_root/pr-metadata.yml"
expect_failure metadata-sentinel-ignores-zizmor-result "$temporary_root/pr-metadata.yml"

cp "$repo_root/.github/workflows/pr-metadata.yml" "$temporary_root/pr-metadata.yml"
perl -0pi -e 's/^  pull_request:/  pull_request_target:/m' "$temporary_root/pr-metadata.yml"
expect_failure metadata-privileged-pull-request-trigger "$temporary_root/pr-metadata.yml"

# The inverse of the old trigger assertion: ci.yml must not list `edited`, pr-metadata.yml must.
cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/types: \[opened, reopened, synchronize, ready_for_review\]/types: [opened, edited, reopened, synchronize, ready_for_review]/' "$temporary_root/ci.yml"
expect_failure ci-lists-edited-trigger "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/pr-metadata.yml" "$temporary_root/pr-metadata.yml"
perl -0pi -e 's/types: \[opened, edited, reopened, synchronize, ready_for_review\]/types: [opened, reopened, synchronize, ready_for_review]/' "$temporary_root/pr-metadata.yml"
expect_failure metadata-dropped-edited-trigger "$temporary_root/pr-metadata.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/    types: \[opened, reopened, synchronize, ready_for_review\]\n//' "$temporary_root/ci.yml"
expect_failure dropped-ci-types-filter "$temporary_root/ci.yml"

# The metadata jobs must not creep back into the heavy workflow.
cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/^(  ci-success:)/  zizmor:\n    uses: rknightion\/.github\/.github\/workflows\/zizmor.yml\@main\n\n$1/m' "$temporary_root/ci.yml"
expect_failure metadata-job-back-in-ci "$temporary_root/ci.yml"

# A close merge must not cancel the run of the main commit before it.
cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/^  group: .*\n  cancel-in-progress: .*\n/  group: ci-\x24{{ github.ref }}\n  cancel-in-progress: true\n/m' "$temporary_root/ci.yml"
expect_failure main-runs-cancel-each-other "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/^(  actionlint:\n)/$1    permissions:\n      pull-requests: write\n/m' "$temporary_root/ci.yml"
expect_failure extra-write-permission "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/^(  ci-success:\n(?:.*\n)*?    runs-on: )ci-fleet-x64-small/${1}ubuntu-latest/m' "$temporary_root/ci.yml"
expect_failure moved-sentinel-off-ephemeral-runner "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/^(  linux-neutral:\n(?:.*\n)*?    runs-on: )ci-fleet-arm64/${1}arc-arm64/m' "$temporary_root/ci.yml"
expect_failure linux-neutral-back-on-arc "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/^(  linux-neutral:\n(?:.*\n)*?    runs-on: ci-fleet-arm64\n)/${1}    container: public.ecr.aws\/docker\/library\/swift:6.4\n/m' "$temporary_root/ci.yml"
expect_failure linux-neutral-as-container-job "$temporary_root/ci.yml"

cp "$repo_root/.github/workflows/ci.yml" "$temporary_root/ci.yml"
perl -0pi -e 's/^(  installer-uninstall:\n(?:.*\n)*?    runs-on: )ci-fleet-x64/${1}arc-arm64/m' "$temporary_root/ci.yml"
expect_failure installer-uninstall-back-on-arc "$temporary_root/ci.yml"

echo 'private dependency CI policy tests passed'
