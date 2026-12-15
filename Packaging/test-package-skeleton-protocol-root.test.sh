#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
temporary_root=$(mktemp -d "${TMPDIR:-/tmp}/brewmdm-package-skeleton-protocol-root.XXXXXX")
case "$temporary_root" in
    "${TMPDIR:-/tmp}"/brewmdm-package-skeleton-protocol-root.*) ;;
    *) echo 'unexpected temporary path' >&2; exit 1 ;;
esac
trap 'status=$?; rm -rf -- "$temporary_root"; exit "$status"' EXIT HUP INT TERM

selection=$(/usr/bin/sed -n '/^protocol_checkout=/{p;q;}' "$repo_root/Packaging/test-package-skeleton.sh")
test "$(printf '%s\n' "$selection" | /usr/bin/wc -l | /usr/bin/tr -d ' ')" = 1

fixture_root="$temporary_root/fixture"
mkdir -p "$fixture_root/Scripts"
resolver="$fixture_root/Scripts/resolve-protocol-root.sh"
printf '%s\n' '#!/bin/sh' 'exit 71' > "$resolver"
chmod 755 "$resolver"

expected_root="$temporary_root/already-resolved-protocol"
actual=$(
    BREWMDM_PROTOCOL_ROOT="$expected_root" \
    repo_root="$fixture_root" \
        /bin/sh -eu -c "$selection
printf '%s\n' \"\$protocol_checkout\""
)
test "$actual" = "$expected_root"

printf '%s\n' '#!/bin/sh' "printf '%s\\n' '$expected_root'" > "$resolver"
actual=$(
    unset BREWMDM_PROTOCOL_ROOT
    repo_root="$fixture_root" \
        /bin/sh -eu -c "$selection
printf '%s\n' \"\$protocol_checkout\""
)
test "$actual" = "$expected_root"

# The assertion block that follows the selection line must verify what its own
# message claims: that the resolved checkout sits at the revision the committed
# Package.resolved pins. It used to obtain "the pinned revision" by re-running
# the resolver and reading THAT checkout's HEAD, so it compared a value to
# itself and asserted nothing; the second, unconditional resolver call also
# ignored BREWMDM_PROTOCOL_ROOT and exited non-zero in the release workflow,
# where a revision-named file mirror has rewritten the lockfile pin identity to
# `protocol-<revision>` (run 32653587280).
assertion=$(/usr/bin/sed -n '/^protocol_checkout=/,/^fi$/p' "$repo_root/Packaging/test-package-skeleton.sh")
test "$(printf '%s\n' "$assertion" | /usr/bin/wc -l | /usr/bin/tr -d ' ')" = 7

assertion_case=0

# Each case is a throwaway repository root holding a fabricated lockfile, a real
# copy of the shared pin reader, and a real git checkout whose HEAD is a genuine
# commit. The resolver is stubbed to REFUSE by default: BREWMDM_PROTOCOL_ROOT
# already names the checkout, so re-resolving it is the release-path defect.
new_assertion_fixture() {
    assertion_case=$((assertion_case + 1))
    case_root="$temporary_root/assertion-$assertion_case"
    mkdir -p "$case_root/Scripts" "$case_root/checkout"
    /bin/cp "$repo_root/Scripts/protocol-pinned-revision.sh" \
        "$case_root/Scripts/protocol-pinned-revision.sh"
    printf '%s\n' '#!/bin/sh' 'echo "resolver must not be re-invoked" >&2' 'exit 71' \
        > "$case_root/Scripts/resolve-protocol-root.sh"
    chmod 755 "$case_root/Scripts/resolve-protocol-root.sh"
    git -C "$case_root/checkout" init --quiet
    git -C "$case_root/checkout" -c user.email=t@example.com -c user.name=t \
        commit --quiet --allow-empty -m fixture
    checkout_head=$(git -C "$case_root/checkout" rev-parse HEAD)
}

# For the rejection cases the resolver is allowed to succeed, so the only thing
# that can make the block fail is the lockfile it is supposed to be reading.
allow_resolver() {
    printf '%s\n' '#!/bin/sh' "printf '%s\\n' '$case_root/checkout'" \
        > "$case_root/Scripts/resolve-protocol-root.sh"
}

run_assertion() {
    BREWMDM_PROTOCOL_ROOT="$case_root/checkout" \
    repo_root="$case_root" \
        /bin/sh -eu -c "$assertion"
}

# The plain lockfile identity, with the checkout supplied explicitly: the
# resolver is not needed and must not be reached.
new_assertion_fixture
printf '{"pins":[{"identity":"brewmdm-protocol","state":{"revision":"%s"}}],"version":3}\n' \
    "$checkout_head" > "$case_root/Package.resolved"
run_assertion

# The mirror-rewritten identity names the same dependency at the same commit,
# so the assertion must still find the pinned revision and pass.
new_assertion_fixture
printf '{"pins":[{"identity":"protocol-%s","state":{"revision":"%s"}}],"version":3}\n' \
    "$checkout_head" "$checkout_head" > "$case_root/Package.resolved"
run_assertion

# The property the old code never tested: a lockfile pinning a revision the
# checkout is NOT at must be rejected, naming Package.resolved.
new_assertion_fixture
allow_resolver
printf '{"pins":[{"identity":"brewmdm-protocol","state":{"revision":"%s"}}],"version":3}\n' \
    aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa > "$case_root/Package.resolved"
if run_assertion > "$temporary_root/stale.stdout" 2> "$temporary_root/stale.stderr"; then
    echo 'assertion accepted a checkout at a revision Package.resolved does not pin' >&2
    exit 1
fi
/usr/bin/grep -Fq 'resolved protocol checkout revision does not match Package.resolved' \
    "$temporary_root/stale.stderr"

# Identity tolerance is anchored: a package whose identity merely starts with
# "protocol" leaves the lockfile with no protocol pin, which is a failure.
new_assertion_fixture
allow_resolver
printf '{"pins":[{"identity":"protocol-utils","state":{"revision":"%s"}}],"version":3}\n' \
    "$checkout_head" > "$case_root/Package.resolved"
if run_assertion > "$temporary_root/unrelated.stdout" 2> "$temporary_root/unrelated.stderr"; then
    echo 'assertion accepted a lockfile with no protocol pin at all' >&2
    exit 1
fi
test -s "$temporary_root/unrelated.stderr"

echo 'package skeleton protocol root selection tests passed'
