#!/bin/sh
set -eu

# Under `set -e`, a bare failing `test`/command exits silently with no
# diagnostic at all -- CI then shows only "Process completed with exit
# code 1" (see Scripts/resolve-protocol-root.sh's header). Name the exact
# command and line that failed before the shell unwinds.
set -o errtrace
trap 'case $- in *e*) echo "test-package-skeleton-agent-core-root.test: FAILED at line $LINENO: $BASH_COMMAND (exit $?)" >&2;; esac' ERR

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
temporary_root=$(mktemp -d "${TMPDIR:-/tmp}/brewmdm-package-skeleton-agent-core-root.XXXXXX")
case "$temporary_root" in
    "${TMPDIR:-/tmp}"/brewmdm-package-skeleton-agent-core-root.*) ;;
    *) echo 'unexpected temporary path' >&2; exit 1 ;;
esac
trap 'status=$?; rm -rf -- "$temporary_root"; exit "$status"' EXIT HUP INT TERM

# The selection line must be a single line that prefers BREWMDM_AGENT_CORE_ROOT
# and otherwise asks the resolver. It used to hardcode
# .build/checkouts/brewmdm-agent-core, a path SwiftPM never creates once a
# revision-named file mirror is configured, so the release workflow -- which
# sets no BREWMDM_AGENT_CORE_ROOT at all -- died at the following `cd` with
# `No such file or directory` (run 32655446203). CI passed throughout because
# ci.yml passes the variable explicitly.
selection=$(/usr/bin/sed -n '/^agent_core_checkout=/{p;q;}' "$repo_root/Packaging/test-package-skeleton.sh")
test "$(printf '%s\n' "$selection" | /usr/bin/wc -l | /usr/bin/tr -d ' ')" = 1

fixture_root="$temporary_root/fixture"
mkdir -p "$fixture_root/Scripts"
resolver="$fixture_root/Scripts/resolve-agent-core-root.sh"
printf '%s\n' '#!/bin/sh' 'exit 71' > "$resolver"
chmod 755 "$resolver"

expected_root="$temporary_root/already-resolved-agent-core"
actual=$(
    BREWMDM_AGENT_CORE_ROOT="$expected_root" \
    repo_root="$fixture_root" \
        /bin/sh -eu -c "$selection
printf '%s\n' \"\$agent_core_checkout\""
)
test "$actual" = "$expected_root"

printf '%s\n' '#!/bin/sh' "printf '%s\\n' '$expected_root'" > "$resolver"
actual=$(
    unset BREWMDM_AGENT_CORE_ROOT
    repo_root="$fixture_root" \
        /bin/sh -eu -c "$selection
printf '%s\n' \"\$agent_core_checkout\""
)
test "$actual" = "$expected_root"

# The assertion block that follows the selection line must read the pinned
# revision out of the lockfile the test-variant build will actually consume --
# the copy under $test_package_root, not $repo_root/Package.resolved. Those two
# diverge the moment the test package is given its own mirrors, and this
# assertion exists to prove the copy still selects the agent-core commit the
# checkout is at. It used to match the pin identity by the exact string
# `brewmdm-agent-core`, which a revision-named file mirror rewrites to
# `agent-core-<revision>`, leaving the scan with zero matches.
assertion=$(/usr/bin/sed -n '/^agent_core_checkout=/,/^fi$/p' "$repo_root/Packaging/test-package-skeleton.sh")
test "$(printf '%s\n' "$assertion" | /usr/bin/wc -l | /usr/bin/tr -d ' ')" = 7

assertion_case=0

# Each case is a throwaway repository root holding a fabricated lockfile, a real
# copy of the shared pin reader, and a real git checkout whose HEAD is a genuine
# commit. The resolver is stubbed to REFUSE by default: BREWMDM_AGENT_CORE_ROOT
# already names the checkout, so re-resolving it would be a second resolution.
new_assertion_fixture() {
    assertion_case=$((assertion_case + 1))
    case_root="$temporary_root/assertion-$assertion_case"
    mkdir -p "$case_root/Scripts" "$case_root/checkout" "$case_root/test-package"
    /bin/cp "$repo_root/Scripts/protocol-pinned-revision.sh" \
        "$case_root/Scripts/protocol-pinned-revision.sh"
    printf '%s\n' '#!/bin/sh' 'echo "resolver must not be re-invoked" >&2' 'exit 71' \
        > "$case_root/Scripts/resolve-agent-core-root.sh"
    chmod 755 "$case_root/Scripts/resolve-agent-core-root.sh"
    git -C "$case_root/checkout" init --quiet
    git -C "$case_root/checkout" -c user.email=t@example.com -c user.name=t \
        commit --quiet --allow-empty -m fixture
    checkout_head=$(git -C "$case_root/checkout" rev-parse HEAD)
}

