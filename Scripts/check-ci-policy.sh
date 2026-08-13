#!/bin/sh
set -eu

fail() {
  echo 'private dependency CI policy failed' >&2
  exit 1
}

test "$#" -eq 1 || fail
workflow=$1
test -f "$workflow" || fail

revision='55cc5ba63d28f05f9e8530805d9aea2ad6506a26'
cache_action='actions/cache@5a3ec84eff668545956fd18022155c47e93e2684'
swiftpm_test_cache_key="          key: swiftpm-v3-\${{ runner.os }}-\${{ runner.arch }}-\${{ steps.build-cache-slot.outputs.name }}-test-\${{ matrix.variant }}-\${{ hashFiles('Package.swift', 'Package.resolved') }}-run-\${{ github.run_id }}-\${{ github.run_attempt }}"
swiftpm_test_cache_restore_key="            swiftpm-v3-\${{ runner.os }}-\${{ runner.arch }}-\${{ steps.build-cache-slot.outputs.name }}-test-\${{ matrix.variant }}-\${{ hashFiles('Package.swift', 'Package.resolved') }}-"
package_skeleton=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)/Packaging/test-package-skeleton.sh

test "$(grep -Ec '^[[:space:]]*permissions:' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '  contents: read' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '  pull_request:' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '    name: Swift tests (${{ matrix.variant }})' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '      fail-fast: false' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '        variant: [production, test]' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '      BREWMDM_BUILD_VARIANT: ${{ matrix.variant }}' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '        run: swift test --disable-dependency-cache --no-parallel' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '    runs-on: macos-mbp14' "$workflow")" -eq 3 || fail
test "$(grep -Fxc '    runs-on: arc-arm64' "$workflow")" -eq 3 || fail
test "$(sed -n '/^  policy:/,/^  installer:/p' "$workflow" | grep -Fxc '    runs-on: arc-arm64')" -eq 1 || fail
test "$(sed -n '/^  installer:/,/^  installer-uninstall:/p' "$workflow" | grep -Fxc '    runs-on: macos-mbp14')" -eq 1 || fail
test "$(sed -n '/^  installer-uninstall:/,/^  packaging:/p' "$workflow" | grep -Fxc '    runs-on: arc-arm64')" -eq 1 || fail
test "$(sed -n '/^  packaging:/,/^  swift-test:/p' "$workflow" | grep -Fxc '    timeout-minutes: 10')" -eq 1 || fail
test "$(grep -Fc 'uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1' "$workflow")" -eq 8 || fail
test "$(grep -Fc "uses: $cache_action" "$workflow")" -eq 1 || fail
test "$(grep -Fc 'uses:' "$workflow")" -eq 9 || fail
test "$(grep -Fxc '          repository: brewmdm/protocol' "$workflow")" -eq 2 || fail
test "$(grep -Fxc "          ref: $revision" "$workflow")" -eq 2 || fail
test "$(grep -Fxc '          fetch-depth: 0' "$workflow")" -eq 2 || fail
test "$(grep -Fxc "          path: .private-dependencies/protocol-$revision" "$workflow")" -eq 2 || fail
test "$(grep -Fxc '          ssh-key: ${{ secrets.BREWMDM_PROTOCOL_DEPLOY_KEY }}' "$workflow")" -eq 2 || fail
test "$(grep -Fxc '          ssh-strict: true' "$workflow")" -eq 2 || fail
test "$(grep -Fo '${{ secrets.' "$workflow" | wc -l | tr -d ' ')" -eq 2 || fail
test "$(grep -Fxc '          persist-credentials: false' "$workflow")" -eq 8 || fail
test "$(grep -Fxc "            '$revision'" "$workflow")" -eq 2 || fail
test "$(grep -Fxc "            --original 'https://github.com/brewmdm/protocol.git' \\" "$workflow")" -eq 2 || fail
test "$(grep -Fxc "            --mirror \"file://\$GITHUB_WORKSPACE/.private-dependencies/protocol-$revision\"" "$workflow")" -eq 2 || fail
test "$(grep -Fxc '          test "$(uname -m)" = arm64' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '          path: .build' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '      - name: Resolve stable build-cache slot' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '        id: build-cache-slot' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '          cache_slot=${RUNNER_NAME%-*}' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '            "$cache_slot"-[0-9]*) ;;' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '          printf '\''name=%s\n'\'' "$cache_slot" >> "$GITHUB_OUTPUT"' "$workflow")" -eq 1 || fail
test "$(grep -Fxc "$swiftpm_test_cache_key" "$workflow")" -eq 1 || fail
test "$(grep -Fxc '          restore-keys: |' "$workflow")" -eq 1 || fail
test "$(grep -Fxc "$swiftpm_test_cache_restore_key" "$workflow")" -eq 1 || fail
test "$(grep -Fxc "          printf '%s  %s\\n' '325e971b6ba9bfa504672e29be93c24981eeb1c07576d730e9f7c8805afff0c6' \\" "$workflow")" -eq 1 || fail
test "$(grep -Fxc '            "$actionlint_archive" | shasum -a 256 --check' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '          "$RUNNER_TEMP/actionlint/actionlint" .github/workflows/*.yml' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '          test -x /bin/mkdir' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '          test -x /usr/bin/touch' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '          test -x /usr/bin/sed' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '          test -x /bin/chmod' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '          test -x /bin/sh' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '          Installer/test-brewmdm-uninstall.sh' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '          Installer/test-service-bootstrap.sh' "$workflow")" -eq 1 || fail
test "$(grep -Fxc '          Scripts/check-package-policy.test.sh' "$workflow")" -eq 1 || fail
test "$(sed -n '/^  installer:/,/^  installer-uninstall:/p' "$workflow" | grep -Fxc '          Scripts/check-package-policy.test.sh')" -eq 1 || fail

