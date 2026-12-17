#!/usr/bin/env bash
# Hosted macOS only. Run from the repository with the held CI base, held head,
# and import-fix head already available. Writes only scratch files, not the checkout.
set -euo pipefail
if [ "$#" -ne 3 ]; then
    echo "usage: bash $0 <ci-diff-base> <held-sha> <candidate-sha>" >&2
    exit 64
fi
base=$(git rev-parse --verify --end-of-options "$1^{commit}")
held=$(git rev-parse --verify --end-of-options "$2^{commit}")
candidate=$(git rev-parse --verify --end-of-options "$3^{commit}")
root=$(mktemp -d "${TMPDIR:-/tmp}/brewmdm-d65-lint.XXXXXX")
trap 'rm -rf -- "$root"' EXIT

swiftlint version
scan() {
    local label=$1 ref=$2 status=0
    mkdir -- "$root/$label"
    git archive "$ref" -- .swiftlint.yml Sources Tests | tar -xf - -C "$root/$label"
    (cd "$root/$label" && swiftlint lint --config .swiftlint.yml --no-cache --quiet --reporter json Sources Tests) \
        > "$root/$label.json" || status=$?
    test "$status" -eq 0 || test "$status" -eq 2
}
scan base "$base"
scan held "$held"
scan candidate "$candidate"

python3 - "$root" "$base" "$held" "$candidate" <<'PY'
from collections import Counter
import json
from pathlib import Path
import runpy
import subprocess
import sys

root = Path(sys.argv[1])
base, held, candidate = sys.argv[2:]
parse_diff = runpy.run_path("Scripts/check-swiftlint-report.py")["parse_unified_diff"]


def rows(label):
    tree = (root / label).resolve()
    report = json.loads((root / f"{label}.json").read_text())
    for entry in report:
        path = Path(entry.get("file") or "<no file>")
        if path.is_absolute():
            path = path.resolve().relative_to(tree)
        yield (path.as_posix(), entry["rule_id"], entry["severity"], entry.get("line"), entry.get("character"))


baseline = list(rows("base"))
counts = Counter(item[:3] for item in baseline)
print(f"{base} baseline tree: {len(baseline)} violations")
for label, ref in (("held", held), ("candidate", candidate)):
    diagnostics = list(rows(label))
    print(f"{ref} {label}: {len(diagnostics)} violations")
    growth = Counter(item[:3] for item in diagnostics) - counts
    diff = subprocess.check_output(
        ["git", "diff", "-U0", "--no-renames", f"{base}...{ref}", "--", "*.swift"], text=True
    )
    changed = parse_diff(diff)
    for key, count in sorted(growth.items()):
        print(f"count delta +{count}: {' '.join(key)}")
    for file, rule, severity, line, character in diagnostics:
        on_changed_line = line in changed.get(file, ())
        if on_changed_line or (file, rule, severity) in growth:
            match = "changed line" if on_changed_line else "file/rule count increased"
            print(f"{file}:{line}:{character}: {severity}: {rule} [{match}]")
PY
