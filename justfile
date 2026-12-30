set shell := ["bash", "-euo", "pipefail", "-c"]

# SwiftLint whole-tree violation ceiling. A regression baseline, not a target:
# lower it as the backlog is paid down, never raise it. Enforced inline in
# .github/workflows/ci.yml before this justfile existed.
swiftlint_baseline := "232"

# show the task surface
default:
    @just --list

# install the pre-push hook, resolve SwiftPM dependencies and name any dev tool the gate needs
setup:
    @if git rev-parse --git-dir >/dev/null 2>&1; then git config core.hooksPath .githooks; fi
    # Include the canonical URL in SwiftPM's reverse mirror lookup when it writes the lockfile.
    swift package config set-mirror --original https://github.com/m7kni/brewmdm-protocol.git --mirror https://github.com/m7kni/brewmdm-protocol.git
    swift package config set-mirror --original https://github.com/brewmdm/protocol.git --mirror https://github.com/m7kni/brewmdm-protocol.git
    swift package resolve
    @command -v swiftlint >/dev/null || echo 'missing swiftlint: brew install swiftlint' >&2
    @command -v actionlint >/dev/null || echo 'missing actionlint: brew install actionlint' >&2
    @command -v rg >/dev/null || echo 'missing ripgrep: brew install ripgrep' >&2
    @command -v jq >/dev/null || echo 'missing jq: brew install jq' >&2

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

# enforce the SwiftLint strict ratchet and whole-tree violation baseline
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
    Scripts/check-swiftlint-report.py "$report" '{{ swiftlint_baseline }}'

# enforce SwiftLint strict rules on changed Swift lines (uses Docker on Linux when swiftlint is absent)
[group('check')]
[no-exit-message]
[script('bash')]
lint-changed base="":
    set -euo pipefail
    repo_root=$(pwd -P)
    base_ref={{ quote(base) }}
    if [ -z "$base_ref" ]; then
        if [ -n "${GITHUB_BASE_REF:-}" ]; then
            base_ref="origin/$GITHUB_BASE_REF"
        elif git rev-parse --verify --quiet 'refs/remotes/origin/main^{commit}' >/dev/null; then
            base_ref=origin/main
        elif git rev-parse --verify --quiet 'refs/heads/main^{commit}' >/dev/null; then
            base_ref=main
        else
            base_ref=HEAD
        fi
    fi
    case "$base_ref" in
        -*)
            echo "invalid diff base: $base_ref" >&2
            exit 1
            ;;
    esac
    git rev-parse --verify --quiet --end-of-options "${base_ref}^{commit}" >/dev/null
    merge_base=$(git merge-base "$base_ref" HEAD)
    files=()
    add_file() {
        local candidate=$1 existing
        if [ "${#files[@]}" -gt 0 ]; then
            for existing in "${files[@]}"; do
                if [ "$existing" = "$candidate" ]; then
                    return 0
                fi
            done
        fi
        files+=("$candidate")
    }
    while IFS= read -r -d '' path; do
        add_file "$path"
    done < <(
        git diff --name-only --no-renames --diff-filter=d -z "$merge_base" -- 'Sources/*.swift' 'Tests/*.swift'
        git ls-files --others --exclude-standard -z -- 'Sources/*.swift' 'Tests/*.swift'
    )
    if [ "${#files[@]}" -eq 0 ]; then
        echo 'no changed Swift files under Sources/ or Tests/'
        exit 0
    fi
    report=$(mktemp "${TMPDIR:-/tmp}/brewmdm-swiftlint-changed.XXXXXX")
    trap 'rm -f -- "$report"' EXIT
    set +e
    if command -v swiftlint >/dev/null 2>&1; then
        swiftlint lint --config .swiftlint.yml --no-cache --quiet --reporter json "${files[@]}" > "$report"
        swiftlint_status=$?
    elif command -v docker >/dev/null 2>&1; then
        swiftlint_image=${SWIFTLINT_DOCKER_IMAGE:-ghcr.io/realm/swiftlint:latest}
        if ! docker image inspect "$swiftlint_image" >/dev/null 2>&1; then
            docker pull "$swiftlint_image" >&2
        fi
        docker run --pull=never --rm \
            -v "$repo_root:$repo_root:ro" \
            -w "$repo_root" \
            "$swiftlint_image" \
            lint --config .swiftlint.yml --no-cache --quiet --reporter json "${files[@]}" > "$report"
        swiftlint_status=$?
    else
        echo 'missing swiftlint (and docker fallback for ghcr.io/realm/swiftlint)' >&2
        exit 1
    fi
    set -e
    test "$swiftlint_status" -eq 0 || test "$swiftlint_status" -eq 2
    Scripts/check-swiftlint-report.py "$report" '{{ swiftlint_baseline }}' --repo-root "$repo_root" --base="$base_ref"

# lint every GitHub Actions workflow
[group('check')]
[no-exit-message]
lint-workflows:
    {{ require('actionlint') }} .github/workflows/*.yml

# sweep the lines this branch adds for identifiers that must not be published
[group('check')]
privacy base="" head="":
    python3 .github/privacy/sweep {{ if base == "" { "" } else { "--base " + quote(base) } }} {{ if head == "" { "" } else { "--head " + quote(head) } }}

# shared so the macOS gate runs the release policy suite once
[private]
policy-release:
    Scripts/check-release-workflow-policy.test.sh

# run the platform-portable policy checkers and their mutation suites
[group('check')]
policy: policy-release
    Scripts/check-ci-policy.test.sh
    Scripts/signing-trust.test.sh
    Scripts/check-containment-composition.test.sh
    Scripts/check-preauthorisation-composition.test.sh
    Scripts/check-tap-trust-composition.test.sh
    Scripts/check-unchecked-sendable.test.sh
    Scripts/check-swiftlint-report.test.sh
    Scripts/check-license.sh

# run the policy checkers that need macOS tools (plutil, xcrun, codesign)
[group('check')]
policy-macos: policy-release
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

# the portable legs of the gate, with no Swift build and no macOS tool; run by hand (takes minutes)
[group('check')]
check-fast: fmt-check lint-workflows policy uninstall-check

# remove the SwiftPM build directory, reproduced by `just build`
[group('build')]
clean:
    rm -rf .build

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
