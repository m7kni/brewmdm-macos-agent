#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)

test -s "$repo_root/LICENSE"
test -s "$repo_root/NOTICE"
test -s "$repo_root/CONTRIBUTING.md"
test -s "$repo_root/SECURITY.md"
grep -Fq 'Apache License' "$repo_root/LICENSE"
grep -Fq 'Version 2.0, January 2004' "$repo_root/LICENSE"
grep -Fq '0adf91c458576ca7e5b7235ca375145636ba839f' "$repo_root/NOTICE"
grep -Fq 'Certificate of Origin 1.1' "$repo_root/CONTRIBUTING.md"

echo 'licence and notice policy passed'
