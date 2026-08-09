#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
resolver="$repo_root/Scripts/resolve-protocol-root.sh"
temporary_root=$(mktemp -d "${TMPDIR:-/tmp}/brewmdm-resolve-protocol-root.XXXXXX")
trap 'rm -rf -- "$temporary_root"' EXIT HUP INT TERM
# The resolver reports a `cd`-normalised path, so normalise the fixture root too
# rather than comparing against a TMPDIR-derived path holding a doubled slash.
temporary_root=$(CDPATH= cd -- "$temporary_root" && pwd)

pinned=1111111111111111111111111111111111111111

# Build a throwaway repository root so the resolver, which derives its own root
# from its location, can be pointed at fabricated checkout layouts.
new_fixture() {
    fixture="$temporary_root/$1"
    /bin/mkdir -p "$fixture/Scripts"
    /bin/cp "$resolver" "$fixture/Scripts/resolve-protocol-root.sh"
    printf '{"pins":[{"identity":"protocol","state":{"revision":"%s"}}],"version":3}\n' \
        "$pinned" > "$fixture/Package.resolved"
}

add_checkout() {
    /bin/mkdir -p "$1/schema"
    printf '{"maximumPackageSizeBytes":1}\n' > "$1/schema/endpoint-update-limits.v1.json"
}

# The mirrored release-workflow layout resolves, and wins over the legacy path.
new_fixture precedence
add_checkout "$fixture/.private-dependencies/protocol-$pinned"
add_checkout "$fixture/.build/checkouts/protocol"
test "$("$fixture/Scripts/resolve-protocol-root.sh")" \
    = "$fixture/.private-dependencies/protocol-$pinned"

# A checkout carrying the schema at the WRONG revision must not be accepted:
# silently testing against unpinned protocol schema is the failure this guards.
new_fixture wrong_revision
add_checkout "$fixture/.build/checkouts/protocol"
git -C "$fixture/.build/checkouts/protocol" init --quiet
git -C "$fixture/.build/checkouts/protocol" -c user.email=t@example.com -c user.name=t \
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
