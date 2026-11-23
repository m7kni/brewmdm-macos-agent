#!/bin/sh
set -eu

CDPATH=
export CDPATH
repo_root=$(cd -- "$(dirname -- "$0")/.." && pwd)
reclaimer="$repo_root/Scripts/reclaim-ci-disk.sh"
temporary_root=$(mktemp -d "${TMPDIR:-/tmp}/brewmdm-reclaim-ci-disk.XXXXXX")
case "$temporary_root" in
    "${TMPDIR:-/tmp}"/brewmdm-reclaim-ci-disk.*) ;;
    *) echo 'unexpected temporary path' >&2; exit 1 ;;
esac
trap 'rm -rf -- "$temporary_root"' EXIT HUP INT TERM

fixture_home="$temporary_root/home"
fixture_workspace="$temporary_root/workspace"
mkdir -p \
    "$fixture_home/.brewmdm-swiftpm/trusted-main/gfmbpvm-3" \
    "$fixture_home/.brewmdm-swiftpm/isolated-previous-run/gfmbpvm-3" \
    "$fixture_home/.brewmdm-swiftpm/trusted-main/gfmbpvm-4" \
    "$fixture_home/.brewmdm-swiftpm/unrecognized/gfmbpvm-3" \
    "$fixture_workspace"
touch \
    "$fixture_home/.brewmdm-swiftpm/trusted-main/gfmbpvm-3/product" \
    "$fixture_home/.brewmdm-swiftpm/isolated-previous-run/gfmbpvm-3/product" \
    "$fixture_home/.brewmdm-swiftpm/trusted-main/gfmbpvm-4/product" \
    "$fixture_home/.brewmdm-swiftpm/unrecognized/gfmbpvm-3/product"

success_output="$temporary_root/success.output"
HOME="$fixture_home" \
GITHUB_WORKSPACE="$fixture_workspace" \
RUNNER_NAME='gfmbpvm-3-123456' \
    "$reclaimer" >"$success_output"

test ! -e "$fixture_home/.brewmdm-swiftpm/trusted-main/gfmbpvm-3"
test ! -e "$fixture_home/.brewmdm-swiftpm/isolated-previous-run/gfmbpvm-3"
test -e "$fixture_home/.brewmdm-swiftpm/trusted-main/gfmbpvm-4/product"
test -e "$fixture_home/.brewmdm-swiftpm/unrecognized/gfmbpvm-3/product"
test "$(grep -Fc 'ci_disk stage=before ' "$success_output")" -eq 1
test "$(grep -Fc 'ci_disk stage=after ' "$success_output")" -eq 1
test "$(grep -Fc 'ci_disk_capacity: sufficient free space' "$success_output")" -eq 1
test "$(grep -Fc 'action=remove' "$success_output")" -eq 2
test "$(grep -Fc 'reason=unrecognized-namespace' "$success_output")" -eq 1

failure_home="$temporary_root/failure-home"
failure_workspace="$temporary_root/failure-workspace"
mkdir -p "$failure_home/.brewmdm-swiftpm/trusted-main/gfmbpvm-3" "$failure_workspace"
failure_stdout="$temporary_root/failure.stdout"
failure_stderr="$temporary_root/failure.stderr"
set +e
BREWMDM_CI_MINIMUM_FREE_KIB=9999999999 \
HOME="$failure_home" \
GITHUB_WORKSPACE="$failure_workspace" \
RUNNER_NAME='gfmbpvm-3-123456' \
    "$reclaimer" >"$failure_stdout" 2>"$failure_stderr"
failure_status=$?
set -e
test "$failure_status" -ne 0
test "$(grep -Fc 'ci_disk stage=before ' "$failure_stdout")" -eq 1
test "$(grep -Fc 'ci_disk stage=after ' "$failure_stdout")" -eq 1
test "$(grep -Fc 'ci_disk_capacity: insufficient free space' "$failure_stderr")" -eq 1

# A Zoomies runner's name ends in a random token rather than digits. It still
# names one stable slot, and only that slot's scratch may be reclaimed.
zoomies_home="$temporary_root/zoomies-home"
mkdir -p \
    "$zoomies_home/.brewmdm-swiftpm/trusted-main/zoomies-macos-arm64-host" \
    "$zoomies_home/.brewmdm-swiftpm/trusted-main/gfmbpvm-4"
HOME="$zoomies_home" \
GITHUB_WORKSPACE="$fixture_workspace" \
RUNNER_NAME='zoomies-macos-arm64-host-a3f9qz2m' \
    "$reclaimer" >"$temporary_root/zoomies.output"
test ! -e "$zoomies_home/.brewmdm-swiftpm/trusted-main/zoomies-macos-arm64-host"
test -e "$zoomies_home/.brewmdm-swiftpm/trusted-main/gfmbpvm-4"

# Accepting that form must not accept any other name without a numeric tail.
set +e
HOME="$zoomies_home" \
GITHUB_WORKSPACE="$fixture_workspace" \
RUNNER_NAME='other-runner-a3f9qz2m' \
    "$reclaimer" >"$temporary_root/other.stdout" 2>"$temporary_root/other.stderr"
other_status=$?
set -e
test "$other_status" -ne 0
test "$(grep -Fc 'does not identify a stable slot' "$temporary_root/other.stderr")" -eq 1

echo 'CI disk reclamation tests passed'