test "$(grep -Fxc 'BREWMDM_BUILD_VARIANT=production /usr/bin/swift build --disable-dependency-cache -c release' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc 'release_artifacts=$(BREWMDM_BUILD_VARIANT=production /usr/bin/swift build --disable-dependency-cache -c release --show-bin-path | /usr/bin/tail -n 1)' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc 'protocol_dependency_graph="$temporary_root/protocol-dependency-graph.json"' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc 'BREWMDM_BUILD_VARIANT=production /usr/bin/swift package show-dependencies --format json > "$protocol_dependency_graph"' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc 'protocol_checkouts_root=$(CDPATH= cd -- "$repo_root/.build/checkouts" && pwd -P)' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc 'protocol_revision=$(/usr/bin/plutil -extract pins.0.state.revision raw -o - "$repo_root/Package.resolved")' "$package_skeleton")" -eq 1 || fail
test "$(grep -Fxc 'if [ "$(git -C "$protocol_checkout" rev-parse HEAD)" != "$protocol_revision" ]; then' "$package_skeleton")" -eq 1 || fail
if grep -F '.build/checkouts/protocol/schema/homebrew-containment-runtime-limits.v1.json' "$package_skeleton" >/dev/null; then fail; fi
test "$(grep -Fxc "          BREWMDM_PROTOCOL_ROOT=\"\$GITHUB_WORKSPACE/.private-dependencies/protocol-$revision\" Packaging/test-release-metadata.sh" "$workflow")" -eq 1 || fail

if grep -Eq 'macos-26-(arm64|intel)|runs-on:[[:space:]]*(ubuntu-|windows-|macos-([0-9]|latest))|pull_request_target:|workflow_run:|[[:space:]]token:|ssh-strict:[[:space:]]*false|persist-credentials:[[:space:]]*true|^[[:space:]]+[A-Za-z0-9_-]+:[[:space:]]+write$|^[[:space:]]*permissions:[[:space:]]*(write-all|read-all)' "$workflow"; then fail; fi

echo 'private dependency CI policy passed'
