#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)

test -s "$repo_root/LICENSE"
test -s "$repo_root/NOTICE"
test -s "$repo_root/CONTRIBUTING.md"
test -s "$repo_root/SECURITY.md"
grep -Fq 'Apache License' "$repo_root/LICENSE"
grep -Fq 'Version 2.0, January 2004' "$repo_root/LICENSE"
grep -Fq 'c4671993c99d75dbce4402a9beb8ce479d5a5f9c' "$repo_root/NOTICE"
grep -Fq 'Certificate of Origin 1.1' "$repo_root/CONTRIBUTING.md"

echo 'licence and notice policy passed'
