set shell := ["bash", "-euo", "pipefail", "-c"]

# SwiftLint whole-tree violation ceiling. A regression baseline, not a target:
# lower it as the backlog is paid down, never raise it. Enforced inline in
# .github/workflows/ci.yml before this justfile existed.
swiftlint_baseline := "234"

# show the task surface
default:
    @just --list

# install the pre-push hook, resolve SwiftPM dependencies and name any dev tool the gate needs
setup:
    @if git rev-parse --git-dir >/dev/null 2>&1; then git config core.hooksPath .githooks; fi
    swift package resolve
    @command -v swiftlint >/dev/null || echo 'missing swiftlint: brew install swiftlint' >&2
    @command -v actionlint >/dev/null || echo 'missing actionlint: brew install actionlint' >&2
    @command -v rg >/dev/null || echo 'missing ripgrep: brew install ripgrep' >&2

# format the justfile in place; this repo configures no Swift formatter
[group('check')]
fmt:
    just --fmt
    @echo 'no Swift formatter is configured; SwiftLint runs lint-only against a baseline'

# verify justfile formatting and reject whitespace errors (a pull request is compared with its base branch)
[group('check')]
[no-exit-message]
[script('bash')]
fmt-check:
    set -euo pipefail
    just --fmt --check
    if [ -n "${GITHUB_BASE_REF:-}" ]; then
        git diff --check "origin/$GITHUB_BASE_REF...HEAD"
    else
        git diff --check
    fi

# enforce the SwiftLint whole-tree violation baseline
[group('check')]
[no-exit-message]
[script('bash')]
lint:
    set -euo pipefail
    report=$(mktemp -t brewmdm-swiftlint)
    trap 'rm -f -- "$report"' EXIT
    set +e
    swiftlint lint --config .swiftlint.yml Sources Tests --reporter json > "$report"
    swiftlint_status=$?
    set -e
    test "$swiftlint_status" -eq 0 || test "$swiftlint_status" -eq 2
    violations=$(python3 -c 'import json, sys; print(len(json.load(open(sys.argv[1]))))' "$report")
    if [ "$violations" -gt {{ swiftlint_baseline }} ]; then
        # Only emit bounded rule IDs and checkout-relative source locations, never reporter text.
        python3 - "$report" >&2 2>/dev/null <<'PY' || :
    import json, re, sys
    from pathlib import Path

    root = Path.cwd()
    with open(sys.argv[1]) as report:
        for item in json.load(report):
            if not isinstance(item, dict):
                continue
            rule, file, line = (item.get(key) for key in ("rule_id", "file", "line"))
            if not isinstance(rule, str) or not re.fullmatch(r"[a-z][a-z0-9_]{0,79}", rule):
                continue
            if not isinstance(file, str) or type(line) is not int or not 1 <= line <= 999999:
                continue
            file = file.removeprefix(str(root) + "/")
            if len(file) <= 240 and re.fullmatch(r"(?:Sources|Tests)/(?:[A-Za-z0-9_-]+/)*[A-Za-z0-9_-]+\.swift", file):
                source = root / file
                if source.is_file() and source.resolve() == source:
                    print(f"{rule} {file}:{line}")
    PY
    fi
    test "$violations" -le {{ swiftlint_baseline }}
    printf 'SwiftLint violations: %s (baseline: %s)\n' "$violations" '{{ swiftlint_baseline }}'

