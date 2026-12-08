#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
checker="$repo_root/Scripts/check-unchecked-sendable.sh"
temporary_root=$(mktemp -d "${TMPDIR:-/tmp}/brewmdm-unchecked-sendable.XXXXXX")
trap 'rm -rf -- "$temporary_root"' EXIT HUP INT TERM

"$checker" "$repo_root/Sources" "$repo_root/Tests"

cat > "$temporary_root/Probe.swift" <<'EOF'
final class Probe: @unchecked Sendable {}
EOF

if "$checker" "$repo_root/Sources" "$repo_root/Tests" "$temporary_root/Probe.swift" \
    > "$temporary_root/stdout" 2> "$temporary_root/stderr"; then
    echo 'unchecked Sendable ceiling policy unexpectedly accepted probe above ceiling' >&2
    exit 1
fi
test ! -s "$temporary_root/stdout"
grep -Fq 'unchecked Sendable ceiling policy failed:' "$temporary_root/stderr"

echo 'unchecked Sendable ceiling policy tests passed'
