#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$repo_root"

# The packaging checks read protocol schema straight from the pinned checkout,
# whose path depends on how the dependency was supplied. Resolve it once here so
# the release workflow, which runs this gate with no environment of its own,
# reaches the same checkout that ci.yml passes explicitly.
if [ -z "${BREWMDM_PROTOCOL_ROOT:-}" ]; then
    BREWMDM_PROTOCOL_ROOT=$(Scripts/resolve-protocol-root.sh)
    export BREWMDM_PROTOCOL_ROOT
fi

Scripts/check-package-policy.test.sh
Scripts/check-build-variant-consistency.test.sh
Scripts/check-endpoint-update-authority-policy.test.sh
Scripts/check-ci-policy.test.sh
Scripts/check-release-workflow-policy.test.sh
Scripts/resolve-protocol-root.test.sh
Scripts/resolve-agent-core-root.test.sh
Scripts/normalize-endpoint-update-window.test.sh
Scripts/check-containment-composition.test.sh
Packaging/test-timestamped-signing.sh
Scripts/check-license.sh
Packaging/test-package-skeleton-protocol-root.test.sh
Packaging/test-package-skeleton-agent-core-root.test.sh
Scripts/test-brew-command-path-shim.sh
Installer/test-brewmdm-uninstall.sh
Installer/test-service-bootstrap.sh
Scripts/run-swift-test-with-progress.sh swift test --no-parallel
swift build -c release
# Against the built article, not the manifest: the compiled binary is the only
# thing that knows which variant branch it actually took (macos-agent#47, #48).
Scripts/check-build-variant-consistency.sh Package.swift \
    .build/release/brewmdmd "${BREWMDM_BUILD_VARIANT:-production}"
Packaging/test-package-skeleton.sh
Packaging/test-release-metadata.sh
Packaging/test-endpoint-update-manifest.sh
git diff --check

echo 'complete repository gate passed'
