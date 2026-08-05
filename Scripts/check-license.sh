#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)

test -s "$repo_root/LICENSE"
test -s "$repo_root/NOTICE"
test -s "$repo_root/CONTRIBUTING.md"
test -s "$repo_root/SECURITY.md"
grep -Fq 'Apache License' "$repo_root/LICENSE"
grep -Fq 'Version 2.0, January 2004' "$repo_root/LICENSE"
grep -Fq 'a69139ccbbb0429eb733a404ef6bb46fab48825c' "$repo_root/NOTICE"
grep -Fq 'Certificate of Origin 1.1' "$repo_root/CONTRIBUTING.md"

echo 'licence and notice policy passed'
