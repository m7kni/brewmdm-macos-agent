#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
resolver="$repo_root/Scripts/resolve-protocol-root.sh"
pinned_revision_reader="$repo_root/Scripts/protocol-pinned-revision.sh"
temporary_root=$(mktemp -d "${TMPDIR:-/tmp}/brewmdm-resolve-protocol-root.XXXXXX")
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
    /bin/cp "$resolver" "$fixture/Scripts/resolve-protocol-root.sh"
    /bin/cp "$pinned_revision_reader" "$fixture/Scripts/protocol-pinned-revision.sh"
    printf '{"pins":[{"identity":"brewmdm-protocol","state":{"revision":"%s"}}],"version":3}\n' \
        "$pinned" > "$fixture/Package.resolved"
}

add_checkout() {
    /bin/mkdir -p "$1/schema"
    printf '{"maximumPackageSizeBytes":1}\n' > "$1/schema/endpoint-update-limits.v1.json"
}

# The mirrored release-workflow layout resolves, and wins over the unmirrored path.
new_fixture precedence
add_checkout "$fixture/.private-dependencies/protocol-$pinned"
add_checkout "$fixture/.build/checkouts/brewmdm-protocol"
test "$("$fixture/Scripts/resolve-protocol-root.sh")" \
    = "$fixture/.private-dependencies/protocol-$pinned"

# A file mirror whose directory name embeds the revision makes SwiftPM derive
# the package identity from that directory, rewriting the lockfile pin to
# `protocol-<revision>`. It names the same dependency at the same immutable
# commit, so resolution must survive it. Release run 32653587280 died here: the
# identity filter matched nothing and the resolver exited 1 having printed
# nothing, and CI never saw it because CI runs packaging without the mirror.
new_fixture mirror_identity
printf '{"pins":[{"identity":"protocol-%s","state":{"revision":"%s"}}],"version":3}\n' \
    "$pinned" "$pinned" > "$fixture/Package.resolved"
add_checkout "$fixture/.private-dependencies/protocol-$pinned"
test "$("$fixture/Scripts/resolve-protocol-root.sh")" \
    = "$fixture/.private-dependencies/protocol-$pinned"

# The tolerance is anchored, not a prefix glob: an unrelated package whose
# identity merely starts with "protocol" is not the protocol pin.
new_fixture unrelated_identity
printf '{"pins":[{"identity":"protocol-utils","state":{"revision":"%s"}}],"version":3}\n' \
    "$pinned" > "$fixture/Package.resolved"
add_checkout "$fixture/.private-dependencies/protocol-$pinned"
if "$fixture/Scripts/resolve-protocol-root.sh" \
    > "$temporary_root/unrelated.stdout" 2> "$temporary_root/unrelated.stderr"; then
    echo 'resolver accepted an unrelated package as the protocol pin' >&2
    exit 1
fi
test ! -s "$temporary_root/unrelated.stdout"
test -s "$temporary_root/unrelated.stderr"

# Both identity spellings present at DIFFERENT revisions is ambiguous. Widening
# the match must not turn that into a silent pick of either one.
new_fixture ambiguous_identity
printf '{"pins":[{"identity":"brewmdm-protocol","state":{"revision":"%s"}},{"identity":"protocol-%s","state":{"revision":"%s"}}],"version":3}\n' \
    "$pinned" "$other" "$other" > "$fixture/Package.resolved"
add_checkout "$fixture/.private-dependencies/protocol-$pinned"
add_checkout "$fixture/.private-dependencies/protocol-$other"
if "$fixture/Scripts/resolve-protocol-root.sh" \
    > "$temporary_root/ambiguous.stdout" 2> "$temporary_root/ambiguous.stderr"; then
    echo 'resolver accepted a lockfile pinning two protocol revisions' >&2
    exit 1
fi
test ! -s "$temporary_root/ambiguous.stdout"
test -s "$temporary_root/ambiguous.stderr"

# Older SwiftPM lockfiles use object.pins and name the dependency with package.
new_fixture legacy_lockfile
printf '{"object":{"pins":[{"package":"brewmdm-protocol","state":{"revision":"%s"}}]},"version":1}\n' \
    "$pinned" > "$fixture/Package.resolved"
add_checkout "$fixture/.private-dependencies/protocol-$pinned"
test "$("$fixture/Scripts/resolve-protocol-root.sh")" \
    = "$fixture/.private-dependencies/protocol-$pinned"

# The JSON string itself must be an exact revision. Command substitution
# discards trailing newlines, so checking only what reaches the shell can
# accept a malformed value as a valid pin.
new_fixture malformed_revision
printf '{"pins":[{"identity":"brewmdm-protocol","state":{"revision":"%s\\n"}}],"version":3}\n' \
    "$pinned" > "$fixture/Package.resolved"
add_checkout "$fixture/.private-dependencies/protocol-$pinned"
if "$fixture/Scripts/resolve-protocol-root.sh" \
    > "$temporary_root/malformed.stdout" 2> "$temporary_root/malformed.stderr"; then
    echo 'resolver accepted a protocol revision with a trailing newline' >&2
    exit 1
fi
test ! -s "$temporary_root/malformed.stdout"
test -s "$temporary_root/malformed.stderr"

# A lockfile is one JSON document, even when both documents would agree.
new_fixture multiple_documents
printf '{"pins":[{"identity":"brewmdm-protocol","state":{"revision":"%s"}}],"version":3}\n' \
    "$pinned" >> "$fixture/Package.resolved"
add_checkout "$fixture/.private-dependencies/protocol-$pinned"
if "$fixture/Scripts/resolve-protocol-root.sh" \
    > "$temporary_root/multiple.stdout" 2> "$temporary_root/multiple.stderr"; then
    echo 'resolver accepted a lockfile with multiple JSON documents' >&2
    exit 1
fi
test ! -s "$temporary_root/multiple.stdout"
test -s "$temporary_root/multiple.stderr"

# A checkout carrying the schema at the WRONG revision must not be accepted:
# silently testing against unpinned protocol schema is the failure this guards.
new_fixture wrong_revision
add_checkout "$fixture/.build/checkouts/brewmdm-protocol"
git -C "$fixture/.build/checkouts/brewmdm-protocol" init --quiet
git -C "$fixture/.build/checkouts/brewmdm-protocol" -c user.email=t@example.com -c user.name=t \
    commit --quiet --allow-empty -m fixture
if "$fixture/Scripts/resolve-protocol-root.sh" \
    > "$temporary_root/wrong.stdout" 2> "$temporary_root/wrong.stderr"; then
    echo 'resolver accepted a protocol checkout at an unpinned revision' >&2
    exit 1
fi
test ! -s "$temporary_root/wrong.stdout"
test -s "$temporary_root/wrong.stderr"

# Nothing found must fail LOUDLY, naming the locations tried. The silent
# variant of this is what made the 2026-08-09 gate failure undiagnosable.
new_fixture absent
if "$fixture/Scripts/resolve-protocol-root.sh" \
    > "$temporary_root/absent.stdout" 2> "$temporary_root/absent.stderr"; then
    echo 'resolver accepted a repository with no protocol checkout at all' >&2
    exit 1
fi
test ! -s "$temporary_root/absent.stdout"
grep -Fq '.private-dependencies/protocol-<revision>' "$temporary_root/absent.stderr"
grep -Fq "$pinned" "$temporary_root/absent.stderr"

echo 'protocol root resolution tests passed'
