#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
checker="$repo_root/Scripts/check-swiftlint-report.py"
temporary_root=$(mktemp -d "${TMPDIR:-/tmp}/brewmdm-swiftlint-report.XXXXXX")
trap 'rm -rf -- "$temporary_root"' EXIT HUP INT TERM

cat > "$temporary_root/report.json" <<EOF
[
  {
    "file": "$repo_root/Sources/Example.swift",
    "line": 2000,
    "severity": "Error",
    "rule_id": "file_length",
    "reason": "File should contain 1900 lines or less"
  }
]
EOF

cat > "$temporary_root/unchanged.diff" <<'EOF'
diff --git a/Sources/Example.swift b/Sources/Example.swift
--- a/Sources/Example.swift
+++ b/Sources/Example.swift
@@ -10,0 +11,2 @@
+let ok = 1
+let alsoOk = 2
EOF

"$checker" "$temporary_root/report.json" 234 --repo-root "$repo_root" --diff-file "$temporary_root/unchanged.diff"

cat > "$temporary_root/changed-violation.diff" <<'EOF'
diff --git a/Sources/Example.swift b/Sources/Example.swift
--- a/Sources/Example.swift
+++ b/Sources/Example.swift
@@ -1999,0 +2000,1 @@
+let regressed = 1
EOF

if "$checker" "$temporary_root/report.json" 234 --repo-root "$repo_root" --diff-file "$temporary_root/changed-violation.diff" \
    > "$temporary_root/stdout" 2> "$temporary_root/stderr"; then
    echo 'swiftlint report checker accepted violation on changed line below baseline' >&2
    exit 1
fi
test ! -s "$temporary_root/stdout"
grep -Fq 'SwiftLint strict violation on changed line: Sources/Example.swift:2000: Error: file_length:' "$temporary_root/stderr"

if "$checker" "$temporary_root/report.json" 0 --repo-root "$repo_root" --diff-file "$temporary_root/unchanged.diff" \
    > "$temporary_root/stdout" 2> "$temporary_root/stderr"; then
    echo 'swiftlint report checker accepted report above baseline' >&2
    exit 1
fi
test ! -s "$temporary_root/stdout"
grep -Fq 'SwiftLint violations 1 exceed baseline 0' "$temporary_root/stderr"

echo 'swiftlint report policy tests passed'
