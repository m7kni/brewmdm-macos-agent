#!/bin/sh
set -eu

fail() {
  echo 'private dependency CI policy failed' >&2
  exit 1
}

test "$#" -eq 1 || fail
workflow=$1
test -f "$workflow" || fail

revision='b943d86c7dcf477c608248471c3415e30b4c3e1e'

test "$(grep -Ec '^[[:space:]]*permissions:' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '  contents: read' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '  pull_request:' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '    runs-on: macos-26' "$workflow")" -eq 3 || fail
test "$(grep -Fc 'uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1' "$workflow")" -eq 5 || fail
test "$(grep -Fc 'uses:' "$workflow")" -eq 5 || fail
test "$(grep -Fxc '          repository: brewmdm/protocol' "$workflow")" -eq 2 || fail
test "$(grep -Fxc "          ref: $revision" "$workflow")" -eq 2 || fail
test "$(grep -Fxc '          path: .private-dependencies/protocol' "$workflow")" -eq 2 || fail
test "$(grep -Fxc '          ssh-key: ${{ secrets.BREWMDM_PROTOCOL_DEPLOY_KEY }}' "$workflow")" -eq 2 || fail
test "$(grep -Fxc '          ssh-strict: true' "$workflow")" -eq 2 || fail
test "$(grep -Fo '${{ secrets.' "$workflow" | wc -l | tr -d ' ')" -eq 2 || fail
test "$(grep -Fxc '          persist-credentials: false' "$workflow")" -eq 5 || fail
test "$(grep -Fxc "            '$revision'" "$workflow")" -eq 2 || fail
test "$(grep -Fxc "            --original 'https://github.com/brewmdm/protocol.git' \\" "$workflow")" -eq 2 || fail
test "$(grep -Fxc '            --mirror "file://$GITHUB_WORKSPACE/.private-dependencies/protocol"' "$workflow")" -eq 2 || fail
test "$(grep -Fxc '          test "$(uname -m)" = arm64' "$workflow")" -eq 2 || fail
test "$(grep -Fxc "          printf '%s  %s\\n' 'aba9ced2dee8d27fecca3dc7feb1a7f9a52caefa1eb46f3271ea66b6e0e6953f' \\" "$workflow")" -eq 1 || fail
test "$(grep -Fxc '            "$actionlint_archive" | shasum -a 256 --check' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '          "$RUNNER_TEMP/actionlint/actionlint" .github/workflows/*.yml' "$workflow")" -eq 1 || fail

if grep -Eq 'macos-26-(arm64|intel)|pull_request_target:|workflow_run:|[[:space:]]token:|ssh-strict:[[:space:]]*false|persist-credentials:[[:space:]]*true|^[[:space:]]+[A-Za-z0-9_-]+:[[:space:]]+write$|^[[:space:]]*permissions:[[:space:]]*(write-all|read-all)' "$workflow"; then fail; fi

echo 'private dependency CI policy passed'
