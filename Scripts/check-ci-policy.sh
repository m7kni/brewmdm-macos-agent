#!/bin/sh
set -eu

fail() {
  echo 'private dependency CI policy failed' >&2
  exit 1
}

test "$#" -eq 1 || fail
workflow=$1
test -f "$workflow" || fail

revision='a00423ea42bdc776b1bb02bf8224f40987fb9d5f'
cache_action='actions/cache@5a3ec84eff668545956fd18022155c47e93e2684'
swiftpm_test_cache_key="          key: swiftpm-v1-\${{ runner.os }}-\${{ runner.arch }}-test-\${{ hashFiles('Package.swift', 'Package.resolved') }}"
swiftpm_release_cache_key="          key: swiftpm-v1-\${{ runner.os }}-\${{ runner.arch }}-release-\${{ hashFiles('Package.swift', 'Package.resolved') }}"

test "$(grep -Ec '^[[:space:]]*permissions:' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '  contents: read' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '  pull_request:' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '    runs-on: macos-26' "$workflow")" -eq 6 || fail
test "$(grep -Fc 'uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1' "$workflow")" -eq 8 || fail
test "$(grep -Fc "uses: $cache_action" "$workflow")" -eq 2 || fail
test "$(grep -Fc 'uses:' "$workflow")" -eq 10 || fail
test "$(grep -Fxc '          repository: brewmdm/protocol' "$workflow")" -eq 2 || fail
test "$(grep -Fxc "          ref: $revision" "$workflow")" -eq 2 || fail
test "$(grep -Fxc '          path: .private-dependencies/protocol' "$workflow")" -eq 2 || fail
test "$(grep -Fxc '          ssh-key: ${{ secrets.BREWMDM_PROTOCOL_DEPLOY_KEY }}' "$workflow")" -eq 2 || fail
test "$(grep -Fxc '          ssh-strict: true' "$workflow")" -eq 2 || fail
test "$(grep -Fo '${{ secrets.' "$workflow" | wc -l | tr -d ' ')" -eq 2 || fail
test "$(grep -Fxc '          persist-credentials: false' "$workflow")" -eq 8 || fail
test "$(grep -Fxc "            '$revision'" "$workflow")" -eq 2 || fail
test "$(grep -Fxc "            --original 'https://github.com/brewmdm/protocol.git' \\" "$workflow")" -eq 2 || fail
test "$(grep -Fxc '            --mirror "file://$GITHUB_WORKSPACE/.private-dependencies/protocol"' "$workflow")" -eq 2 || fail
test "$(grep -Fxc '          test "$(uname -m)" = arm64' "$workflow")" -eq 2 || fail
test "$(grep -Fxc '          path: .build' "$workflow")" -eq 2 || fail
test "$(grep -Fxc "$swiftpm_test_cache_key" "$workflow")" -eq 1 || fail
test "$(grep -Fxc "$swiftpm_release_cache_key" "$workflow")" -eq 1 || fail
test "$(grep -Fxc "          printf '%s  %s\\n' 'aba9ced2dee8d27fecca3dc7feb1a7f9a52caefa1eb46f3271ea66b6e0e6953f' \\" "$workflow")" -eq 1 || fail
test "$(grep -Fxc '            "$actionlint_archive" | shasum -a 256 --check' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '          "$RUNNER_TEMP/actionlint/actionlint" .github/workflows/*.yml' "$workflow")" -eq 1 || fail

if grep -Eq 'macos-26-(arm64|intel)|pull_request_target:|workflow_run:|[[:space:]]token:|ssh-strict:[[:space:]]*false|persist-credentials:[[:space:]]*true|^[[:space:]]+[A-Za-z0-9_-]+:[[:space:]]+write$|^[[:space:]]*permissions:[[:space:]]*(write-all|read-all)' "$workflow"; then fail; fi

echo 'private dependency CI policy passed'
