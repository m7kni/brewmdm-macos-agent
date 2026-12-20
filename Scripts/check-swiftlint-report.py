#!/usr/bin/env python3
"""Check a SwiftLint JSON report against the whole-tree baseline and changed Swift lines."""

from __future__ import annotations

import argparse
import json
import os
import pathlib
import re
import subprocess
import sys

HUNK_HEADER = re.compile(r"^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@")


class DiffBaseError(RuntimeError):
    """Raised when a pull-request diff base cannot be resolved."""


def parse_unified_diff(diff_text: str) -> dict[str, set[int]]:
    changed: dict[str, set[int]] = {}
    current_file: str | None = None
    for line in diff_text.splitlines():
        if line.startswith("+++ "):
            target = line[4:]
            if target == "/dev/null":
                current_file = None
            elif target.startswith("b/"):
                current_file = target[2:]
            else:
                current_file = target
            if current_file is not None and not current_file.endswith(".swift"):
                current_file = None
            continue
        if current_file is None or not line.startswith("@@ "):
            continue
        match = HUNK_HEADER.match(line)
        if not match:
            continue
        start = int(match.group(1))
        count = int(match.group(2)) if match.group(2) is not None else 1
        if count > 0:
            changed.setdefault(current_file, set()).update(range(start, start + count))
    return changed


def git_output(repo_root: pathlib.Path, *args: str) -> str:
    return subprocess.check_output(
        ["git", "-C", str(repo_root), *args],
        text=True,
        stderr=subprocess.DEVNULL,
    )


def git_succeeds(repo_root: pathlib.Path, *args: str) -> bool:
    result = subprocess.run(
        ["git", "-C", str(repo_root), *args],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        check=False,
    )
    return result.returncode == 0


def collect_changed_lines(
    repo_root: pathlib.Path,
    diff_file: pathlib.Path | None,
    base_ref: str | None = None,
) -> tuple[dict[str, set[int]], set[str], str | None]:
    if diff_file is not None:
        return parse_unified_diff(diff_file.read_text(encoding="utf-8")), set(), None

    env_base_ref = os.environ.get("GITHUB_BASE_REF", "").strip()
    if not git_succeeds(repo_root, "rev-parse", "--is-inside-work-tree"):
        if base_ref is not None:
            raise DiffBaseError(
                f"cannot resolve diff base {base_ref}: "
                f"{repo_root} is not a git worktree"
            )
        if env_base_ref:
            raise DiffBaseError(
                f"cannot resolve PR diff base origin/{env_base_ref}: "
                f"{repo_root} is not a git worktree"
            )
        return {}, set(), "not a git worktree; changed-line strict check skipped"

    if base_ref is not None:
        resolved_base = base_ref.strip()
        if not resolved_base or resolved_base.startswith("-"):
            raise DiffBaseError(f"invalid diff base {base_ref!r}")
        if not git_succeeds(
            repo_root,
            "rev-parse",
            "--verify",
            "--quiet",
            "--end-of-options",
            f"{resolved_base}^{{commit}}",
        ):
            raise DiffBaseError(f"cannot resolve diff base {resolved_base!r}")
        try:
            merge_base = git_output(
                repo_root, "merge-base", resolved_base, "HEAD"
            ).strip()
        except subprocess.CalledProcessError as exc:
            raise DiffBaseError(
                f"cannot resolve merge-base between {resolved_base} and HEAD"
            ) from exc
        if not merge_base:
            raise DiffBaseError(
                f"cannot resolve merge-base between {resolved_base} and HEAD"
            )
        try:
            diff_text = git_output(
                repo_root,
                "diff",
                "-U0",
                "--no-renames",
                merge_base,
                "--",
                "*.swift",
            )
        except subprocess.CalledProcessError as exc:
            raise DiffBaseError(
                f"git diff failed for {merge_base} (exit {exc.returncode})"
            ) from exc
        untracked_raw = git_output(
            repo_root,
            "ls-files",
            "--others",
            "--exclude-standard",
            "--",
            "Sources/*.swift",
            "Tests/*.swift",
        )
        untracked = {line for line in untracked_raw.splitlines() if line}
        return parse_unified_diff(diff_text), untracked, None

    if env_base_ref:
        remote_ref = f"origin/{env_base_ref}"
        full_remote_ref = f"refs/remotes/{remote_ref}"
        if not git_succeeds(
            repo_root,
            "rev-parse",
            "--verify",
            "--quiet",
            "--end-of-options",
            f"{full_remote_ref}^{{commit}}",
        ):
            raise DiffBaseError(
                f"cannot resolve PR diff base {remote_ref} (GITHUB_BASE_REF={env_base_ref!r})"
            )
        if not git_succeeds(repo_root, "merge-base", full_remote_ref, "HEAD"):
            raise DiffBaseError(
                f"cannot resolve merge-base between {remote_ref} and HEAD "
                f"(GITHUB_BASE_REF={env_base_ref!r})"
            )
        try:
            diff_text = git_output(
                repo_root,
                "diff",
                "-U0",
                "--no-renames",
                f"{full_remote_ref}...HEAD",
                "--",
                "*.swift",
            )
        except subprocess.CalledProcessError as exc:
            raise DiffBaseError(
                f"git diff failed for {remote_ref}...HEAD (exit {exc.returncode})"
            ) from exc
        return parse_unified_diff(diff_text), set(), None

    diff_text = git_output(
        repo_root,
        "diff",
        "-U0",
        "--no-renames",
        "HEAD",
        "--",
        "*.swift",
    )
    untracked_raw = git_output(
        repo_root,
        "ls-files",
        "--others",
        "--exclude-standard",
        "--",
        "Sources/*.swift",
        "Tests/*.swift",
    )
    untracked = {line for line in untracked_raw.splitlines() if line}
    return parse_unified_diff(diff_text), untracked, None


