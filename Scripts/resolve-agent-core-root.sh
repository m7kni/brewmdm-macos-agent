#!/bin/sh
set -eu

# Under `set -e`, a bare failing `test`/command exits silently with no
# diagnostic at all -- CI then shows only "Process completed with exit
# code 1". That silence is exactly what cost a notarisation dispatch on
# 2026-08-09 (see Scripts/resolve-protocol-root.sh's header); name the exact
# command and line that failed before the shell unwinds, on top of the named
# failure messages further down in this file.
set -o errtrace
trap 'case $- in *e*) echo "resolve-agent-core-root: FAILED at line $LINENO: $BASH_COMMAND (exit $?)" >&2;; esac' ERR

# Print the agent-core checkout directory matching the exact revision pinned in
# Package.resolved.
#
# Packaging/test-package-skeleton.sh mirrors the agent-core dependency at this
# checkout. Its built-in default was `.build/checkouts/brewmdm-agent-core`,
# which SwiftPM only produces when no mirror is configured: a revision-named
# local mirror resolves to `.build/checkouts/agent-core-<revision>` instead, and
# both .github/workflows/release-package.yml and the packaging job of
# .github/workflows/ci.yml supply the dependency as
# `.private-dependencies/agent-core-<revision>`.
#
# ci.yml passes BREWMDM_AGENT_CORE_ROOT explicitly, so the hardcoded default was
# never exercised there. release-package.yml sets it nowhere and reaches the
# same script through the complete gate, so the default was reached, was absent,
# and the packaging check died on a bare `cd: No such file or directory` (run
# 32655446203). That asymmetry is why CI stayed green while the release failed.
# Resolve the path here, once, and fail loudly naming every location tried.
#
# Resolution is bound to the exact pinned revision, never a glob: a candidate is
# accepted only when it carries the agent-core package marker AND, when it is a
# git checkout, its HEAD equals the pin. The pin itself is read by
# Scripts/protocol-pinned-revision.sh, which tolerates the mirror-rewritten
# `agent-core-<revision>` identity a revision-named file mirror writes into the
# lockfile in place of `brewmdm-agent-core`.

if [ "$#" -ne 0 ]; then
    exit 64
fi

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
resolved="$repo_root/Package.resolved"
test -f "$resolved"

# Reading the pin lives in Scripts/protocol-pinned-revision.sh, which is the one
# implementation shared with Scripts/resolve-protocol-root.sh and
# Packaging/test-package-skeleton.sh. It validates the revision and reports its
# own named failure, so a lockfile problem is diagnosed once rather than
# differently by each caller.
pinned_revision=$("$repo_root/Scripts/protocol-pinned-revision.sh" "$resolved" agent-core)

agent_core_root=''
for candidate in \
    "$repo_root/.private-dependencies/agent-core-$pinned_revision" \
    "$repo_root/.build/checkouts/agent-core-$pinned_revision" \
    "$repo_root/.build/checkouts/brewmdm-agent-core"; do
    # The marker proves the directory is agent-core rather than any other
    # package that happens to sit at that path. BrewMDMBuild is one of the two
    # targets agent-core exists to hold (Scripts/linux-neutral-targets.txt).
    test -f "$candidate/Package.swift" || continue
    test -d "$candidate/Sources/BrewMDMBuild" || continue
    if [ -e "$candidate/.git" ]; then
        candidate_head=$(git -C "$candidate" rev-parse HEAD 2>/dev/null || echo '')
        test "$candidate_head" = "$pinned_revision" || continue
    fi
    agent_core_root=$candidate
    break
done

if [ -z "$agent_core_root" ]; then
    echo "resolve-agent-core-root: no checkout of agent-core $pinned_revision carrying Package.swift and Sources/BrewMDMBuild under .private-dependencies/agent-core-<revision>, .build/checkouts/agent-core-<revision> or .build/checkouts/brewmdm-agent-core" >&2
    exit 1
fi

printf '%s\n' "$agent_core_root"
