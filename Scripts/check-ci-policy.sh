#!/bin/sh
set -eu

fail() {
  echo 'private dependency CI policy failed' >&2
  exit 1
}

test "$#" -ge 1 && test "$#" -le 3 || fail
workflow=$1
# The exact action pins the workflows use. Renovate moves them here in the same update.
checkout_action='actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1' # v7.0.1
just_action='extractions/setup-just@53165ef7e734c5c07cb06b3c8e7b647c5aa16db3' # v4.0.0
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
        or sha256(body).hexdigest() != "3893ce91b03ceebe83003020bf07717acff117b32fa2bec7cd6a3e68d22393d3"):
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

# release-please holds two repository secrets and an OpenBao identity, which no other workflow may.
# Only this exact path earns that, and the whole file is pinned: a changed trigger, guard, permission,
# step or input needs fresh guarded review. Only the releases of its two actions may move.
if test "${workflow##*/}" = release-please.yml; then
  repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)
  workflow_dir=$(CDPATH= cd -- "$(dirname -- "$workflow")" && pwd -P)
  test "$#" -eq 1 && test "$workflow_dir" = "$repo_root/.github/workflows" && test ! -L "$workflow" || fail
  python3 -I - "$workflow" <<'PY' || fail
from hashlib import sha256
from pathlib import Path
import re
import sys

pinned, count = re.subn(
    rb"(uses: (?:rknightion/\.github/\.github/actions/broker-token|googleapis/release-please-action))"
    rb"@[0-9a-f]{40} # v[0-9]+\.[0-9]+\.[0-9]+\n",
    rb"\1@PIN\n",
    Path(sys.argv[1]).read_bytes(),
)
if count != 2 or sha256(pinned).hexdigest() != "d601b0f5dd7bbba2eff93a45fadad8b8c079482436ccb50668ed97e45237fdfe":
    sys.exit(1)
PY
  echo 'release-please workflow policy passed'
  exit 0
fi

# All other workflows pick their existing assertions by the file's first line.
# ci.yml is the heavy workflow; pr-metadata.yml holds the three pull request metadata checks under
# their own required sentinel, pr-metadata-success, so that a title or body edit reruns only it.
forbidden_pattern='brewmdm-signing|macos-pool|ci-fleet-|macos-26-(arm64|intel)|pull_request_target:|workflow_run:|[[:space:]]token:|ssh-strict:[[:space:]]*false|persist-credentials:[[:space:]]*true|^[[:space:]]*permissions:[[:space:]]*(write-all|read-all)'
revision='b9b5e71852eac5a5b0fa29e8ea2bd36944585dd0'
core_revision='8ad2f670ca7a2d522160bb05b4df5bf8fde5ea0c'

