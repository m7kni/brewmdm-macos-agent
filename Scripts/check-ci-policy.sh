#!/bin/sh
set -eu

fail() {
  echo 'private dependency CI policy failed' >&2
  exit 1
}

test "$#" -ge 1 && test "$#" -le 3 || fail
workflow=$1
test -f "$workflow" || fail

# Scope the publisher's hosted-runner exception to this checkout's exact
# workflow path, never the display name or basename alone.
if test "${workflow##*/}" = publish-package.yml; then
  repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)
  workflow_dir=$(CDPATH= cd -- "$(dirname -- "$workflow")" && pwd -P)
  if test "$workflow_dir" = "$repo_root/.github/workflows"; then
    test ! -L "$workflow" || fail
    # Pin the whole scheduling and authority envelope, not individual matching lines:
    # there must be no alternate YAML keys, extra jobs, steps, actions or permissions.
    # The only body is reviewed inline shell. Pin its bytes separately: searching for
    # command names cannot prove that arbitrary shell does not fetch code or use the
    # write token differently. Changes to either pin need fresh guarded review.
    python3 -I - "$workflow" <<'PY' || fail
from hashlib import sha256
from pathlib import Path
import sys

expected_header = b"""name: Publish qualified macOS package

on:
  workflow_dispatch:
    inputs:
      version:
        description: Agent version (without the variant suffix). The v-prefixed tag must already point to the build commit.
        type: string
        required: true
      artifact_id:
        description: Actions artifact ID from the successful restricted production package build
        type: string
        required: true
      package_sha256:
        description: Whole-package SHA-256 independently checked at qualification, not the Actions archive digest
        type: string
        required: true
      immutable_releases_confirmed:
        description: I checked in repository settings that release immutability is enforced
        type: boolean
        required: true
        default: false

permissions: {}

concurrency:
  group: publish-macos-package
  cancel-in-progress: false

jobs:
  publish:
    # Only the signing workflow uses the signing runner. Do not allocate a
    # hosted runner before the public cutover or allow re-runs of a dispatch.
    if: >-
      github.repository == 'm7kni/brewmdm-macos-agent' &&
      github.ref == 'refs/heads/main' && toJSON(github.event.repository.private) == 'false' &&
      github.actor == 'rknightion' && github.triggering_actor == 'rknightion' &&
      github.run_attempt == 1 && inputs.immutable_releases_confirmed
    runs-on: ubuntu-26.04
    timeout-minutes: 10
    permissions:
      actions: read
      contents: write
    steps:
      - name: Verify the qualified artifact and publish an immutable release
        shell: bash
        env:
          GH_TOKEN: ${{ github.token }}
          VERSION: ${{ inputs.version }}
          ARTIFACT_ID: ${{ inputs.artifact_id }}
          EXPECTED_SHA256: ${{ inputs.package_sha256 }}"""
header, marker, body = Path(sys.argv[1]).read_bytes().partition(b"\n        run: |\n")
if (header != expected_header or not marker
        or sha256(body).hexdigest() != "e177649c0d4a771c1330f98e55513cbb04d988fdcf8ea684374c851cedc52757"):
    sys.exit(1)
PY
    echo 'publisher workflow policy passed'
    exit 0
  fi
fi

# The disposable account proof earns a separate, exact-path exception. Pin the
# workflow and its trusted harness together: matching individual YAML or shell
# lines would allow a second execution path around the hosted-runner fence.
if test "${workflow##*/}" = service-account-qualification.yml; then
  repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)
  workflow_dir=$(CDPATH= cd -- "$(dirname -- "$workflow")" && pwd -P)
  harness="$repo_root/.github/qualification/ServiceAccountRemoval.swift"
  test "$#" -eq 1 && test "$workflow_dir" = "$repo_root/.github/workflows" || fail
  test ! -L "$workflow" && test -f "$harness" && test ! -L "$harness" || fail
  python3 -I - "$workflow" "$harness" <<'PY' || fail
from hashlib import sha256
from pathlib import Path
import sys

expected = (
    "0ae6ee62f622a6715879d3010f83ab0adfabde6b7355b6bbc6226804bea95b18",
    "10bac80c6b5344ba7d05e1d7afa199a76f6580438b73f5b9ffa0a5aeb25f02d2",
)
if tuple(sha256(Path(path).read_bytes()).hexdigest() for path in sys.argv[1:]) != expected:
    sys.exit(1)
PY
  echo 'disposable service-account qualification policy passed'
  exit 0
fi

# All other workflows pick their existing assertions by the file's first line.
# ci.yml is the heavy workflow; pr-metadata.yml holds the three pull request metadata checks under
# their own required sentinel, pr-metadata-success, so that a title or body edit reruns only it.
forbidden_pattern='brewmdm-signing|macos-26-(arm64|intel)|runs-on:[[:space:]]*(ubuntu-|windows-|macos-([0-9]|latest))|pull_request_target:|workflow_run:|[[:space:]]token:|ssh-strict:[[:space:]]*false|persist-credentials:[[:space:]]*true|^[[:space:]]*permissions:[[:space:]]*(write-all|read-all)'
revision='7f0642708a1e306bb7ff789448a36340e0367fc6'
core_revision='6fd1ae98332a774abe0b370898ee1ea82a3f1d1c'

