#!/bin/sh
set -eu

# Ratcheted ceiling for `@unchecked Sendable` annotations across Sources and Tests.
# Lower this ceiling as usages are burned down to actor/value/Mutex isolation; never raise it.
ceiling=228

fail() {
    echo "unchecked Sendable ceiling policy failed: $1" >&2
    exit 1
}

if [ "$#" -eq 0 ]; then
    repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
    set -- "$repo_root/Sources" "$repo_root/Tests"
fi

count=$(python3 - "$@" <<'PY'
import pathlib
import re
import sys

pattern = re.compile(r"@unchecked\s+Sendable\b")
total = 0
for raw_path in sys.argv[1:]:
    path = pathlib.Path(raw_path)
    if path.is_file():
        if path.suffix == ".swift":
            total += len(pattern.findall(path.read_text(encoding="utf-8")))
    elif path.is_dir():
        for swift_file in sorted(path.rglob("*.swift")):
            total += len(pattern.findall(swift_file.read_text(encoding="utf-8")))
    else:
        raise SystemExit(f"missing path: {raw_path}")
print(total)
PY
) || fail 'unable to count @unchecked Sendable usages'

test "$count" -le "$ceiling" || fail "$count usages exceed ceiling $ceiling"
echo "unchecked Sendable ceiling policy passed ($count/$ceiling)"
