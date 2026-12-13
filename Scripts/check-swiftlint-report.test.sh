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

GITHUB_BASE_REF=missing-base "$checker" "$temporary_root/report.json" 234 --repo-root "$repo_root" --diff-file "$temporary_root/unchanged.diff" \
    > "$temporary_root/stdout" 2> "$temporary_root/stderr"
test ! -s "$temporary_root/stderr"

git_repo="$temporary_root/git-repo"
mkdir -p "$git_repo/Sources"
git -C "$git_repo" init -q
git -C "$git_repo" config user.name test
git -C "$git_repo" config user.email test@example.com
cat > "$git_repo/Sources/Example.swift" <<'EOF'
let line1 = 1
let line2 = 2
let line3 = 3
let line4 = 4
let line5 = 5
let line6 = 6
EOF
git -C "$git_repo" add Sources/Example.swift
git -C "$git_repo" commit -q -m 'base'
base_sha=$(git -C "$git_repo" rev-parse HEAD)

pr_branch=$(git -C "$git_repo" rev-parse --abbrev-ref HEAD)
cat > "$git_repo/Sources/Example.swift" <<'EOF'
let line1 = 1
let line2 = 20
let line3 = 3
let line4 = 4
let line5 = 5
let line6 = 6
EOF
git -C "$git_repo" add Sources/Example.swift
git -C "$git_repo" commit -q -m 'touch line 2'

cat > "$temporary_root/empty-report.json" <<'EOF'
[]
EOF

cat > "$temporary_root/git-report.json" <<EOF
[
  {
    "file": "$git_repo/Sources/Example.swift",
    "line": 5,
    "severity": "Error",
    "rule_id": "file_length",
    "reason": "File should contain 1900 lines or less"
  }
]
EOF

if GITHUB_BASE_REF=main "$checker" "$temporary_root/empty-report.json" 234 --repo-root "$git_repo" \
    > "$temporary_root/stdout" 2> "$temporary_root/stderr"; then
    echo 'swiftlint report checker accepted missing PR base ref' >&2
    exit 1
fi
test ! -s "$temporary_root/stdout"
grep -Fq 'origin/main' "$temporary_root/stderr"

git -C "$git_repo" checkout -q --orphan disconnected
git -C "$git_repo" rm -rf -q .
mkdir -p "$git_repo/Sources"
echo 'let orphan = 1' > "$git_repo/Sources/Orphan.swift"
git -C "$git_repo" add Sources/Orphan.swift
git -C "$git_repo" commit -q -m 'disconnected base'
orphan_sha=$(git -C "$git_repo" rev-parse HEAD)
git -C "$git_repo" update-ref refs/remotes/origin/main "$orphan_sha"
git -C "$git_repo" checkout -q "$pr_branch"
git -C "$git_repo" branch -D -q disconnected

if GITHUB_BASE_REF=main "$checker" "$temporary_root/empty-report.json" 234 --repo-root "$git_repo" \
    > "$temporary_root/stdout" 2> "$temporary_root/stderr"; then
    echo 'swiftlint report checker accepted PR base ref with no merge-base' >&2
    exit 1
fi
test ! -s "$temporary_root/stdout"
grep -Fq 'merge-base' "$temporary_root/stderr"

mkdir -p "$temporary_root/non-git"
if GITHUB_BASE_REF=main "$checker" "$temporary_root/empty-report.json" 234 --repo-root "$temporary_root/non-git" \
    > "$temporary_root/stdout" 2> "$temporary_root/stderr"; then
    echo 'swiftlint report checker accepted non-git directory when GITHUB_BASE_REF is set' >&2
    exit 1
fi
test ! -s "$temporary_root/stdout"
grep -Fq 'not a git worktree' "$temporary_root/stderr"

(unset GITHUB_BASE_REF; "$checker" "$temporary_root/empty-report.json" 234 --repo-root "$temporary_root/non-git") \
    > "$temporary_root/stdout" 2> "$temporary_root/stderr"
grep -Fq 'note: not a git worktree; changed-line strict check skipped' "$temporary_root/stdout"
test ! -s "$temporary_root/stderr"