case "$(sed -n 1p "$workflow")" in
  'name: Focused Swift red-proof')
    test "$(grep -Ec '^[[:space:]]*permissions:' "$workflow")" -eq 2 || fail
    test "$(grep -Fxc 'permissions: {}' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '      contents: read' "$workflow")" -eq 1 || fail
    test "$(grep -Ec '^[[:space:]]+[A-Za-z0-9_-]+:[[:space:]]+write$' "$workflow")" -eq 0 || fail
    test "$(sed -n '/^on:/,/^permissions:/p' "$workflow" | grep -Ec '^  [A-Za-z_]+:')" -eq 1 || fail
    test "$(grep -Fxc '  workflow_dispatch:' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '  group: red-proof-${{ github.run_id }}' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '  cancel-in-progress: false' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '    runs-on: macos-pool' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '      - name: Assert macOS 27 floor' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '          macos_version=$(/usr/bin/sw_vers -productVersion)' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '          macos_major=${macos_version%%.*}' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '          case "$macos_major" in' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '            27|28|29|[3-9][0-9]|[1-9][0-9][0-9]) ;;' "$workflow")" -eq 1 || fail
    test "$(grep -Fc 'uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1' "$workflow")" -eq 3 || fail
    test "$(grep -Fc 'uses: extractions/setup-just@53165ef7e734c5c07cb06b3c8e7b647c5aa16db3' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc "          just-version: '1.60.0'" "$workflow")" -eq 1 || fail
    test "$(grep -Fc 'uses:' "$workflow")" -eq 4 || fail
    test "$(grep -Fxc '        run: just reclaim-disk' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '          repository: m7kni/brewmdm-protocol' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '          repository: m7kni/brewmdm-agent-core' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc "          ref: $revision" "$workflow")" -eq 1 || fail
    test "$(grep -Fxc "          ref: $core_revision" "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '          fetch-depth: 0' "$workflow")" -eq 2 || fail
    test "$(grep -Fxc "          path: .private-dependencies/protocol-$revision" "$workflow")" -eq 1 || fail
    test "$(grep -Fxc "          path: .private-dependencies/agent-core-$core_revision" "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '          ssh-key: ${{ secrets.BREWMDM_PROTOCOL_DEPLOY_KEY }}' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '          ssh-key: ${{ secrets.BREWMDM_AGENT_CORE_DEPLOY_KEY }}' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '          ssh-strict: true' "$workflow")" -eq 2 || fail
    test "$(grep -Fo '${{ secrets.' "$workflow" | wc -l | tr -d ' ')" -eq 2 || fail
    test "$(grep -Fxc '          persist-credentials: false' "$workflow")" -eq 3 || fail
    test "$(grep -Fxc "            '$revision'" "$workflow")" -eq 1 || fail
    test "$(grep -Fxc "            '$core_revision'" "$workflow")" -eq 1 || fail
    test "$(grep -Fxc "          for origin in 'https://github.com/m7kni/brewmdm-protocol.git' 'https://github.com/brewmdm/protocol.git'; do" "$workflow")" -eq 1 || fail
    test "$(grep -Fxc "              --mirror \"file://\$GITHUB_WORKSPACE/.private-dependencies/protocol-$revision\"" "$workflow")" -eq 1 || fail
    test "$(grep -Fxc "            --mirror \"file://\$GITHUB_WORKSPACE/.private-dependencies/agent-core-$core_revision\"" "$workflow")" -eq 1 || fail
    test "$(grep -Fc 'trusted-main' "$workflow")" -eq 0 || fail
    test "$(grep -Fxc '          trust_namespace="isolated-$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT"' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '          if test -n "${ZOOMIES_CACHE_DIR:-}"; then' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '            cache_root=$ZOOMIES_CACHE_DIR' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '            cache_root=$HOME' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '          scratch_path="$cache_root/.brewmdm-swiftpm/$trust_namespace/$cache_slot/$BREWMDM_BUILD_VARIANT/$manifest_hash"' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '              --scratch-path "$SWIFTPM_SCRATCH_PATH" \' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '              --disable-dependency-cache \' "$workflow")" -eq 1 || fail
    # A repeated proof is bounded, and one failed run fails the job.
    test "$(grep -Fxc '          if [[ ! "$INPUT_REPEAT" =~ ^([1-9]|[1-4][0-9]|50)$ ]]; then' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '          for ((run = 1; run <= RUN_REPEAT; run++)); do' "$workflow")" -eq 1 || fail
    test "$(grep -Fc '|| { echo "::error::Run $run of $RUN_REPEAT failed"; exit 1; }' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc "    timeout-minutes: \${{ inputs.repeat == '1' && 25 || 90 }}" "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '          export BREWMDM_PROTOCOL_ROOT="$protocol_root"' "$workflow")" -eq 1 || fail
    test "$(grep -Fc 'git -C "$PROTOCOL_CLONE" cat-file -e "${target_protocol_rev}^{commit}"' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '            vectors_dir="$RUNNER_TEMP/protocol-vectors"' "$workflow")" -eq 1 || fail
    test "$(grep -Fc 'swift test executed 0 tests' "$workflow")" -eq 1 || fail
    test "$(grep -Ec '^[[:space:]]*(BREWMDM_BUILD_VARIANT|INPUT_REF|INPUT_REPEAT|INPUT_RUN_PATTERN|INPUT_VARIANT|ref|RUN_PATTERN|RUN_REPEAT|timeout-minutes): \$\{\{ inputs\.' "$workflow")" -eq "$(grep -Fc '${{ inputs.' "$workflow")" || fail
    reclaim_line=$(grep -nF '        run: just reclaim-disk' "$workflow" | head -n 1 | cut -d: -f1)
    protocol_line=$(grep -nF '      - name: Check out private protocol dependency' "$workflow" | head -n 1 | cut -d: -f1)
    test -n "$reclaim_line" && test -n "$protocol_line" && test "$reclaim_line" -lt "$protocol_line" || fail
    if grep -Eq "$forbidden_pattern" "$workflow"; then fail; fi
    echo 'private dependency CI policy passed'
    exit 0
    ;;
  'name: PR metadata')
    test "$(grep -Ec '^[[:space:]]*permissions:' "$workflow")" -eq 5 || fail
    test "$(grep -Fxc '  contents: read' "$workflow")" -eq 1 || fail
    # Pull request is the only trigger, and it does not list `edited`: a changed body is checked on
    # the next push or a manual re-run. The jobs below carry no event guard, so a second trigger
    # would run them on events the acceptance-evidence reusable refuses.
    test "$(grep -Fxc '  pull_request:' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '    types: [opened, reopened, synchronize]' "$workflow")" -eq 1 || fail
    test "$(sed -n '/^on:/,/^permissions:/p' "$workflow" | grep -Ec '^  [A-Za-z_]+:')" -eq 1 || fail
    test "$(grep -Ec '^[[:space:]]+(if|branches|paths|paths-ignore):' "$workflow")" -eq 1 || fail
    # The acceptance-evidence and pr-metadata reusables are pinned by release SHA. Renovate bumps both
    # pins, so only the hash-pin form is asserted, never a revision.
    test "$(grep -Ecx '    uses: rknightion/\.github/\.github/workflows/ac-evidence\.yml@[0-9a-f]{40} # v[0-9]+\.[0-9]+\.[0-9]+' "$workflow")" -eq 1 || fail
    test "$(grep -Ecx '    uses: rknightion/\.github/\.github/workflows/pr-metadata\.yml@[0-9a-f]{40} # v[0-9]+\.[0-9]+\.[0-9]+' "$workflow")" -eq 1 || fail
    test "$(grep -Fc 'uses:' "$workflow")" -eq 2 || fail
    # No job runs conditionally: the only job-level `if:` is the sentinel's `if: always()`.
    test "$(grep -Ec '^    if:' "$workflow")" -eq 1 || fail
    test "$(sed -n '/^  ac-evidence:/,/^  backlog-freeze:/p' "$workflow" | grep -Ec '^    if:')" -eq 0 || fail
    test "$(sed -n '/^  backlog-freeze:/,/^  pr-metadata:/p' "$workflow" | grep -Ec '^    if:')" -eq 0 || fail
    test "$(sed -n '/^  pr-metadata:/,/^  pr-metadata-success:/p' "$workflow" | grep -Ec '^    if:')" -eq 0 || fail
    test "$(grep -Fxc '      enforce-all-prs: true' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '      check-privacy: true' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '      check-zizmor: true' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '      check-actionlint: false' "$workflow")" -eq 1 || fail
    test "$(grep -Ec '^[[:space:]]+[A-Za-z0-9_-]+:[[:space:]]+write$' "$workflow")" -eq 0 || fail
    test "$(grep -Fxc '    needs: [ac-evidence, backlog-freeze, pr-metadata]' "$workflow")" -eq 1 || fail
    test "$(sed -n '/^  pr-metadata-success:/,$p' "$workflow" | grep -Fxc '    if: always()')" -eq 1 || fail
    test "$(sed -n '/^  pr-metadata-success:/,$p' "$workflow" | grep -Fxc '    runs-on: ci-fleet-x64-small')" -eq 1 || fail
    test "$(sed -n '/^  pr-metadata-success:/,$p' "$workflow" | grep -Fxc '    permissions: {}')" -eq 1 || fail
    test "$(sed -n '/^  backlog-freeze:/,/^  pr-metadata:/p' "$workflow" | grep -Fxc '    runs-on: ci-fleet-x64-small')" -eq 1 || fail
    test "$(grep -Fxc '    runs-on: ci-fleet-x64-small' "$workflow")" -eq 2 || fail
    # Every metadata job runs on the runner fleet's small pool (m7kni/ci-fleet), the two reusables through their
    # runs-on input. A self-hosted runner has no Harden Runner agent, so both set harden to false.
    test "$(sed -n '/^  ac-evidence:/,/^  backlog-freeze:/p' "$workflow" | grep -Fxc '      runs-on: ci-fleet-x64-small')" -eq 1 || fail
    test "$(sed -n '/^  pr-metadata:/,/^  pr-metadata-success:/p' "$workflow" | grep -Fxc '      runs-on: ci-fleet-x64-small')" -eq 1 || fail
    test "$(grep -Ec '^[[:space:]]*runs-on:' "$workflow")" -eq 4 || fail
    test "$(sed -n '/^  ac-evidence:/,/^  backlog-freeze:/p' "$workflow" | grep -Fxc '      harden: false')" -eq 1 || fail
    test "$(sed -n '/^  pr-metadata:/,/^  pr-metadata-success:/p' "$workflow" | grep -Fxc '      harden: false')" -eq 1 || fail
    test "$(grep -Fxc '          EVIDENCE: ${{ needs.ac-evidence.result }}' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '          FREEZE: ${{ needs.backlog-freeze.result }}' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '          METADATA: ${{ needs.pr-metadata.result }}' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '          if [ "$EVIDENCE" != "success" ] || [ "$FREEZE" != "success" ] || [ "$METADATA" != "success" ]; then' "$workflow")" -eq 1 || fail
    if grep -Eq "$forbidden_pattern" "$workflow"; then fail; fi
    echo 'private dependency CI policy passed'
    exit 0
    ;;
  'name: Trigger documentation sync')
    # This job mints an OIDC token, so it runs only for this repository, on main or by hand, and
    # never runs a script or checks the repository out.
    test "$(sed -n '/^on:/,/^concurrency:/p' "$workflow" | grep -Ec '^  [A-Za-z_]+:')" -eq 2 || fail
    test "$(grep -Fxc '  push:' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '    branches: [main]' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '  workflow_dispatch:' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc "    if: github.repository == 'm7kni/brewmdm-macos-agent'" "$workflow")" -eq 1 || fail
    test "$(grep -Ec '^[[:space:]]*permissions:' "$workflow")" -eq 2 || fail
    test "$(grep -Fxc 'permissions: {}' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '      contents: read' "$workflow")" -eq 1 || fail
    test "$(grep -Ec '^[[:space:]]+[A-Za-z0-9_-]+:[[:space:]]+write$' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '      id-token: write' "$workflow")" -eq 1 || fail
    test "$(grep -Ec '^[[:space:]]*runs-on:' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '    runs-on: ci-fleet-x64-small' "$workflow")" -eq 1 || fail
    test "$(grep -Ec '(^|[[:space:]])run:|actions/checkout' "$workflow")" -eq 0 || fail
    test "$(grep -Fc 'uses:' "$workflow")" -eq 2 || fail
    test "$(grep -Ec '^[[:space:]]+uses: [^@[:space:]]+@[0-9a-f]{40} # v[0-9.]+$' "$workflow")" -eq 2 || fail
    if grep -Eq 'brewmdm-signing|pull_request|workflow_run' "$workflow"; then fail; fi
    echo 'private dependency CI policy passed'
    exit 0
    ;;
  'name: CI') ;;
  *) fail ;;
