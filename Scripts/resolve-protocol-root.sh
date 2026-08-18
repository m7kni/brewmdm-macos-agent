#!/bin/sh
set -eu

# Under `set -e`, a bare failing `test`/command exits silently with no
# diagnostic at all -- CI then shows only "Process completed with exit
# code 1". That silence is exactly what cost a notarisation dispatch on
# 2026-08-09 (see below); name the exact command and line that failed
# before the shell unwinds, on top of the named failure messages further
# down in this file.
set -o errtrace
trap 'case $- in *e*) echo "resolve-protocol-root: FAILED at line $LINENO: $BASH_COMMAND (exit $?)" >&2;; esac' ERR

# Print the protocol checkout directory matching the exact revision pinned in
# Package.resolved.
#
# The packaging checks read protocol schema files directly from that checkout.
# Their built-in default is `.build/checkouts/protocol`, which SwiftPM stopped
# always producing: a revision-qualified local mirror resolves to
# `.build/checkouts/protocol-<revision>` instead, and the release workflow
# supplies the dependency as `.private-dependencies/protocol-<revision>`.
#
# When the default path is absent, `test -f "$limits"` fails with no output at
# all, so the gate exits 1 having printed nothing about why. That silence cost a
# notarisation dispatch on 2026-08-09. Resolve the path here, once, and fail
# loudly naming every location that was tried.
#
# Resolution is bound to the exact pinned revision, never a glob: a candidate is
# accepted only when it carries the protocol schema AND, when it is a git
# checkout, its HEAD equals the pin.

if [ "$#" -ne 0 ]; then
    exit 64
fi

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
resolved="$repo_root/Package.resolved"
test -f "$resolved"

pinned_revision=$(
    /usr/bin/python3 - "$resolved" <<'PYTHON'
import json
import sys

document = json.load(open(sys.argv[1]))
pins = document.get("pins") or document.get("object", {}).get("pins", [])
revisions = {
    pin.get("state", {}).get("revision")
    for pin in pins
    if pin.get("identity") == "protocol" or pin.get("package") == "protocol"
}
revisions.discard(None)
if len(revisions) != 1:
    raise SystemExit(1)
print(revisions.pop())
PYTHON
)

case "$pinned_revision" in
    *[!0-9a-f]* | '')
        echo 'resolve-protocol-root: Package.resolved has no single hexadecimal protocol revision' >&2
        exit 1
        ;;
esac
test "${#pinned_revision}" -eq 40

protocol_root=''
for candidate in \
    "$repo_root/.private-dependencies/protocol-$pinned_revision" \
    "$repo_root/.build/checkouts/protocol-$pinned_revision" \
    "$repo_root/.build/checkouts/protocol"; do
    test -f "$candidate/schema/endpoint-update-limits.v1.json" || continue
    if [ -e "$candidate/.git" ]; then
        candidate_head=$(git -C "$candidate" rev-parse HEAD 2>/dev/null || echo '')
        test "$candidate_head" = "$pinned_revision" || continue
    fi
    protocol_root=$candidate
    break
done

if [ -z "$protocol_root" ]; then
    echo "resolve-protocol-root: no checkout of protocol $pinned_revision carrying schema/endpoint-update-limits.v1.json under .private-dependencies/protocol-<revision>, .build/checkouts/protocol-<revision> or .build/checkouts/protocol" >&2
    exit 1
fi

printf '%s\n' "$protocol_root"