# For the rejection cases the resolver is allowed to succeed, so the only thing
# that can make the block fail is the lockfile it is supposed to be reading.
allow_resolver() {
    printf '%s\n' '#!/bin/sh' "printf '%s\\n' '$case_root/checkout'" \
        > "$case_root/Scripts/resolve-agent-core-root.sh"
}

# The repository lockfile is deliberately made USELESS in every case: only the
# copy under $test_package_root may be consulted, so a block that read
# $repo_root/Package.resolved instead would fail here rather than pass by luck.
run_assertion() {
    printf '{"pins":[],"version":3}\n' > "$case_root/Package.resolved"
    BREWMDM_AGENT_CORE_ROOT="$case_root/checkout" \
    repo_root="$case_root" \
    test_package_root="$case_root/test-package" \
        /bin/sh -eu -c "$assertion"
}

# The plain lockfile identity, with the checkout supplied explicitly: the
# resolver is not needed and must not be reached.
new_assertion_fixture
printf '{"pins":[{"identity":"brewmdm-agent-core","state":{"revision":"%s"}}],"version":3}\n' \
    "$checkout_head" > "$case_root/test-package/Package.resolved"
run_assertion

# The mirror-rewritten identity names the same dependency at the same commit,
# so the assertion must still find the pinned revision and pass. This is the
# release-path shape: the complete gate resolves the root package against the
# mirrors before packaging runs, so the copy carries the rewritten identity.
new_assertion_fixture
printf '{"pins":[{"identity":"agent-core-%s","state":{"revision":"%s"}}],"version":3}\n' \
    "$checkout_head" "$checkout_head" > "$case_root/test-package/Package.resolved"
run_assertion

# A lockfile pinning a revision the checkout is NOT at must be rejected, naming
# Package.resolved.
new_assertion_fixture
allow_resolver
printf '{"pins":[{"identity":"brewmdm-agent-core","state":{"revision":"%s"}}],"version":3}\n' \
    aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa > "$case_root/test-package/Package.resolved"
if run_assertion > "$temporary_root/stale.stdout" 2> "$temporary_root/stale.stderr"; then
    echo 'assertion accepted a checkout at a revision Package.resolved does not pin' >&2
    exit 1
fi
/usr/bin/grep -Fq 'agent-core checkout revision does not match Package.resolved' \
    "$temporary_root/stale.stderr"

# Identity tolerance is anchored: a package whose identity merely starts with
# "brewmdm-agent-core" leaves the lockfile with no agent-core pin, a failure.
new_assertion_fixture
allow_resolver
printf '{"pins":[{"identity":"brewmdm-agent-core-extras","state":{"revision":"%s"}}],"version":3}\n' \
    "$checkout_head" > "$case_root/test-package/Package.resolved"
if run_assertion > "$temporary_root/unrelated.stdout" 2> "$temporary_root/unrelated.stderr"; then
    echo 'assertion accepted a lockfile with no agent-core pin at all' >&2
    exit 1
fi
test -s "$temporary_root/unrelated.stderr"

# Both identity spellings at DIFFERENT revisions is ambiguous, and widening the
# match must not turn that into a silent pick of either one.
new_assertion_fixture
allow_resolver
printf '{"pins":[{"identity":"brewmdm-agent-core","state":{"revision":"%s"}},{"identity":"agent-core-%s","state":{"revision":"%s"}}],"version":3}\n' \
    "$checkout_head" bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb \
    > "$case_root/test-package/Package.resolved"
if run_assertion > "$temporary_root/ambiguous.stdout" 2> "$temporary_root/ambiguous.stderr"; then
    echo 'assertion accepted a lockfile pinning two agent-core revisions' >&2
    exit 1
fi
test -s "$temporary_root/ambiguous.stderr"

echo 'package skeleton agent-core root selection tests passed'
