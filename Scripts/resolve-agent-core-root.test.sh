#!/bin/sh
set -eu

# Under `set -e`, a bare failing `test`/command exits silently with no
# diagnostic at all -- CI then shows only "Process completed with exit
# code 1" (see Scripts/resolve-protocol-root.sh's header). Name the exact
# command and line that failed before the shell unwinds.
set -o errtrace
trap 'case $- in *e*) echo "resolve-agent-core-root.test: FAILED at line $LINENO: $BASH_COMMAND (exit $?)" >&2;; esac' ERR

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
resolver="$repo_root/Scripts/resolve-agent-core-root.sh"
pinned_revision_reader="$repo_root/Scripts/protocol-pinned-revision.sh"
temporary_root=$(mktemp -d "${TMPDIR:-/tmp}/brewmdm-resolve-agent-core-root.XXXXXX")
trap 'rm -rf -- "$temporary_root"' EXIT HUP INT TERM
# The resolver reports a `cd`-normalised path, so normalise the fixture root too
# rather than comparing against a TMPDIR-derived path holding a doubled slash.
temporary_root=$(CDPATH= cd -- "$temporary_root" && pwd)

pinned=1111111111111111111111111111111111111111
other=2222222222222222222222222222222222222222

# Build a throwaway repository root so the resolver, which derives its own root
# from its location, can be pointed at fabricated checkout layouts.
new_fixture() {
    fixture="$temporary_root/$1"
    /bin/mkdir -p "$fixture/Scripts"
    /bin/cp "$resolver" "$fixture/Scripts/resolve-agent-core-root.sh"
    /bin/cp "$pinned_revision_reader" "$fixture/Scripts/protocol-pinned-revision.sh"
    printf '{"pins":[{"identity":"brewmdm-agent-core","state":{"revision":"%s"}}],"version":3}\n' \
        "$pinned" > "$fixture/Package.resolved"
}

# The marker is what makes a candidate directory agent-core rather than any
# other package checkout that happens to sit at the same path.
add_checkout() {
    /bin/mkdir -p "$1/Sources/BrewMDMBuild"
    printf '// swift-tools-version: 6.1\n' > "$1/Package.swift"
    printf 'public enum BrewMDMAgentBuild {}\n' > "$1/Sources/BrewMDMBuild/BrewMDMAgentBuild.swift"
}

# The mirrored release-workflow layout resolves, and wins over the legacy path
# that Packaging/test-package-skeleton.sh used to hardcode.
new_fixture precedence
add_checkout "$fixture/.private-dependencies/agent-core-$pinned"
add_checkout "$fixture/.build/checkouts/brewmdm-agent-core"
test "$("$fixture/Scripts/resolve-agent-core-root.sh")" \
    = "$fixture/.private-dependencies/agent-core-$pinned"

# The plain checkout SwiftPM produces with no mirror configured is still found.
new_fixture legacy_only
add_checkout "$fixture/.build/checkouts/brewmdm-agent-core"
test "$("$fixture/Scripts/resolve-agent-core-root.sh")" \
    = "$fixture/.build/checkouts/brewmdm-agent-core"

# SwiftPM names the checkout after the mirror's last path component, so a
# revision-named file mirror produces .build/checkouts/agent-core-<revision>.
new_fixture mirrored_checkout_directory
add_checkout "$fixture/.build/checkouts/agent-core-$pinned"
test "$("$fixture/Scripts/resolve-agent-core-root.sh")" \
    = "$fixture/.build/checkouts/agent-core-$pinned"

# A file mirror whose directory name embeds the revision makes SwiftPM derive
# the package identity from that directory, rewriting the lockfile pin from
# `brewmdm-agent-core` to `agent-core-<revision>`. It names the same dependency
# at the same immutable commit, so resolution must survive it. Release run
# 32655446203 died on this shape one layer down, at the hardcoded fallback.
new_fixture mirror_identity
printf '{"pins":[{"identity":"agent-core-%s","state":{"revision":"%s"}}],"version":3}\n' \
    "$pinned" "$pinned" > "$fixture/Package.resolved"