# Every job names a GitHub-hosted image, never a private runner. The assertions below also pin which
# of the two images each job uses.
fixed_runners() {
  if grep -F 'runs-on' "$workflow" | grep -Fxv -e '    runs-on: ubuntu-24.04' -e '      runs-on: ubuntu-24.04' \
    -e '    runs-on: xcode-27' >/dev/null; then fail; fi
}
# The dependencies are public, so these workflows hold no repository secret and no SSH key.
no_secrets() {
  if grep -E 'secrets\.|secrets\[|secrets:|ssh-key|ssh-strict' "$workflow" >/dev/null; then fail; fi
}
# The hosted Mac image defaults to an older Xcode. $1 is the number of Mac jobs in the file.
hosted_mac_steps() {
  test "$(grep -Fxc '      - name: Select Xcode 27.3' "$workflow")" -eq "$1" || fail
  test "$(grep -Fxc '          developer_dir=/Applications/Xcode_27.3.app/Contents/Developer' "$workflow")" -eq "$1" || fail
  test "$(grep -Fxc '          echo "DEVELOPER_DIR=$developer_dir" >> "$GITHUB_ENV"' "$workflow")" -eq "$1" || fail
  test "$(grep -Fc 'DEVELOPER_DIR=' "$workflow")" -eq "$1" || fail
  if grep -F 'runner.environment' "$workflow" >/dev/null; then fail; fi
  # The CI matrix shares only the named dependency paths with packaging.
  # Focused red proofs keep their separate, uncached temporary directory.
  scratch_path=$2
  scratch_section=$(sed -n '/^      - name: Resolve SwiftPM scratch path$/,/^$/p' "$workflow")
  expected_scratch_section='      - name: Resolve SwiftPM scratch path
        id: swiftpm-scratch
        shell: bash
        run: printf '\''path=%s\n'\'' "'"$scratch_path"'" >> "$GITHUB_OUTPUT"'
  test "$scratch_section" = "$expected_scratch_section" || fail
  if grep -E 'RUNNER_NAME|ZOOMIES_CACHE_DIR|brewmdm-swiftpm|reclaim-disk' "$workflow" >/dev/null; then fail; fi
}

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
    fixed_runners
    no_secrets
    hosted_mac_steps 1 '$RUNNER_TEMP/swiftpm-scratch'
    test "$(grep -Fxc '    runs-on: xcode-27' "$workflow")" -eq 1 || fail
    test "$(grep -Ec '^[[:space:]]*runs-on:' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '      - name: Assert macOS 27 floor' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '          macos_version=$(/usr/bin/sw_vers -productVersion)' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '          macos_major=${macos_version%%.*}' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '          case "$macos_major" in' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '            27|28|29|[3-9][0-9]|[1-9][0-9][0-9]) ;;' "$workflow")" -eq 1 || fail
    test "$(grep -Fc "uses: $checkout_action" "$workflow")" -eq 3 || fail
    test "$(grep -Fc "uses: $just_action" "$workflow")" -eq 1 || fail
    test "$(grep -Fxc "          just-version: '1.60.0'" "$workflow")" -eq 1 || fail
    test "$(grep -Fc 'uses:' "$workflow")" -eq 4 || fail
    test "$(grep -Fxc '          repository: m7kni/brewmdm-protocol' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '          repository: m7kni/brewmdm-agent-core' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc "          ref: $revision" "$workflow")" -eq 1 || fail
    test "$(grep -Fxc "          ref: $core_revision" "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '          fetch-depth: 0' "$workflow")" -eq 2 || fail
    test "$(grep -Fxc "          path: .private-dependencies/protocol-$revision" "$workflow")" -eq 1 || fail
    test "$(grep -Fxc "          path: .private-dependencies/agent-core-$core_revision" "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '          persist-credentials: false' "$workflow")" -eq 3 || fail
    test "$(grep -Fxc "            '$revision'" "$workflow")" -eq 1 || fail
    test "$(grep -Fxc "            '$core_revision'" "$workflow")" -eq 1 || fail
    test "$(grep -Fxc "          for origin in 'https://github.com/m7kni/brewmdm-protocol.git' 'https://github.com/brewmdm/protocol.git'; do" "$workflow")" -eq 1 || fail
    test "$(grep -Fxc "              --mirror \"file://\$GITHUB_WORKSPACE/.private-dependencies/protocol-$revision\"" "$workflow")" -eq 1 || fail
    test "$(grep -Fxc "            --mirror \"file://\$GITHUB_WORKSPACE/.private-dependencies/agent-core-$core_revision\"" "$workflow")" -eq 1 || fail
    test "$(grep -Fc 'trusted-main' "$workflow")" -eq 0 || fail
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
    test "$(sed -n '/^  pr-metadata-success:/,$p' "$workflow" | grep -Fxc '    runs-on: ubuntu-24.04')" -eq 1 || fail
    test "$(sed -n '/^  pr-metadata-success:/,$p' "$workflow" | grep -Fxc '    permissions: {}')" -eq 1 || fail
    test "$(sed -n '/^  backlog-freeze:/,/^  pr-metadata:/p' "$workflow" | grep -Fxc '    runs-on: ubuntu-24.04')" -eq 1 || fail
    test "$(grep -Fxc '    runs-on: ubuntu-24.04' "$workflow")" -eq 2 || fail
    fixed_runners
    no_secrets
    # The two reusables name their image through their runs-on input.
    test "$(sed -n '/^  ac-evidence:/,/^  backlog-freeze:/p' "$workflow" | grep -Fxc '      runs-on: ubuntu-24.04')" -eq 1 || fail
    test "$(sed -n '/^  pr-metadata:/,/^  pr-metadata-success:/p' "$workflow" | grep -Fxc '      runs-on: ubuntu-24.04')" -eq 1 || fail
    test "$(grep -Ec '^[[:space:]]*runs-on:' "$workflow")" -eq 4 || fail
    test "$(grep -Fxc '          EVIDENCE: ${{ needs.ac-evidence.result }}' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '          FREEZE: ${{ needs.backlog-freeze.result }}' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '          METADATA: ${{ needs.pr-metadata.result }}' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '          if [ "$EVIDENCE" != "success" ] || [ "$FREEZE" != "success" ] || [ "$METADATA" != "success" ]; then' "$workflow")" -eq 1 || fail
    if grep -Eq "$forbidden_pattern" "$workflow"; then fail; fi
    echo 'private dependency CI policy passed'
    exit 0
    ;;
  'name: Workflow policy')
    # The trusted lint reads pull requests as data, with a read-only token and no secret.
    no_secrets
    test "$(sed -n '/^on:/,/^permissions:/p' "$workflow" | grep -Ec '^  [A-Za-z_]+:')" -eq 1 || fail
    test "$(grep -Fxc '  pull_request:' "$workflow")" -eq 1 || fail
    test "$(grep -Ec '^[[:space:]]*permissions:' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '  contents: read' "$workflow")" -eq 1 || fail
    test "$(grep -Fc 'id-token' "$workflow")" -eq 0 || fail
    test "$(grep -Ec '^[[:space:]]+[A-Za-z0-9_-]+:[[:space:]]+write$' "$workflow")" -eq 0 || fail
    test "$(grep -Fxc '    name: Trusted workflow lint' "$workflow")" -eq 1 || fail
    test "$(grep -Ec '^    runs-on:' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '    runs-on: ubuntu-24.04' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '          persist-credentials: false' "$workflow")" -eq 1 || fail
    test "$(grep -Ecx '        uses: zizmorcore/zizmor-action@[0-9a-f]{40} # v[0-9.]+' "$workflow")" -eq 1 || fail
    # The base comes from the checked merge commit, and the engine is read from that base.
    test "$(grep -Fxc '          if [ "$merge" != "$GITHUB_SHA" ] || [ "$head" != "$HEAD_SHA" ] || [ -n "$extra" ]; then' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '          echo "BASE=$base" >> "$GITHUB_ENV"' "$workflow")" -eq 1 || fail
    test "$(grep -Fc 'BASE=' "$workflow")" -eq 1 || fail
    test "$(grep -Ec '^[[:space:]]+BASE:' "$workflow")" -eq 0 || fail
    test "$(grep -Fxc '            git -C candidate cat-file blob "$BASE:.github/workflow-policy/$file" > "$RUNNER_TEMP/workflow-policy/$file"' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '        run: ruby "$RUNNER_TEMP/workflow-policy/collect.rb"' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '        run: python3 -I "$RUNNER_TEMP/workflow-policy/self-test"' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '          "$RUNNER_TEMP/actionlint" -config-file .github/actionlint.yaml .github/workflows/*' "$workflow")" -eq 1 || fail
    test "$(grep -Fxc '      - name: Prove independent pull request workflow policy' "$workflow")" -eq 1 || fail
    if grep -Eq 'pull_request_target:|workflow_run:|persist-credentials:[[:space:]]*true' "$workflow"; then fail; fi
    echo 'private dependency CI policy passed'
    exit 0
    ;;
  'name: CI') ;;
  *) fail ;;