# lint every GitHub Actions workflow
[group('check')]
[no-exit-message]
lint-workflows:
    {{ require('actionlint') }} .github/workflows/*.yml

# sweep the lines this branch adds for identifiers that must not be published
[group('check')]
privacy:
    python3 .github/privacy/sweep

# run the platform-portable policy checkers and their mutation suites
[group('check')]
policy:
    Scripts/check-ci-policy.test.sh
    Scripts/reclaim-ci-disk.test.sh
    Scripts/check-release-workflow-policy.test.sh
    Scripts/signing-trust.test.sh
    Scripts/check-containment-composition.test.sh
    Scripts/check-preauthorisation-composition.test.sh
    Scripts/check-license.sh

# run the policy checkers that need macOS tools (plutil, xcrun, codesign)
[group('check')]
policy-macos:
    Scripts/check-package-policy.test.sh
    Scripts/check-build-variant-consistency.test.sh
    Scripts/check-endpoint-update-authority-policy.test.sh
    Scripts/resolve-protocol-root.test.sh
    Scripts/resolve-agent-core-root.test.sh
    Scripts/normalize-endpoint-update-window.test.sh
    Packaging/test-timestamped-signing.sh

# run the brew PATH-shim and launchd service-bootstrap suites
[group('check')]
installer-check:
    Scripts/test-brew-command-path-shim.sh
    Installer/test-preinstall.sh
    Installer/test-service-bootstrap.sh

# prove the uninstaller runs against a bare POSIX tool set
[group('check')]
uninstall-check:
    test -x /bin/mkdir
    test -x /usr/bin/touch
    test -x /usr/bin/sed
    test -x /bin/chmod
    test -x /bin/sh
    Installer/test-brewmdm-uninstall.sh

# run the Swift test suite serially with a liveness heartbeat
[group('check')]
[no-exit-message]
[script('bash')]
test filter="" *swift_test_args:
    set -euo pipefail
    if [ -n '{{ filter }}' ]; then
        Scripts/run-swift-test-with-progress.sh swift test --no-parallel --filter '{{ filter }}' {{ swift_test_args }}
    else
        Scripts/run-swift-test-with-progress.sh swift test --no-parallel {{ swift_test_args }}
    fi

# build the release configuration into .build/release
[group('build')]
build:
    swift build -c release

# compile the intentionally incomplete, non-shipping conformance probe seam
[group('build')]
conformance-probe:
    swift build -c release --target BrewMDMConformanceProbe

# assert the compiled daemon took the expected build-variant branch
[group('check')]
variant-check variant=env('BREWMDM_BUILD_VARIANT', 'production'): build
    Scripts/check-build-variant-consistency.sh Package.swift .build/release/brewmdmd '{{ variant }}'

# run the packaging skeleton, release-metadata and endpoint-update-manifest gates
[group('check')]
[script('bash')]
packaging-check:
    set -euo pipefail
    export BREWMDM_PROTOCOL_ROOT="${BREWMDM_PROTOCOL_ROOT:-$(Scripts/resolve-protocol-root.sh)}"
    Packaging/test-package-skeleton-protocol-root.test.sh
    Packaging/test-package-skeleton-agent-core-root.test.sh
    Packaging/test-package-skeleton.sh
    Packaging/test-release-metadata.sh
    Packaging/test-endpoint-update-manifest.sh

# THE GATE: everything a pull request must pass on macOS
[group('check')]
check: fmt-check lint lint-workflows policy policy-macos installer-check uninstall-check test build variant-check packaging-check

# the fast pre-push tier: the portable legs of the gate, with no Swift build and no macOS tool
[group('check')]
check-fast: fmt-check lint-workflows policy uninstall-check

# remove the SwiftPM build directory, reproduced by `just build`
[group('build')]
clean:
    rm -rf .build

# reclaim named-runner disk before a build (CI runners only; needs RUNNER_NAME)
[group('dev')]
reclaim-disk:
    Scripts/reclaim-ci-disk.sh

# run the signed XPC peer evidence suite against a local identity (long-running)
[group('dev')]
xpc-evidence identity:
    Tests/XPCIntegration/run-signed-peer-evidence.sh '{{ identity }}'

# count committed pins of a dependency revision
[group('dev')]
pin-count revision:
    { rg --hidden -io -F '{{ revision }}' . || true; } | wc -l

# GitHub issues and the m7kni Project; maintainers only (needs the tracker tools and credentials)
[group('tracker')]
[positional-arguments]
tracker *args:
    #!/usr/bin/env bash
    set -euo pipefail
    export TRACKER_REPO=m7kni/brewmdm-macos-agent TRACKER_PROJECT_OWNER=m7kni TRACKER_PROJECT=2
    export TRACKER_ISSUE_IDENTITY=app TRACKER_PROJECT_IDENTITY=user
    exec tracker-with-token "$@"

# print the issue a legacy board id (BMA-0001) became
[group('tracker')]
issue id:
    TRACKER_REPO=m7kni/brewmdm-macos-agent tracker legacy {{ quote(id) }}