def relative_path(file_value: str, resolved_root: str) -> str:
    raw_path = pathlib.Path(file_value)
    if not raw_path.is_absolute():
        return raw_path.as_posix()
    resolved_file = os.path.realpath(raw_path)
    return pathlib.PurePosixPath(os.path.relpath(resolved_file, resolved_root)).as_posix()


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("report", type=pathlib.Path)
    parser.add_argument("baseline", type=int)
    parser.add_argument("--repo-root", type=pathlib.Path, default=pathlib.Path.cwd())
    parser.add_argument("--diff-file", type=pathlib.Path, default=None)
    parser.add_argument("--base", default=None)
    args = parser.parse_args(argv)

    with args.report.open(encoding="utf-8") as handle:
        entries = json.load(handle)

    total = len(entries)
    errors = sum(1 for item in entries if str(item.get("severity", "")).lower() == "error")
    warnings = sum(1 for item in entries if str(item.get("severity", "")).lower() == "warning")

    over_baseline = total > args.baseline
    if over_baseline:
        print(
            f"SwiftLint violations {total} exceed baseline {args.baseline} "
            f"(errors: {errors}, warnings: {warnings})",
            file=sys.stderr,
        )

    resolved_root = os.path.realpath(args.repo_root)
    try:
        changed_lines, untracked_files, skip_note = collect_changed_lines(
            args.repo_root, args.diff_file, args.base
        )
    except DiffBaseError as exc:
        print(f"SwiftLint PR diff base error: {exc}", file=sys.stderr)
        return 1
    if skip_note is not None and not over_baseline:
        print(f"note: {skip_note}")

    strict_failures: list[str] = []
    changed_file_lines: dict[tuple[str, str], list[int]] = {}
    for item in entries:
        file_value = item.get("file")
        if not isinstance(file_value, str):
            continue
        rel = relative_path(file_value, resolved_root)
        line_num = item.get("line")
        in_untracked = rel in untracked_files
        on_changed_line = isinstance(line_num, int) and line_num in changed_lines.get(rel, set())
        if in_untracked or on_changed_line:
            severity = item.get("severity", "unknown")
            rule_id = item.get("rule_id", "unknown")
            reason = item.get("reason", "")
            strict_failures.append(f"{rel}:{line_num}: {severity}: {rule_id}: {reason}")
        elif over_baseline and rel in changed_lines and isinstance(line_num, int):
            # Length rules can point to an unchanged declaration in a changed file.
            rule_id = item.get("rule_id", "unknown")
            if (isinstance(rule_id, str) and re.fullmatch(r"[a-z0-9_]+", rule_id)
                    and ".." not in pathlib.PurePosixPath(rel).parts):
                changed_file_lines.setdefault((rel, rule_id), []).append(line_num)

    if strict_failures:
        for failure in strict_failures:
            print(f"SwiftLint strict violation on changed line: {failure}", file=sys.stderr)
        return 1

    if over_baseline:
        for (rel, rule_id), lines in sorted(changed_file_lines.items()):
            print(f"SwiftLint changed file: {rel}: {rule_id}: {len(lines)} at lines {sorted(lines)}", file=sys.stderr)
        return 1

    print(
        f"SwiftLint violations: {total} (errors: {errors}, warnings: {warnings}, "
        f"baseline: {args.baseline})"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