add_checkout "$fixture/.private-dependencies/agent-core-$pinned"
test "$("$fixture/Scripts/resolve-agent-core-root.sh")" \
    = "$fixture/.private-dependencies/agent-core-$pinned"

# The tolerance is anchored, not a prefix glob: an unrelated package whose
# identity merely starts with "brewmdm-agent-core" is not the agent-core pin.
new_fixture unrelated_identity
printf '{"pins":[{"identity":"brewmdm-agent-core-extras","state":{"revision":"%s"}}],"version":3}\n' \
    "$pinned" > "$fixture/Package.resolved"
add_checkout "$fixture/.private-dependencies/agent-core-$pinned"
if "$fixture/Scripts/resolve-agent-core-root.sh" \
    > "$temporary_root/unrelated.stdout" 2> "$temporary_root/unrelated.stderr"; then
    echo 'resolver accepted an unrelated package as the agent-core pin' >&2
    exit 1
fi
test ! -s "$temporary_root/unrelated.stdout"
test -s "$temporary_root/unrelated.stderr"

# Both identity spellings present at DIFFERENT revisions is ambiguous. Widening
# the match must not turn that into a silent pick of either one.
new_fixture ambiguous_identity
printf '{"pins":[{"identity":"brewmdm-agent-core","state":{"revision":"%s"}},{"identity":"agent-core-%s","state":{"revision":"%s"}}],"version":3}\n' \
    "$pinned" "$other" "$other" > "$fixture/Package.resolved"
add_checkout "$fixture/.private-dependencies/agent-core-$pinned"
add_checkout "$fixture/.private-dependencies/agent-core-$other"
if "$fixture/Scripts/resolve-agent-core-root.sh" \
    > "$temporary_root/ambiguous.stdout" 2> "$temporary_root/ambiguous.stderr"; then
    echo 'resolver accepted a lockfile pinning two agent-core revisions' >&2
    exit 1
fi
test ! -s "$temporary_root/ambiguous.stdout"
test -s "$temporary_root/ambiguous.stderr"

# A checkout carrying the marker at the WRONG revision must not be accepted:
# silently building against an unpinned agent-core is the failure this guards.
new_fixture wrong_revision
add_checkout "$fixture/.build/checkouts/brewmdm-agent-core"
git -C "$fixture/.build/checkouts/brewmdm-agent-core" init --quiet
git -C "$fixture/.build/checkouts/brewmdm-agent-core" -c user.email=t@example.com -c user.name=t \
    commit --quiet --allow-empty -m fixture
if "$fixture/Scripts/resolve-agent-core-root.sh" \
    > "$temporary_root/wrong.stdout" 2> "$temporary_root/wrong.stderr"; then
    echo 'resolver accepted an agent-core checkout at an unpinned revision' >&2
    exit 1
fi
test ! -s "$temporary_root/wrong.stdout"
test -s "$temporary_root/wrong.stderr"

# Nothing found must fail LOUDLY, naming the locations tried. The silent
# variant of this is what made the 2026-08-09 gate failure undiagnosable, and
# the hardcoded fallback this resolver replaces failed with a bare `cd:
# No such file or directory` from Packaging/test-package-skeleton.sh.
new_fixture absent
if "$fixture/Scripts/resolve-agent-core-root.sh" \
    > "$temporary_root/absent.stdout" 2> "$temporary_root/absent.stderr"; then
    echo 'resolver accepted a repository with no agent-core checkout at all' >&2
    exit 1
fi
test ! -s "$temporary_root/absent.stdout"
grep -Fq '.private-dependencies/agent-core-<revision>' "$temporary_root/absent.stderr"
grep -Fq "$pinned" "$temporary_root/absent.stderr"

echo 'agent-core root resolution tests passed'
