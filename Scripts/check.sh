#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$repo_root"

Scripts/check-package-policy.test.sh
Scripts/check-ci-policy.test.sh
Scripts/check-license.sh
swift test --no-parallel
swift build -c release
git diff --check

echo 'complete repository gate passed'
