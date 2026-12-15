#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)

test -s "$repo_root/LICENSE"
test -s "$repo_root/NOTICE"
test -s "$repo_root/CONTRIBUTING.md"
test -s "$repo_root/SECURITY.md"
grep -Fq 'Apache License' "$repo_root/LICENSE"
grep -Fq 'Version 2.0, January 2004' "$repo_root/LICENSE"
# NOTICE names the protocol revision the package actually pins, so a repin cannot leave it behind.
protocol_revision=$(sed -n 's/^let protocolRevision = "\([0-9a-f]\{40\}\)"$/\1/p' "$repo_root/Package.swift")
test -n "$protocol_revision"
grep -Fq "$protocol_revision" "$repo_root/NOTICE"
grep -Fq 'Certificate of Origin 1.1' "$repo_root/CONTRIBUTING.md"

echo 'licence and notice policy passed'