esac

swiftpm_scratch_path='          scratch_path="$cache_root/.brewmdm-swiftpm/$trust_namespace/$cache_slot/${{ matrix.variant }}/$manifest_hash"'
swiftpm_scratch_log='          printf '\''swiftpm_scratch cache_slot=%s scratch_path_preexisted=%s scratch_path_entry_count=%s scratch_path_disk_size_kib=%s zoomies_cache_dir_used=%s\n'\'' "$cache_slot" "$scratch_path_preexisted" "$scratch_path_entry_count" "$scratch_path_disk_size_kib" "$zoomies_cache_dir_used"'
reclaim_disk_step='        run: just reclaim-disk'
package_skeleton=${2:-$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)/Packaging/test-package-skeleton.sh}
justfile=${3:-$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)/justfile}
test -f "$package_skeleton" || fail
test -f "$justfile" || fail

just_recipe_section() {
  awk -v recipe="$1" '
    $0 == recipe ":" { capture = 1; print; next }
    capture && /^[a-z][a-z0-9_-]*([^:]*)?:/ { exit }
    capture { print }
  ' "$justfile"
}

policy_recipe=$(just_recipe_section policy)
policy_macos_recipe=$(just_recipe_section policy-macos)
installer_recipe=$(just_recipe_section installer-check)
uninstall_recipe=$(just_recipe_section uninstall-check)
packaging_recipe=$(just_recipe_section packaging-check)
fmt_check_recipe=$(just_recipe_section fmt-check)

# Every script line of a recipe the gate relies on is pinned, so a line dropped from a recipe fails
# here. A line elsewhere in the justfile (a decoy recipe) does not count: the recipe's own section
# is searched.
recipe_has() {
  test "$(printf '%s\n' "$1" | grep -Fxc -- "$2")" -eq 1 || fail
}

