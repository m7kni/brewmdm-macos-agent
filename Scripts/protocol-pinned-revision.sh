#!/bin/sh
set -eu

# Under `set -e`, a bare failing command exits silently with no diagnostic at
# all -- CI then shows only "Process completed with exit code 1". That silence
# cost a notarisation dispatch on 2026-08-09 (see
# Scripts/resolve-protocol-root.sh's header); name the exact command and line
# that failed before the shell unwinds, on top of the named failure messages
# further down in this file.
set -o errtrace
trap 'case $- in *e*) echo "protocol-pinned-revision: FAILED at line $LINENO: $BASH_COMMAND (exit $?)" >&2;; esac' ERR

# Print the protocol revision pinned in a SwiftPM lockfile.
#
# This is the one implementation of "which protocol commit does this repository
# pin". Scripts/resolve-protocol-root.sh needs it to locate the matching
# checkout; Packaging/test-package-skeleton.sh needs it to assert that the
# checkout it resolved is that commit. Packaging used to derive its "pinned"
# revision by re-resolving the checkout and reading its HEAD, which compared a
# value to itself and asserted nothing.
#
# Identity tolerance, and why it is anchored: SwiftPM derives package identity
# from the last path component of the dependency URL, so a file mirror pointed
# at `.private-dependencies/protocol-<revision>` -- which is exactly what
# .github/workflows/release-package.yml configures -- rewrites the root
# lockfile's pin identity from `protocol` to `protocol-<revision>`. It is the
# same dependency at the same immutable commit, so both spellings are accepted.
# Nothing else is: `protocol-utils` is a different package, and matching it by
# prefix would silently resolve against someone else's revision.
#
# Ambiguity is still a failure. Zero matching pins, or matching pins carrying
# more than one distinct revision, exits 1 loudly rather than picking one.

if [ "$#" -gt 1 ]; then
    echo 'protocol-pinned-revision: usage: protocol-pinned-revision.sh [path/to/Package.resolved]' >&2
    exit 64
fi

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
resolved=${1:-$repo_root/Package.resolved}

if [ ! -f "$resolved" ]; then
    echo "protocol-pinned-revision: no lockfile at $resolved" >&2
    exit 1
fi

if ! pinned_revision=$(
    /usr/bin/python3 - "$resolved" <<'PYTHON'
import json
import re
import sys

document = json.load(open(sys.argv[1]))
pins = document.get("pins") or document.get("object", {}).get("pins", [])
# Accept the plain identity and the mirror-rewritten `protocol-<40 hex>` form,
# and nothing else. Anchored at both ends on purpose.
identity = re.compile(r"\Aprotocol(-[0-9a-f]{40})?\Z")


def names(pin):
    for key in ("identity", "package"):
        value = pin.get(key)
        if isinstance(value, str):
            yield value


revisions = {
    pin.get("state", {}).get("revision")
    for pin in pins
    if any(identity.match(name) for name in names(pin))
}
revisions.discard(None)
if len(revisions) != 1:
    raise SystemExit(1)
print(revisions.pop())
PYTHON
); then
    echo "protocol-pinned-revision: $resolved does not pin exactly one protocol revision under identity 'protocol' or the mirror-rewritten 'protocol-<revision>'" >&2
    exit 1
fi

case "$pinned_revision" in
    *[!0-9a-f]* | '')
        echo "protocol-pinned-revision: $resolved has no single hexadecimal protocol revision" >&2
        exit 1
        ;;
esac
if [ "${#pinned_revision}" -ne 40 ]; then
    echo "protocol-pinned-revision: $resolved pins protocol at '$pinned_revision', which is not a full 40-character revision" >&2
    exit 1
fi

printf '%s\n' "$pinned_revision"