esac

package_skeleton=${2:-$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)/Packaging/test-package-skeleton.sh}
justfile=${3:-$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)/justfile}
test -f "$package_skeleton" || fail
test -f "$justfile" || fail

just_recipe_section() {
  awk -v recipe="$1" '
    index($0, recipe ":") == 1 { capture = 1; print; next }
    capture && /^[a-z][a-z0-9_-]*([^:]*)?:/ { exit }
    capture { print }
  ' "$justfile"
}

policy_recipe=$(just_recipe_section policy)
policy_macos_recipe=$(just_recipe_section policy-macos)
policy_release_recipe=$(just_recipe_section policy-release)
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
# A running main run is never cancelled; a waiting one gives way to a newer push, which contains
# its commit. A rerun keeps a group of its own, so it replaces nothing. A pull request's older run
# is superseded by its newer one.
test "$(grep -Fxc '  group: ci-${{ github.event_name }}-${{ github.event_name == '\''pull_request'\'' && github.event.pull_request.number || (github.event_name == '\''push'\'' && github.run_attempt == 1 && '\''main'\'') || github.run_id }}' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '  cancel-in-progress: ${{ github.event_name == '\''pull_request'\'' }}' "$workflow")" -eq 1 || fail
# The metadata jobs live in pr-metadata.yml now (asserted when the checker runs on that file). Their
# reusables, their job ids and their results must not reappear here.
test "$(grep -Ec '^  (ac-evidence|backlog-freeze|zizmor|pr-metadata|pr-metadata-success):' "$workflow")" -eq 0 || fail
# The one hub action here is the docs check, pinned by release SHA in the always-run policy job, with
# no input that downgrades it to a warning.
test "$(sed -n '/^  policy:/,/^  linux-neutral:/p' "$workflow" | grep -Ecx '        uses: rknightion/\.github/\.github/actions/docs-check@[0-9a-f]{40} # v[0-9]+\.[0-9]+\.[0-9]+')" -eq 1 || fail
test "$(grep -Fc 'rknightion/.github' "$workflow")" -eq 1 || fail
test "$(grep -Fc 'page-kinds' "$workflow")" -eq 0 || fail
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
test "$(sed -n '/^  ci-success:/,/^  actionlint:/p' "$workflow" | grep -Fxc '    runs-on: ubuntu-24.04')" -eq 1 || fail
test "$(grep -Fxc '    name: Swift tests (${{ matrix.variant }})' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '      fail-fast: false' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '        variant: [production, test]' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '      BREWMDM_BUILD_VARIANT: ${{ matrix.variant }}' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '    runs-on: xcode-27' "$workflow")" -eq 3 || fail
test "$(grep -Fxc '      - name: Assert macOS 27 floor' "$workflow")" -eq 3 || fail
test "$(grep -Fxc '          macos_version=$(/usr/bin/sw_vers -productVersion)' "$workflow")" -eq 3 || fail
test "$(grep -Fxc '          macos_major=${macos_version%%.*}' "$workflow")" -eq 3 || fail
test "$(grep -Fxc '          case "$macos_major" in' "$workflow")" -eq 3 || fail
test "$(grep -Fxc '            27|28|29|[3-9][0-9]|[1-9][0-9][0-9]) ;;' "$workflow")" -eq 3 || fail
test "$(grep -Fxc '    runs-on: ubuntu-24.04' "$workflow")" -eq 5 || fail
test "$(grep -Ec '^[[:space:]]*runs-on:' "$workflow")" -eq 8 || fail
fixed_runners
no_secrets
hosted_mac_steps 3 '$GITHUB_WORKSPACE/.build'
test "$(sed -n '/^  actionlint:/,/^  policy:/p' "$workflow" | grep -Fxc '    runs-on: ubuntu-24.04')" -eq 1 || fail
test "$(sed -n '/^  policy:/,/^  linux-neutral:/p' "$workflow" | grep -Fxc '    runs-on: ubuntu-24.04')" -eq 1 || fail
test "$(sed -n '/^  policy:/,/^  linux-neutral:/p' "$workflow" | grep -Fxc '        run: just policy')" -eq 1 || fail
recipe_has "$policy_recipe" 'policy: policy-release'
recipe_has "$policy_recipe" '    Scripts/check-ci-policy.test.sh'
recipe_has "$policy_recipe" '    Scripts/signing-trust.test.sh'
recipe_has "$policy_recipe" '    Scripts/check-containment-composition.test.sh'
recipe_has "$policy_recipe" '    Scripts/check-preauthorisation-composition.test.sh'
recipe_has "$policy_recipe" '    Scripts/check-tap-trust-composition.test.sh'
recipe_has "$policy_recipe" '    Scripts/check-unchecked-sendable.test.sh'
recipe_has "$policy_recipe" '    Scripts/check-swiftlint-report.test.sh'
recipe_has "$policy_recipe" '    Scripts/check-license.sh'
recipe_has "$policy_macos_recipe" 'policy-macos: policy-release'
recipe_has "$policy_macos_recipe" '    Scripts/check-package-policy.test.sh'
recipe_has "$policy_macos_recipe" '    Scripts/check-build-variant-consistency.test.sh'
recipe_has "$policy_macos_recipe" '    Scripts/check-endpoint-update-authority-policy.test.sh'
recipe_has "$policy_macos_recipe" '    Scripts/resolve-protocol-root.test.sh'
recipe_has "$policy_macos_recipe" '    Scripts/resolve-agent-core-root.test.sh'
recipe_has "$policy_macos_recipe" '    Scripts/normalize-endpoint-update-window.test.sh'
recipe_has "$policy_macos_recipe" '    Packaging/test-timestamped-signing.sh'
recipe_has "$policy_release_recipe" '    Scripts/check-release-workflow-policy.test.sh'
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
# linux-neutral streams the workspace into the pinned Swift image instead of running as a container:
# job. It runs on an x64 runner, so the image is pinned to its linux/amd64 manifest.
test "$(sed -n '/^  linux-neutral:/,/^  installer:/p' "$workflow" | grep -Fxc '    runs-on: ubuntu-24.04')" -eq 1 || fail
test "$(sed -n '/^  linux-neutral:/,/^  installer:/p' "$workflow" | grep -Ec '^    container:')" -eq 0 || fail
test "$(sed -n '/^  linux-neutral:/,/^  installer:/p' "$workflow" | grep -Fxc '      SWIFT_IMAGE: docker.io/library/swift:6.4@sha256:a7ccecd008cf59629610e994ab04f889d551b8ccc5a377284119f504fd56bbec')" -eq 1 || fail
# Pulls stay on the pinned official Swift image digest from Docker Hub.
linux_neutral_section=$(sed -n '/^  linux-neutral:/,/^  installer:/p' "$workflow")
recipe_has "$linux_neutral_section" '          swift_image="$SWIFT_IMAGE"'
recipe_has "$linux_neutral_section" '            docker pull "$swift_image"'
recipe_has "$linux_neutral_section" '          tar -cf - . | docker run --pull=never --rm -i "$swift_image" bash -c '\'''
test "$(sed -n '/^  linux-neutral:/,/^  installer:/p' "$workflow" | grep -Fxc '            export LINUX_NEUTRAL_SWIFTPM_SCRATCH=/tmp/linux-neutral-swiftpm')" -eq 1 || fail
recipe_has "$linux_neutral_section" '                Scripts/build-linux-neutral.sh 2>&1 | tee "$build_log" && return 0'
recipe_has "$linux_neutral_section" '            build_neutral'
recipe_has "$linux_neutral_section" '            if build_neutral; then'
recipe_has "$linux_neutral_section" "            build_neutral'"
test "$(sed -n '/^  linux-neutral:/,/^  installer:/p' "$workflow" | grep -Fxc '            printf '\''"'\''"'\''\nimport Darwin\n'\''"'\''"'\'' >> "$source_path"')" -eq 1 || fail
test "$(sed -n '/^  linux-neutral:/,/^  installer:/p' "$workflow" | grep -Fxc '            restore_source')" -eq 1 || fail
test "$(sed -n '/^  installer:/,/^  installer-uninstall:/p' "$workflow" | grep -Fxc '    runs-on: xcode-27')" -eq 1 || fail
test "$(sed -n '/^  installer-uninstall:/,/^  packaging:/p' "$workflow" | grep -Fxc '    runs-on: ubuntu-24.04')" -eq 1 || fail
test "$(sed -n '/^  packaging:/,/^  swift-test:/p' "$workflow" | grep -Fxc '    runs-on: xcode-27')" -eq 1 || fail
test "$(sed -n '/^  swift-test:/,$p' "$workflow" | grep -Fxc '    runs-on: xcode-27')" -eq 1 || fail
test "$(sed -n '/^  packaging:/,/^  swift-test:/p' "$workflow" | grep -Fxc '    timeout-minutes: 30')" -eq 1 || fail
test "$(sed -n '/^  swift-test:/,$p' "$workflow" | grep -Fxc '    timeout-minutes: 30')" -eq 1 || fail
test "$(grep -Fc "uses: $checkout_action" "$workflow")" -eq 13 || fail
test "$(grep -Fc 'uses: actions/cache@' "$workflow")" -eq 2 || fail
test "$(grep -Fc 'uses:' "$workflow")" -eq 22 || fail
# Only public upstream bare clones, no restore prefix. Identical relative
# paths keep the action's cache version stable across disposable runners.
check_dependency_cache() {
  section=$1
  recipe_has "$section" '          digest=$({ xcodebuild -version && shasum -a 256 Package.swift Package.resolved; } | shasum -a 256)'
  recipe_has "$section" '          echo "digest=${digest%% *}" >> "$GITHUB_OUTPUT"'
  actual=$(printf '%s\n' "$section" | sed -n '/^      - name: Cache Swift dependency repositories$/,/^$/p')
  expected='      - name: Cache Swift dependency repositories
        uses: actions/cache@55cc8345863c7cc4c66a329aec7e433d2d1c52a9 # v6.1.0
        with:
          path: |
            .build/repositories/swift-asn1-*
            .build/repositories/swift-crypto-*
          key: swiftpm-repos-v1-${{ runner.os }}-${{ runner.arch }}-${{ steps.dependencies.outputs.digest }}'
  test "$actual" = "$expected" || fail
}
check_dependency_cache "$(sed -n '/^  packaging:/,/^  swift-test:/p' "$workflow")"
check_dependency_cache "$(sed -n '/^  swift-test:/,$p' "$workflow")"
test "$(grep -Fc "uses: $just_action" "$workflow")" -eq 6 || fail
test "$(grep -Fxc "          just-version: '1.60.0'" "$workflow")" -eq 6 || fail
test "$(sed -n '/^  actionlint:/,/^  policy:/p' "$workflow" | grep -Fc "uses: $just_action")" -eq 1 || fail
test "$(sed -n '/^  policy:/,/^  linux-neutral:/p' "$workflow" | grep -Fc "uses: $just_action")" -eq 1 || fail
test "$(sed -n '/^  installer-uninstall:/,/^  packaging:/p' "$workflow" | grep -Fc "uses: $just_action")" -eq 1 || fail
test "$(sed -n '/^  installer:/,/^  installer-uninstall:/p' "$workflow" | grep -Fc "uses: $just_action")" -eq 1 || fail
test "$(sed -n '/^  packaging:/,/^  swift-test:/p' "$workflow" | grep -Fc "uses: $just_action")" -eq 1 || fail
test "$(sed -n '/^  swift-test:/,$p' "$workflow" | grep -Fc "uses: $just_action")" -eq 1 || fail
# The hosted images carry neither actionlint nor SwiftLint, so both are pinned downloads, installed
# before the step that runs them.
actionlint_section=$(sed -n '/^  actionlint:/,/^  policy:/p' "$workflow")
recipe_has "$actionlint_section" '          ACTIONLINT_VERSION: "1.7.12"'
recipe_has "$actionlint_section" '          ACTIONLINT_SHA256: "8aca8db96f1b94770f1b0d72b6dddcb1ebb8123cb3712530b08cc387b349a3d8"'
recipe_has "$actionlint_section" '          printf '\''%s  %s\n'\'' "$ACTIONLINT_SHA256" "$archive" | sha256sum --check --strict'
recipe_has "$actionlint_section" '          echo "$RUNNER_TEMP/actionlint-bin" >> "$GITHUB_PATH"'
test "$(grep -Fc 'actionlint/releases/download/' "$workflow")" -eq 1 || fail
installer_section=$(sed -n '/^  installer:/,/^  installer-uninstall:/p' "$workflow")
recipe_has "$installer_section" '            "https://github.com/realm/SwiftLint/releases/download/0.65.1/portable_swiftlint.zip"'
recipe_has "$installer_section" '          printf '\''%s  %s\n'\'' '\''c1e429b0599cf1b516f369a2d9ec04eaf0e436f3c12b637df8851fa52ff694d0'\'' \'
recipe_has "$installer_section" '            "$swiftlint_archive" | shasum -a 256 --check'
recipe_has "$installer_section" '          echo "$RUNNER_TEMP/swiftlint" >> "$GITHUB_PATH"'
test "$(grep -Fc 'SwiftLint/releases/download/' "$workflow")" -eq 1 || fail
installed_before() {
  install_line=$(printf '%s\n' "$1" | grep -nFx "      - name: $2" | cut -d: -f1)
  run_line=$(printf '%s\n' "$1" | grep -nFx "      - name: $3" | cut -d: -f1)
  test -n "$install_line" && test -n "$run_line" && test "$install_line" -lt "$run_line" || fail
}
installed_before "$actionlint_section" 'Install checksum-verified actionlint' 'Lint GitHub Actions workflows'
installed_before "$installer_section" 'Install checksum-verified SwiftLint' 'Enforce SwiftLint baseline'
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
test "$(printf '%s\n' "$linux_neutral_section" | grep -Fxc '              --original "https://github.com/m7kni/brewmdm-protocol.git" \')" -eq 1 || fail
test "$(printf '%s\n' "$linux_neutral_section" | grep -Fxc "              --mirror \"file:///src/.private-dependencies/protocol-$revision\"")" -eq 1 || fail
test "$(printf '%s\n' "$linux_neutral_section" | grep -Fxc '              --original "https://github.com/m7kni/brewmdm-agent-core.git" \')" -eq 1 || fail
test "$(printf '%s\n' "$linux_neutral_section" | grep -Fxc "              --mirror \"file:///src/.private-dependencies/agent-core-$core_revision\"")" -eq 1 || fail
test "$(sed -n '/^  linux-neutral:/,/^  installer:/p' "$workflow" | grep -Fxc '          repository: m7kni/brewmdm-protocol')" -eq 1 || fail
test "$(sed -n '/^  linux-neutral:/,/^  installer:/p' "$workflow" | grep -Fxc '          repository: m7kni/brewmdm-agent-core')" -eq 1 || fail
test "$(grep -Fxc '          test "$(uname -m)" = arm64' "$workflow")" -eq 1 || fail
# The serial gate is unconditional. The optional replay must use the same
# variant, protocol vectors and scratch binaries, not rebuild or change scope.
swift_test_env='        env:
          BREWMDM_PROTOCOL_ROOT: ${{ github.workspace }}/.private-dependencies/protocol-'"$revision"'
          SWIFTPM_SCRATCH_PATH: ${{ steps.swiftpm-scratch.outputs.path }}'
expected_tests='      - name: Run Swift tests
'"$swift_test_env"'
        run: just test "" --scratch-path "$SWIFTPM_SCRATCH_PATH" --disable-dependency-cache

      - name: Trial parallel Swift tests on the same binaries
        if: github.event_name == '\''workflow_dispatch'\'' && inputs.parallel_trial
'"$swift_test_env"'
        run: |
          Scripts/run-swift-test-with-progress.sh swift test --parallel --skip-build \
            --scratch-path "$SWIFTPM_SCRATCH_PATH" --disable-dependency-cache'
test "$(sed -n '/^      - name: Run Swift tests$/,$p' "$workflow")" = "$expected_tests" || fail
test "$(grep -Fxc '        Scripts/run-swift-test-with-progress.sh swift test --no-parallel {{ swift_test_args }}' "$justfile")" -eq 1 || fail
test "$(grep -Fxc '        run: just lint-workflows' "$workflow")" -eq 1 || fail
test "$(grep -Fxc "    {{ require('actionlint') }} .github/workflows/*.yml" "$justfile")" -eq 1 || fail
test "$(sed -n '/^  installer:/,/^  installer-uninstall:/p' "$workflow" | grep -Fxc '        run: just policy-macos')" -eq 1 || fail
test "$(sed -n '/^  installer:/,/^  installer-uninstall:/p' "$workflow" | grep -Fxc '        run: just installer-check')" -eq 1 || fail
test "$(sed -n '/^  installer:/,/^  installer-uninstall:/p' "$workflow" | grep -Fxc '      - name: Enforce SwiftLint baseline')" -eq 1 || fail
test "$(grep -Fxc '    swiftlint lint --config .swiftlint.yml Sources Tests --reporter json > "$report"' "$justfile")" -eq 1 || fail

# The default build inherits the caller's variant; only the scratch build overrides it.
test "$(grep -Fxc 'case "${BREWMDM_BUILD_VARIANT-production}" in' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc '    test) scratch_variant=production ;;' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc '    *) scratch_variant=test ;;' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc '/usr/bin/swift build --disable-dependency-cache -c release' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc 'default_artifacts=$(/usr/bin/swift build --disable-dependency-cache -c release --show-bin-path | /usr/bin/tail -n 1)' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc 'BREWMDM_BUILD_VARIANT="$scratch_variant" /usr/bin/swift build --disable-dependency-cache \' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc 'scratch_artifacts=$(BREWMDM_BUILD_VARIANT="$scratch_variant" /usr/bin/swift build --disable-dependency-cache \' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc 'protocol_dependency_graph="$temporary_root/protocol-dependency-graph.json"' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc 'protocol_checkout=${BREWMDM_PROTOCOL_ROOT:-$("$repo_root/Scripts/resolve-protocol-root.sh")}' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc 'agent_core_checkout=${BREWMDM_AGENT_CORE_ROOT:-$("$repo_root/Scripts/resolve-agent-core-root.sh")}' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc 'scratch_package_root="$temporary_root/other-variant-package"' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc '/bin/cp "$repo_root/Package.swift" "$repo_root/Package.resolved" "$scratch_package_root/"' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc '/bin/ln -s "$repo_root/Sources" "$scratch_package_root/Sources"' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc '/bin/ln -s "$repo_root/Tests" "$scratch_package_root/Tests"' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc 'for origin in https://github.com/m7kni/brewmdm-protocol.git https://github.com/brewmdm/protocol.git; do' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc '    /usr/bin/swift package --package-path "$scratch_package_root" config set-mirror \' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc '        --original "$origin" \' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc '        --mirror "file://$protocol_checkout"' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc '    --original https://github.com/m7kni/brewmdm-agent-core.git \' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc '    --mirror "file://$agent_core_checkout"' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc '/usr/bin/swift package --package-path "$scratch_package_root" config set-mirror \' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc '    test "$(/usr/bin/swift package --package-path "$scratch_package_root" config get-mirror --original "$origin")" = "file://$protocol_checkout"' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fc '/usr/bin/swift package --package-path "$scratch_package_root" config get-mirror --original' "$package_skeleton")" -eq 2 || fail
test "$(grep -Fxc 'BREWMDM_BUILD_VARIANT="$scratch_variant" /usr/bin/swift package --package-path "$scratch_package_root" \' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc '    --package-path "$scratch_package_root" \' "$package_skeleton")" -eq 2 || fail
test "$(grep -Fxc '    --scratch-path "$scratch_build_root" \' "$package_skeleton")" -eq 1 || fail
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
# of the lockfile the scratch build consumes -- the copy under
# $scratch_package_root, never $repo_root/Package.resolved -- read through the
# shared reader that tolerates the mirror-rewritten `agent-core-<revision>`
# identity. Resolve the checkout rather than assuming a bare path that SwiftPM
# stops producing under a mirror (release run 32655446203).
test "$(grep -Fxc 'agent_core_revision=$("$repo_root/Scripts/protocol-pinned-revision.sh" "$scratch_package_root/Package.resolved" agent-core)' "$package_skeleton")" -eq 1 || fail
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
# The packaging gate checks the compiled branch of both daemons it builds, so CI builds neither again.
for compiled in '"$release_artifacts/brewmdmd" production' '"$test_release_artifacts/brewmdmd" test'; do
  test "$(grep -Fxc "\"\$repo_root/Scripts/check-build-variant-consistency.sh\" \"\$repo_root/Package.swift\" $compiled" "$package_skeleton")" -eq 1 || fail
done
# The scratch build reuses the default build's clones, so a network fault cannot fail it.
test "$(grep -Fxc 'scratch_build_root="$temporary_root/other-variant-build"' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc '/bin/cp -R "$repo_root/.build/repositories" "$scratch_build_root/"' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fc -- '--scratch-path "$scratch_build_root" --skip-update -c release' "$package_skeleton")" -eq 2 || fail
if printf '%s\n' "$packaging_section" | grep -F 'BREWMDM_AGENT_CORE_ROOT=' >/dev/null; then fail; fi
test "$(printf '%s\n' "$packaging_section" | grep -Fc 'BREWMDM_PROTOCOL_ROOT=')" -eq 1 || fail
test "$(grep -Fxc "        run: BREWMDM_PROTOCOL_ROOT=\"\$GITHUB_WORKSPACE/.private-dependencies/protocol-$revision\" just packaging-check" "$workflow")" -eq 1 || fail

if grep -F 'go install ' "$workflow" >/dev/null; then fail; fi
if grep -Eq "$forbidden_pattern" "$workflow"; then fail; fi

echo 'private dependency CI policy passed'