test "$(grep -Ec '^[[:space:]]*permissions:' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '  contents: read' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '  pull_request:' "$workflow")" -eq 1 || fail
# No `edited`: the checks that read the live pull request run in pr-metadata.yml under their own
# required sentinel, so a title or body edit must not restart this workflow.
test "$(grep -Fxc '    types: [opened, reopened, synchronize]' "$workflow")" -eq 1 || fail
test "$(grep -Ec '^[[:space:]]+types:' "$workflow")" -eq 1 || fail
# A close merge to main must not cancel the run of the commit before it; a pull request's older
# run is superseded by its newer one.
test "$(grep -Fxc '  group: ci-${{ github.event_name }}-${{ github.event_name == '\''pull_request'\'' && github.event.pull_request.number || github.run_id }}' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '  cancel-in-progress: ${{ github.event_name == '\''pull_request'\'' }}' "$workflow")" -eq 1 || fail
# The metadata jobs live in pr-metadata.yml now (asserted when the checker runs on that file). Their
# reusables, their job ids and their results must not reappear here.
test "$(grep -Ec '^  (ac-evidence|backlog-freeze|zizmor|pr-metadata|pr-metadata-success):' "$workflow")" -eq 0 || fail
test "$(grep -Fc 'rknightion/.github' "$workflow")" -eq 0 || fail
test "$(grep -Ec 'needs\.(ac-evidence|backlog-freeze|zizmor|pr-metadata)' "$workflow")" -eq 0 || fail
test "$(grep -Fc 'enforce' "$workflow")" -eq 0 || fail
test "$(grep -Ec '^[[:space:]]+[A-Za-z0-9_-]+:[[:space:]]+write$' "$workflow")" -eq 0 || fail
test "$(grep -Fxc '    needs: [actionlint, policy, linux-neutral, installer, installer-uninstall, packaging, swift-test]' "$workflow")" -eq 1 || fail
test "$(sed -n '/^  ci-success:/,/^  actionlint:/p' "$workflow" | grep -Fxc '    if: always()')" -eq 1 || fail
# ci-success: the failed-or-cancelled step and the core-job step, with fail-closed docs-only gating.
ci_success_section=$(sed -n '/^  ci-success:/,/^  actionlint:/p' "$workflow")
recipe_has "$ci_success_section" '      - name: Fail if any required job did not pass'
recipe_has "$ci_success_section" "        if: \${{ contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled') }}"
recipe_has "$ci_success_section" '      - name: Fail if a core job did not succeed'
recipe_has "$ci_success_section" '          ACTIONLINT: ${{ needs.actionlint.result }}'
recipe_has "$ci_success_section" '          POLICY: ${{ needs.policy.result }}'
recipe_has "$ci_success_section" '          INSTALLER_UNINSTALL: ${{ needs.installer-uninstall.result }}'
recipe_has "$ci_success_section" "          DOCS_ONLY_SKIP: \${{ github.event_name == 'pull_request' && needs.policy.result == 'success' && needs.policy.outputs.docs-only == 'true' }}"
recipe_has "$ci_success_section" '          LINUX_NEUTRAL: ${{ needs.linux-neutral.result }}'
recipe_has "$ci_success_section" '          INSTALLER: ${{ needs.installer.result }}'
recipe_has "$ci_success_section" '          PACKAGING: ${{ needs.packaging.result }}'
recipe_has "$ci_success_section" '          SWIFT_TEST: ${{ needs.swift-test.result }}'
recipe_has "$ci_success_section" '          for result in "$ACTIONLINT" "$POLICY" "$INSTALLER_UNINSTALL"; do'
recipe_has "$ci_success_section" '          for result in "$LINUX_NEUTRAL" "$INSTALLER" "$PACKAGING" "$SWIFT_TEST"; do'
recipe_has "$ci_success_section" '            case "${result}:${DOCS_ONLY_SKIP}" in'
recipe_has "$ci_success_section" '              success:*|skipped:true) ;;'
test "$(printf '%s\n' "$ci_success_section" | grep -Fxc '            if [ "$result" != "success" ]; then')" -eq 1 || fail
test "$(printf '%s\n' "$ci_success_section" | grep -Fxc '              exit 1')" -eq 1 || fail
test "$(printf '%s\n' "$ci_success_section" | grep -Fxc '                exit 1')" -eq 1 || fail
recipe_has "$ci_success_section" '      - name: All required jobs passed'
policy_section=$(sed -n '/^  policy:/,/^  linux-neutral:/p' "$workflow")
recipe_has "$policy_section" '      docs-only: ${{ steps.paths.outputs.docs-only }}'
recipe_has "$policy_section" '      - name: Classify pull request paths for docs-only skipping'
test "$(grep -Fxc "    if: \${{ !cancelled() && needs.policy.result == 'success' && (github.event_name != 'pull_request' || needs.policy.outputs.docs-only != 'true') }}" "$workflow")" -eq 4 || fail
test "$(sed -n '/^  ci-success:/,/^  actionlint:/p' "$workflow" | grep -Fxc '    runs-on: ci-fleet-x64-small')" -eq 1 || fail
test "$(grep -Fxc '    name: Swift tests (${{ matrix.variant }})' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '      fail-fast: false' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '        variant: [production, test]' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '      BREWMDM_BUILD_VARIANT: ${{ matrix.variant }}' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '    runs-on: macos-pool' "$workflow")" -eq 3 || fail
test "$(grep -Fxc '      - name: Assert macOS 27 floor' "$workflow")" -eq 3 || fail
test "$(grep -Fxc '          macos_version=$(/usr/bin/sw_vers -productVersion)' "$workflow")" -eq 3 || fail
test "$(grep -Fxc '          macos_major=${macos_version%%.*}' "$workflow")" -eq 3 || fail
test "$(grep -Fxc '          case "$macos_major" in' "$workflow")" -eq 3 || fail
test "$(grep -Fxc '            27|28|29|[3-9][0-9]|[1-9][0-9][0-9]) ;;' "$workflow")" -eq 3 || fail
test "$(grep -Fc 'arc-arm64' "$workflow")" -eq 0 || fail
test "$(grep -Fxc '    runs-on: ci-fleet-x64-small' "$workflow")" -eq 2 || fail
test "$(grep -Fxc '    runs-on: ci-fleet-x64-medium' "$workflow")" -eq 3 || fail
test "$(grep -Fxc '    runs-on: ci-fleet-arm64' "$workflow")" -eq 0 || fail
test "$(sed -n '/^  actionlint:/,/^  policy:/p' "$workflow" | grep -Fxc '    runs-on: ci-fleet-x64-small')" -eq 1 || fail
test "$(sed -n '/^  policy:/,/^  linux-neutral:/p' "$workflow" | grep -Fxc '    runs-on: ci-fleet-x64-medium')" -eq 1 || fail
test "$(sed -n '/^  policy:/,/^  linux-neutral:/p' "$workflow" | grep -Fxc '        run: just policy')" -eq 1 || fail
recipe_has "$policy_recipe" '    Scripts/check-ci-policy.test.sh'
recipe_has "$policy_recipe" '    Scripts/reclaim-ci-disk.test.sh'
recipe_has "$policy_recipe" '    Scripts/check-release-workflow-policy.test.sh'
recipe_has "$policy_recipe" '    Scripts/signing-trust.test.sh'
recipe_has "$policy_recipe" '    Scripts/check-containment-composition.test.sh'
recipe_has "$policy_recipe" '    Scripts/check-preauthorisation-composition.test.sh'
recipe_has "$policy_recipe" '    Scripts/check-unchecked-sendable.test.sh'
recipe_has "$policy_recipe" '    Scripts/check-swiftlint-report.test.sh'
recipe_has "$policy_recipe" '    Scripts/check-license.sh'
recipe_has "$policy_macos_recipe" '    Scripts/check-package-policy.test.sh'
recipe_has "$policy_macos_recipe" '    Scripts/check-release-workflow-policy.test.sh'
recipe_has "$policy_macos_recipe" '    Scripts/check-build-variant-consistency.test.sh'
recipe_has "$policy_macos_recipe" '    Scripts/check-endpoint-update-authority-policy.test.sh'
recipe_has "$policy_macos_recipe" '    Scripts/resolve-protocol-root.test.sh'
recipe_has "$policy_macos_recipe" '    Scripts/resolve-agent-core-root.test.sh'
recipe_has "$policy_macos_recipe" '    Scripts/normalize-endpoint-update-window.test.sh'
recipe_has "$policy_macos_recipe" '    Packaging/test-timestamped-signing.sh'
recipe_has "$installer_recipe" '    Scripts/test-brew-command-path-shim.sh'
recipe_has "$installer_recipe" '    Installer/test-preinstall.sh'
recipe_has "$installer_recipe" '    Installer/test-service-bootstrap.sh'
recipe_has "$uninstall_recipe" '    test -x /bin/mkdir'
recipe_has "$uninstall_recipe" '    test -x /usr/bin/touch'
recipe_has "$uninstall_recipe" '    test -x /usr/bin/sed'
recipe_has "$uninstall_recipe" '    test -x /bin/chmod'
recipe_has "$uninstall_recipe" '    test -x /bin/sh'
recipe_has "$uninstall_recipe" '    Installer/test-brewmdm-uninstall.sh'
recipe_has "$packaging_recipe" '    set -euo pipefail'
recipe_has "$packaging_recipe" '    export BREWMDM_PROTOCOL_ROOT="${BREWMDM_PROTOCOL_ROOT:-$(Scripts/resolve-protocol-root.sh)}"'
recipe_has "$packaging_recipe" '    Packaging/test-package-skeleton-protocol-root.test.sh'
recipe_has "$packaging_recipe" '    Packaging/test-package-skeleton-agent-core-root.test.sh'
recipe_has "$packaging_recipe" '    Packaging/test-release-metadata.sh'
recipe_has "$packaging_recipe" '    Packaging/test-endpoint-update-manifest.sh'
recipe_has "$fmt_check_recipe" '    just --fmt --check'
recipe_has "$fmt_check_recipe" '        git diff --check "origin/$GITHUB_BASE_REF...HEAD"'
recipe_has "$fmt_check_recipe" '        git diff --check'
# The gate is the same list CI covers: a leg dropped from it, or from a job below, is a gap.
test "$(grep -Fxc 'check: fmt-check lint lint-workflows policy policy-macos installer-check uninstall-check test build variant-check packaging-check' "$justfile")" -eq 1 || fail
test "$(grep -Fxc "variant-check variant=env('BREWMDM_BUILD_VARIANT', 'production'): build" "$justfile")" -eq 1 || fail
test "$(grep -Fxc "    Scripts/check-build-variant-consistency.sh Package.swift .build/release/brewmdmd '{{ variant }}'" "$justfile")" -eq 1 || fail
test "$(sed -n '/^  linux-neutral:/,/^  installer:/p' "$workflow" | grep -Fxc '    name: Linux-neutral Swift build')" -eq 1 || fail
# The fleet shares the host's Docker daemon, so linux-neutral streams the workspace into the
# pinned Swift image instead of running as a container: job. It runs on the x64 pool, so the image
# is pinned to its linux/amd64 manifest; no job here needs the arm64 pool.
test "$(sed -n '/^  linux-neutral:/,/^  installer:/p' "$workflow" | grep -Fxc '    runs-on: ci-fleet-x64-medium')" -eq 1 || fail
test "$(sed -n '/^  linux-neutral:/,/^  installer:/p' "$workflow" | grep -Ec '^    container:')" -eq 0 || fail
test "$(sed -n '/^  linux-neutral:/,/^  installer:/p' "$workflow" | grep -Fxc '      SWIFT_IMAGE: docker.io/library/swift:6.4@sha256:29ed9e2100ca06a89a243c8e3ba4631e87f2f52eca9f597bc3e292e107500d74')" -eq 1 || fail
# Pulls stay on the pinned official Swift image digest from Docker Hub.
linux_neutral_section=$(sed -n '/^  linux-neutral:/,/^  installer:/p' "$workflow")
recipe_has "$linux_neutral_section" '          swift_image="$SWIFT_IMAGE"'
recipe_has "$linux_neutral_section" '            docker pull "$swift_image"'
recipe_has "$linux_neutral_section" '          tar -cf - . | docker run --pull=never --rm -i "$swift_image" bash -c '\'''
test "$(sed -n '/^  linux-neutral:/,/^  installer:/p' "$workflow" | grep -Fxc '            export LINUX_NEUTRAL_SWIFTPM_SCRATCH=/tmp/linux-neutral-swiftpm')" -eq 1 || fail
test "$(sed -n '/^  linux-neutral:/,/^  installer:/p' "$workflow" | grep -Ec '^            (if )?Scripts/build-linux-neutral\.sh')" -eq 3 || fail
test "$(sed -n '/^  linux-neutral:/,/^  installer:/p' "$workflow" | grep -Fxc '            printf '\''"'\''"'\''\nimport Darwin\n'\''"'\''"'\'' >> "$source_path"')" -eq 1 || fail
test "$(sed -n '/^  linux-neutral:/,/^  installer:/p' "$workflow" | grep -Fxc '            restore_source')" -eq 1 || fail
test "$(sed -n '/^  installer:/,/^  installer-uninstall:/p' "$workflow" | grep -Fxc '    runs-on: macos-pool')" -eq 1 || fail
test "$(sed -n '/^  installer-uninstall:/,/^  packaging:/p' "$workflow" | grep -Fxc '    runs-on: ci-fleet-x64-medium')" -eq 1 || fail
test "$(sed -n '/^  packaging:/,/^  swift-test:/p' "$workflow" | grep -Fxc '    timeout-minutes: 30')" -eq 1 || fail
test "$(sed -n '/^  swift-test:/,$p' "$workflow" | grep -Fxc '    timeout-minutes: 30')" -eq 1 || fail
test "$(grep -Fc 'uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1' "$workflow")" -eq 13 || fail
test "$(grep -Fc 'uses: actions/cache@' "$workflow")" -eq 0 || fail
test "$(grep -Fc 'uses:' "$workflow")" -eq 16 || fail
test "$(grep -Fc 'uses: extractions/setup-just@53165ef7e734c5c07cb06b3c8e7b647c5aa16db3' "$workflow")" -eq 3 || fail
test "$(grep -Fxc "          just-version: '1.60.0'" "$workflow")" -eq 3 || fail
test "$(sed -n '/^  actionlint:/,/^  policy:/p' "$workflow" | grep -Fc 'uses: extractions/setup-just@53165ef7e734c5c07cb06b3c8e7b647c5aa16db3')" -eq 0 || fail
test "$(sed -n '/^  policy:/,/^  linux-neutral:/p' "$workflow" | grep -Fc 'uses: extractions/setup-just@53165ef7e734c5c07cb06b3c8e7b647c5aa16db3')" -eq 0 || fail
test "$(sed -n '/^  installer-uninstall:/,/^  packaging:/p' "$workflow" | grep -Fc 'uses: extractions/setup-just@53165ef7e734c5c07cb06b3c8e7b647c5aa16db3')" -eq 0 || fail
test "$(sed -n '/^  installer:/,/^  installer-uninstall:/p' "$workflow" | grep -Fc 'uses: extractions/setup-just@53165ef7e734c5c07cb06b3c8e7b647c5aa16db3')" -eq 1 || fail
test "$(sed -n '/^  packaging:/,/^  swift-test:/p' "$workflow" | grep -Fc 'uses: extractions/setup-just@53165ef7e734c5c07cb06b3c8e7b647c5aa16db3')" -eq 1 || fail
test "$(sed -n '/^  swift-test:/,$p' "$workflow" | grep -Fc 'uses: extractions/setup-just@53165ef7e734c5c07cb06b3c8e7b647c5aa16db3')" -eq 1 || fail
test "$(grep -Fxc '          test "$(command -v just)" = /usr/local/bin/just' "$workflow")" -eq 2 || fail
test "$(sed -n '/^  actionlint:/,/^  policy:/p' "$workflow" | grep -Fxc '          just_path="$(command -v just)"')" -eq 1 || fail
test "$(sed -n '/^  actionlint:/,/^  policy:/p' "$workflow" | grep -Fxc '          if [ "${just_path}" != /usr/local/bin/just ]; then')" -eq 1 || fail
test "$(sed -n '/^  actionlint:/,/^  policy:/p' "$workflow" | grep -Fxc '          just_have="$(just --version)"')" -eq 1 || fail
test "$(sed -n '/^  actionlint:/,/^  policy:/p' "$workflow" | grep -Fxc '          actionlint_have="$(actionlint -version | head -1)"')" -eq 1 || fail
test "$(sed -n '/^  actionlint:/,/^  policy:/p' "$workflow" | grep -Fxc '          if [ "${actionlint_have}" != "v1.7.12" ]; then')" -eq 1 || fail
test "$(grep -Fxc '          repository: m7kni/brewmdm-protocol' "$workflow")" -eq 3 || fail
test "$(grep -Fxc '          repository: m7kni/brewmdm-agent-core' "$workflow")" -eq 3 || fail
test "$(grep -Fxc "          ref: $revision" "$workflow")" -eq 3 || fail
test "$(grep -Fxc "          ref: $core_revision" "$workflow")" -eq 3 || fail
test "$(grep -Fxc '          fetch-depth: 0' "$workflow")" -eq 8 || fail
# The policy job's formatting step compares against the base branch, so its clone carries history.
test "$(sed -n '/^  policy:/,/^  linux-neutral:/p' "$workflow" | grep -Fxc '          fetch-depth: 0')" -eq 1 || fail
# The installer job's SwiftLint step compares against the base branch, so its clone carries history.
test "$(sed -n '/^  installer:/,/^  installer-uninstall:/p' "$workflow" | grep -Fxc '          fetch-depth: 0')" -eq 1 || fail
test "$(grep -Fxc "          path: .private-dependencies/protocol-$revision" "$workflow")" -eq 3 || fail
test "$(grep -Fxc "          path: .private-dependencies/agent-core-$core_revision" "$workflow")" -eq 3 || fail
test "$(grep -Fxc '          ssh-key: ${{ secrets.BREWMDM_PROTOCOL_DEPLOY_KEY }}' "$workflow")" -eq 3 || fail
test "$(grep -Fxc '          ssh-key: ${{ secrets.BREWMDM_AGENT_CORE_DEPLOY_KEY }}' "$workflow")" -eq 3 || fail
test "$(grep -Fxc '          ssh-strict: true' "$workflow")" -eq 6 || fail
test "$(grep -Fo '${{ secrets.' "$workflow" | wc -l | tr -d ' ')" -eq 6 || fail
test "$(grep -Fxc '          persist-credentials: false' "$workflow")" -eq 13 || fail
test "$(grep -Fxc "            '$revision'" "$workflow")" -eq 3 || fail
test "$(grep -Fxc "            '$core_revision'" "$workflow")" -eq 3 || fail
test "$(grep -Fxc "          for origin in 'https://github.com/m7kni/brewmdm-protocol.git' 'https://github.com/brewmdm/protocol.git'; do" "$workflow")" -eq 2 || fail
test "$(grep -Fxc '              --original "$origin" \' "$workflow")" -eq 2 || fail
test "$(grep -Fxc "              --mirror \"file://\$GITHUB_WORKSPACE/.private-dependencies/protocol-$revision\"" "$workflow")" -eq 2 || fail
test "$(grep -Fxc "            --original 'https://github.com/m7kni/brewmdm-agent-core.git' \\" "$workflow")" -eq 2 || fail
test "$(grep -Fxc "            --mirror \"file://\$GITHUB_WORKSPACE/.private-dependencies/agent-core-$core_revision\"" "$workflow")" -eq 2 || fail
# linux-neutral sets the same mirrors inside the Swift image, where the workspace is /src.
linux_neutral_section=$(sed -n '/^  linux-neutral:/,/^  installer:/p' "$workflow")
test "$(printf '%s\n' "$linux_neutral_section" | grep -Fxc '            for origin in "https://github.com/m7kni/brewmdm-protocol.git" "https://github.com/brewmdm/protocol.git"; do')" -eq 1 || fail
test "$(printf '%s\n' "$linux_neutral_section" | grep -Fxc '                --original "$origin" \')" -eq 1 || fail
test "$(printf '%s\n' "$linux_neutral_section" | grep -Fxc "                --mirror \"file:///src/.private-dependencies/protocol-$revision\"")" -eq 1 || fail
test "$(printf '%s\n' "$linux_neutral_section" | grep -Fxc '              --original "https://github.com/brewmdm/protocol.git" \')" -eq 1 || fail
test "$(printf '%s\n' "$linux_neutral_section" | grep -Fxc "              --mirror \"file:///src/.private-dependencies/protocol-$revision\"")" -eq 1 || fail
test "$(printf '%s\n' "$linux_neutral_section" | grep -Fxc '              --original "https://github.com/m7kni/brewmdm-agent-core.git" \')" -eq 1 || fail
test "$(printf '%s\n' "$linux_neutral_section" | grep -Fxc "              --mirror \"file:///src/.private-dependencies/agent-core-$core_revision\"")" -eq 1 || fail
test "$(sed -n '/^  linux-neutral:/,/^  installer:/p' "$workflow" | grep -Fxc '          repository: m7kni/brewmdm-protocol')" -eq 1 || fail
test "$(sed -n '/^  linux-neutral:/,/^  installer:/p' "$workflow" | grep -Fxc '          ssh-key: ${{ secrets.BREWMDM_PROTOCOL_DEPLOY_KEY }}')" -eq 1 || fail
test "$(sed -n '/^  linux-neutral:/,/^  installer:/p' "$workflow" | grep -Fxc '          repository: m7kni/brewmdm-agent-core')" -eq 1 || fail
test "$(sed -n '/^  linux-neutral:/,/^  installer:/p' "$workflow" | grep -Fxc '          ssh-key: ${{ secrets.BREWMDM_AGENT_CORE_DEPLOY_KEY }}')" -eq 1 || fail
test "$(grep -Fxc '          test "$(uname -m)" = arm64' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '      - name: Resolve stable SwiftPM scratch path' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '      - name: Reclaim named runner disk and preflight capacity' "$workflow")" -eq 3 || fail
test "$(grep -Fxc "$reclaim_disk_step" "$workflow")" -eq 3 || fail
test "$(grep -Fxc '        id: swiftpm-scratch' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '          cache_slot=${RUNNER_NAME%-*}' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '            "$cache_slot"-[0-9]*|zoomies-*) ;;' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '          test -n "${HOME:-}"' "$workflow")" -eq 1 || fail
# The scratch root is the persistent folder the runner provides when it sets one, the account home
# otherwise. A job that stops honouring the variable starts cold on every runner that wipes its home.
swiftpm_scratch_section=$(sed -n '/^      - name: Resolve stable SwiftPM scratch path/,/^      - name: Record toolchain and platform/p' "$workflow")
scratch_has() {
  test "$(printf '%s\n' "$swiftpm_scratch_section" | grep -Fxc -- "$1")" -eq 1 || fail
}
scratch_has '          if test -n "${ZOOMIES_CACHE_DIR:-}"; then'
scratch_has '            cache_root=$ZOOMIES_CACHE_DIR'
scratch_has '            zoomies_cache_dir_used=true'
scratch_has '            cache_root=$HOME'
scratch_has '            zoomies_cache_dir_used=false'
test "$(printf '%s\n' "$swiftpm_scratch_section" | grep -Ec '^ +(cache_root|zoomies_cache_dir_used)=')" -eq 4 || fail
# A pull request gets a namespace of its own per pull request, never main's and never one shared
# with another pull request. The number arrives through the environment and must be digits; no
# event text is interpolated into the script, and the one expression in the step is that variable.
scratch_has '        env:'
scratch_has '          PR_NUMBER: ${{ github.event.pull_request.number }}'
test "$(printf '%s\n' "$swiftpm_scratch_section" | grep -Fc '${{ github.event')" -eq 1 || fail
scratch_has '            pull_request:*)'
scratch_has '              case "${PR_NUMBER:-}" in'
scratch_has "                ''|*[!0-9]*) exit 1 ;;"
scratch_has '              trust_namespace="isolated-pr-$PR_NUMBER"'
test "$(printf '%s\n' "$swiftpm_scratch_section" | grep -Ec '^ +trust_namespace=')" -eq 3 || fail
test "$(printf '%s\n' "$swiftpm_scratch_section" | grep -Fxc '            *)')" -eq 1 || fail
# A case takes the first arm that matches, so the order is part of the policy: main, then pull
# requests, then every other event. A catch-all moved up would hand main's namespace to all of them.
main_arm_line=$(printf '%s\n' "$swiftpm_scratch_section" | grep -nFx '            push:refs/heads/main|workflow_dispatch:refs/heads/main)' | cut -d: -f1)
pull_request_arm_line=$(printf '%s\n' "$swiftpm_scratch_section" | grep -nFx '            pull_request:*)' | cut -d: -f1)
default_arm_line=$(printf '%s\n' "$swiftpm_scratch_section" | grep -nFx '            *)' | cut -d: -f1)
test -n "$main_arm_line" && test -n "$pull_request_arm_line" && test -n "$default_arm_line" || fail
test "$main_arm_line" -lt "$pull_request_arm_line" && test "$pull_request_arm_line" -lt "$default_arm_line" || fail
test "$(grep -Fxc '            push:refs/heads/main|workflow_dispatch:refs/heads/main)' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '              trust_namespace=trusted-main' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '              trust_namespace="isolated-$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT"' "$workflow")" -eq 1 || fail
test "$(grep -Fxc "          manifest_hash=\$(/usr/bin/shasum -a 256 Package.swift Package.resolved | /usr/bin/shasum -a 256 | /usr/bin/awk '{print \$1}')" "$workflow")" -eq 1 || fail
test "$(grep -Fxc "$swiftpm_scratch_path" "$workflow")" -eq 1 || fail
test "$(grep -Fxc '          if test -e "$scratch_path"; then' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '            scratch_path_preexisted=true' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '            scratch_path_entry_count=$(/usr/bin/find "$scratch_path" -mindepth 1 -maxdepth 1 -print | /usr/bin/wc -l | /usr/bin/tr -d '\'' '\'')' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '            scratch_path_disk_size_kib=$(/usr/bin/du -sk "$scratch_path" | /usr/bin/awk '\''{print $1}'\'')' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '            scratch_path_preexisted=false' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '            scratch_path_entry_count=0' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '            scratch_path_disk_size_kib=0' "$workflow")" -eq 1 || fail
test "$(grep -Fxc "$swiftpm_scratch_log" "$workflow")" -eq 1 || fail
test "$(grep -Fxc '          mkdir -p "$scratch_path"' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '          printf '\''path=%s\n'\'' "$scratch_path" >> "$GITHUB_OUTPUT"' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '          SWIFTPM_SCRATCH_PATH: ${{ steps.swiftpm-scratch.outputs.path }}' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '        run: just test "" --scratch-path "$SWIFTPM_SCRATCH_PATH" --disable-dependency-cache' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '        Scripts/run-swift-test-with-progress.sh swift test --no-parallel {{ swift_test_args }}' "$justfile")" -eq 1 || fail
test "$(grep -Fxc '        run: just lint-workflows' "$workflow")" -eq 1 || fail
test "$(grep -Fxc "    {{ require('actionlint') }} .github/workflows/*.yml" "$justfile")" -eq 1 || fail
test "$(sed -n '/^  installer:/,/^  installer-uninstall:/p' "$workflow" | grep -Fxc '        run: just policy-macos')" -eq 1 || fail
test "$(sed -n '/^  installer:/,/^  installer-uninstall:/p' "$workflow" | grep -Fxc '        run: just installer-check')" -eq 1 || fail
test "$(sed -n '/^  installer:/,/^  installer-uninstall:/p' "$workflow" | grep -Fxc '      - name: Enforce SwiftLint baseline')" -eq 1 || fail
test "$(grep -Fxc '    swiftlint lint --config .swiftlint.yml Sources Tests --reporter json > "$report"' "$justfile")" -eq 1 || fail

test "$(grep -Fxc 'BREWMDM_BUILD_VARIANT=production /usr/bin/swift build --disable-dependency-cache -c release' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc 'release_artifacts=$(BREWMDM_BUILD_VARIANT=production /usr/bin/swift build --disable-dependency-cache -c release --show-bin-path | /usr/bin/tail -n 1)' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc 'protocol_dependency_graph="$temporary_root/protocol-dependency-graph.json"' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc 'protocol_checkout=${BREWMDM_PROTOCOL_ROOT:-$("$repo_root/Scripts/resolve-protocol-root.sh")}' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc 'agent_core_checkout=${BREWMDM_AGENT_CORE_ROOT:-$("$repo_root/Scripts/resolve-agent-core-root.sh")}' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc 'test_package_root="$temporary_root/test-variant-package"' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc '/bin/cp "$repo_root/Package.swift" "$repo_root/Package.resolved" "$test_package_root/"' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc '/bin/ln -s "$repo_root/Sources" "$test_package_root/Sources"' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc '/bin/ln -s "$repo_root/Tests" "$test_package_root/Tests"' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc 'for origin in https://github.com/m7kni/brewmdm-protocol.git https://github.com/brewmdm/protocol.git; do' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc '    /usr/bin/swift package --package-path "$test_package_root" config set-mirror \' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc '        --original "$origin" \' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc '        --mirror "file://$protocol_checkout"' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc '    --original https://github.com/m7kni/brewmdm-agent-core.git \' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc '    --mirror "file://$agent_core_checkout"' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc '/usr/bin/swift package --package-path "$test_package_root" config set-mirror \' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc '    test "$(/usr/bin/swift package --package-path "$test_package_root" config get-mirror --original "$origin")" = "file://$protocol_checkout"' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fc '/usr/bin/swift package --package-path "$test_package_root" config get-mirror --original' "$package_skeleton")" -eq 2 || fail
test "$(grep -Fxc 'BREWMDM_BUILD_VARIANT=test /usr/bin/swift package --package-path "$test_package_root" \' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc '    --package-path "$test_package_root" \' "$package_skeleton")" -eq 2 || fail
test "$(grep -Fxc '    --scratch-path "$test_build_root" \' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc '    show-dependencies --format json > "$protocol_dependency_graph"' "$package_skeleton")" -eq 1 || fail
# The pinned revision must come out of the committed lockfile, never out of a
# second resolution of the same checkout -- that compared a value to itself. And
# the checkout must be resolved exactly once, so BREWMDM_PROTOCOL_ROOT cannot be
# honoured by one line and ignored by the next (release run 32653587280).
test "$(grep -Fxc 'protocol_revision=$("$repo_root/Scripts/protocol-pinned-revision.sh" "$repo_root/Package.resolved")' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fc '$("$repo_root/Scripts/resolve-protocol-root.sh")' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fc 'if [ "$(git -C "$protocol_checkout" rev-parse HEAD)" != "$protocol_revision" ]; then' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fc 'if [ "$(git -C "$agent_core_checkout" rev-parse HEAD)" != "$agent_core_revision" ]; then' "$package_skeleton")" -eq 1 || fail
# Same class of defect, one dependency across: the agent-core pin must come out
# of the lockfile the test-variant build consumes -- the copy under
# $test_package_root, never $repo_root/Package.resolved -- read through the
# shared reader that tolerates the mirror-rewritten `agent-core-<revision>`
# identity, and the checkout must be RESOLVED rather than assumed at a path
# SwiftPM stops producing under a mirror. ci.yml passes
# BREWMDM_AGENT_CORE_ROOT explicitly and never exercised the fallback;
# release-package.yml passes nothing and died on it (run 32655446203).
test "$(grep -Fxc 'agent_core_revision=$("$repo_root/Scripts/protocol-pinned-revision.sh" "$test_package_root/Package.resolved" agent-core)' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fc '$("$repo_root/Scripts/resolve-agent-core-root.sh")' "$package_skeleton")" -eq 1 || fail
if grep -F 'protocol_checkouts_root=' "$package_skeleton" >/dev/null; then fail; fi
if grep -E '\.build/checkouts/(brewmdm-)?protocol/schema/homebrew-containment-runtime-limits\.v1\.json' "$package_skeleton" >/dev/null; then fail; fi
if grep -F '.build/checkouts/brewmdm-agent-core' "$package_skeleton" >/dev/null; then fail; fi
packaging_section=$(sed -n '/^  packaging:/,/^  swift-test:/p' "$workflow")
test "$(printf '%s\n' "$packaging_section" | grep -Fxc '      - name: Run packaging gate under release mirror topology')" -eq 1 || fail
test "$(printf '%s\n' "$packaging_section" | grep -Fxc "          path: .private-dependencies/protocol-$revision")" -eq 1 || fail
test "$(printf '%s\n' "$packaging_section" | grep -Fxc "          path: .private-dependencies/agent-core-$core_revision")" -eq 1 || fail
test "$(printf '%s\n' "$packaging_section" | grep -Fxc "              --mirror \"file://\$GITHUB_WORKSPACE/.private-dependencies/protocol-$revision\"")" -eq 1 || fail
test "$(printf '%s\n' "$packaging_section" | grep -Fxc "            --mirror \"file://\$GITHUB_WORKSPACE/.private-dependencies/agent-core-$core_revision\"")" -eq 1 || fail
recipe_has "$packaging_recipe" '    Packaging/test-package-skeleton.sh'
# The packaging job runs the build-variant check once per variant, after the packaging gate.
test "$(printf '%s\n' "$packaging_section" | grep -Fxc '      - name: Check the compiled build variant')" -eq 1 || fail
test "$(printf '%s\n' "$packaging_section" | grep -Fxc '          for variant in production test; do')" -eq 1 || fail
test "$(printf '%s\n' "$packaging_section" | grep -Fxc '            BREWMDM_BUILD_VARIANT="$variant" just variant-check')" -eq 1 || fail
gate_line=$(printf '%s\n' "$packaging_section" | grep -nF 'just packaging-check' | head -n 1 | cut -d: -f1)
variant_line=$(printf '%s\n' "$packaging_section" | grep -nF 'just variant-check' | head -n 1 | cut -d: -f1)
test -n "$gate_line" && test -n "$variant_line" && test "$gate_line" -lt "$variant_line" || fail
if printf '%s\n' "$packaging_section" | grep -F 'BREWMDM_AGENT_CORE_ROOT=' >/dev/null; then fail; fi
test "$(printf '%s\n' "$packaging_section" | grep -Fc 'BREWMDM_PROTOCOL_ROOT=')" -eq 1 || fail
test "$(grep -Fxc "        run: BREWMDM_PROTOCOL_ROOT=\"\$GITHUB_WORKSPACE/.private-dependencies/protocol-$revision\" just packaging-check" "$workflow")" -eq 1 || fail

assert_reclaim_before() {
  section_start=$1
  section_end=$2
  later_marker=$3
  section=$(sed -n "/^  ${section_start}:/,${section_end}p" "$workflow")
  reclaim_line=$(printf '%s\n' "$section" | grep -nF "$reclaim_disk_step" | head -n 1 | cut -d: -f1)
  later_line=$(printf '%s\n' "$section" | grep -nF "$later_marker" | head -n 1 | cut -d: -f1)
  test -n "$reclaim_line" || fail
  test -n "$later_line" || fail
  test "$reclaim_line" -lt "$later_line" || fail
}

assert_reclaim_before installer '/^  installer-uninstall:/' '      - name: Enforce SwiftLint baseline'
assert_reclaim_before packaging '/^  swift-test:/' '      - name: Check out private protocol dependency'
assert_reclaim_before swift-test '$' '      - name: Check out private protocol dependency'

if grep -F 'actionlint/releases/download/' "$workflow" >/dev/null; then fail; fi
if grep -F 'RUNNER_TEMP/actionlint' "$workflow" >/dev/null; then fail; fi
if grep -F 'go install ' "$workflow" >/dev/null; then fail; fi
if grep -Eq "$forbidden_pattern" "$workflow"; then fail; fi

echo 'private dependency CI policy passed'