git -C "$git_repo" update-ref refs/remotes/origin/main "$base_sha"
GITHUB_BASE_REF=main "$checker" "$temporary_root/git-report.json" 234 --repo-root "$git_repo" \
    > "$temporary_root/stdout" 2> "$temporary_root/stderr"
test ! -s "$temporary_root/stderr"

cat > "$git_repo/Sources/Example.swift" <<'EOF'
let line1 = 1
let line2 = 20
let line3 = 3
let line4 = 4
let line5 = 50
let line6 = 6
EOF
git -C "$git_repo" add Sources/Example.swift
git -C "$git_repo" commit -q -m 'touch line 5'

if GITHUB_BASE_REF=main "$checker" "$temporary_root/git-report.json" 234 --repo-root "$git_repo" \
    > "$temporary_root/stdout" 2> "$temporary_root/stderr"; then
    echo 'swiftlint report checker accepted violation on PR diff line' >&2
    exit 1
fi
test ! -s "$temporary_root/stdout"
grep -Fq 'SwiftLint strict violation on changed line: Sources/Example.swift:5: Error: file_length:' "$temporary_root/stderr"

(unset GITHUB_BASE_REF; "$checker" "$temporary_root/git-report.json" 234 --repo-root "$git_repo") \
    > "$temporary_root/stdout" 2> "$temporary_root/stderr"
test ! -s "$temporary_root/stderr"

if (unset GITHUB_BASE_REF; "$checker" "$temporary_root/git-report.json" 234 --repo-root "$git_repo" --base origin/main) \
    > "$temporary_root/stdout" 2> "$temporary_root/stderr"; then
    echo 'swiftlint report checker accepted committed violation with --base origin/main' >&2
    exit 1
fi
test ! -s "$temporary_root/stdout"
grep -Fq 'SwiftLint strict violation on changed line: Sources/Example.swift:5: Error: file_length:' "$temporary_root/stderr"

cat > "$git_repo/Sources/Example.swift" <<'EOF'
let line1 = 1
let line2 = 20
let line3 = 3
let line4 = 4
let line5 = 50
let line6 = 60
EOF
echo 'let untracked = 1' > "$git_repo/Sources/Untracked.swift"
cat > "$temporary_root/branch-and-worktree-report.json" <<EOF
[
  {
    "file": "$git_repo/Sources/Example.swift",
    "line": 6,
    "severity": "Error",
    "rule_id": "identifier_name",
    "reason": "Uncommitted change violation"
  },
  {
    "file": "$git_repo/Sources/Untracked.swift",
    "line": 1,
    "severity": "Error",
    "rule_id": "identifier_name",
    "reason": "Untracked file violation"
  }
]
EOF

if (unset GITHUB_BASE_REF; "$checker" "$temporary_root/branch-and-worktree-report.json" 234 --repo-root "$git_repo" --base origin/main) \
    > "$temporary_root/stdout" 2> "$temporary_root/stderr"; then
    echo 'swiftlint report checker accepted uncommitted and untracked violations with --base origin/main' >&2
    exit 1
fi
test ! -s "$temporary_root/stdout"
grep -Fq 'SwiftLint strict violation on changed line: Sources/Example.swift:6: Error: identifier_name:' "$temporary_root/stderr"
grep -Fq 'SwiftLint strict violation on changed line: Sources/Untracked.swift:1: Error: identifier_name:' "$temporary_root/stderr"

if (unset GITHUB_BASE_REF; "$checker" "$temporary_root/empty-report.json" 234 --repo-root "$git_repo" --base origin/missing) \
    > "$temporary_root/stdout" 2> "$temporary_root/stderr"; then
    echo 'swiftlint report checker accepted missing --base ref' >&2
    exit 1
fi
test ! -s "$temporary_root/stdout"
grep -Fq 'cannot resolve diff base' "$temporary_root/stderr"

if (unset GITHUB_BASE_REF; "$checker" "$temporary_root/empty-report.json" 234 --repo-root "$git_repo" --base -bad) \
    > "$temporary_root/stdout" 2> "$temporary_root/stderr"; then
    echo 'swiftlint report checker accepted option-like --base ref' >&2
    exit 1
fi
test ! -s "$temporary_root/stdout"
grep -Fq 'invalid diff base' "$temporary_root/stderr"

echo 'swiftlint report policy tests passed'
