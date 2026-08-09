#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$repo_root"

Scripts/check-package-policy.test.sh
Scripts/check-endpoint-update-authority-policy.test.sh
Scripts/check-ci-policy.test.sh
Scripts/check-release-workflow-policy.test.sh
Scripts/check-containment-composition.test.sh
Scripts/check-license.sh
Installer/test-brewmdm-uninstall.sh
Installer/test-service-bootstrap.sh
swift test --no-parallel
swift build -c release
Packaging/test-package-skeleton.sh
Packaging/test-release-metadata.sh
Packaging/test-endpoint-update-manifest.sh
git diff --check

echo 'complete repository gate passed'
