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

# Print the revision a SwiftPM lockfile pins for one of this repository's two
# private dependencies.
#
# This is the one implementation of "which commit does this repository pin".
# Scripts/resolve-protocol-root.sh and Scripts/resolve-agent-core-root.sh need
# it to locate the matching checkout; Packaging/test-package-skeleton.sh needs
# it to assert that each checkout it resolved is that commit. Packaging used to
# derive its "pinned" protocol revision by re-resolving the checkout and reading
# its HEAD, which compared a value to itself and asserted nothing, and to match
# the agent-core pin by the exact string `brewmdm-agent-core`, which a mirror
# rewrites out from under it.
#
# The package is the OPTIONAL SECOND argument and defaults to `protocol`, so
# every caller that predates agent-core needing the same treatment keeps working
# unchanged. The file name is kept for the same reason: two test suites copy it
# into throwaway fixtures by name and Scripts/check-ci-policy.sh greps the exact
# invocation line, so a rename is a separate, mechanical change.
#
# Identity tolerance, and why it is anchored: SwiftPM derives package identity
# from the last path component of the dependency URL, so a file mirror pointed
# at `.private-dependencies/protocol-<revision>` or
# `.private-dependencies/agent-core-<revision>` -- which is exactly what
# .github/workflows/release-package.yml and the packaging job of
# .github/workflows/ci.yml configure -- rewrites the root lockfile's pin
# identity to `<mirror stem>-<revision>`. It is the same dependency at the same
# immutable commit, so both spellings are accepted. Nothing else is:
# `protocol-utils` and `brewmdm-agent-core-extras` are different packages, and
# matching them by prefix would silently resolve against someone else's
# revision.
#
# Ambiguity is still a failure. Zero matching pins, or matching pins carrying
# more than one distinct revision, exits 1 loudly rather than picking one.

if [ "$#" -gt 2 ]; then
    echo 'protocol-pinned-revision: usage: protocol-pinned-revision.sh [path/to/Package.resolved] [protocol|agent-core]' >&2
    exit 64
fi

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
resolved=${1:-$repo_root/Package.resolved}
package=${2:-protocol}

# canonical: the identity SwiftPM derives from the dependency URL declared in
# Package.swift, which is what an unmirrored resolution writes.
# mirror_stem: the directory-name stem of the revision-named file mirror, which
# a mirrored resolution writes as `<mirror_stem>-<revision>` instead.
case "$package" in
    protocol)
        canonical=brewmdm-protocol
        mirror_stem=protocol
        ;;
    agent-core)
        canonical=brewmdm-agent-core
        mirror_stem=agent-core
        ;;
    *)
        echo "protocol-pinned-revision: unknown package '$package'; expected 'protocol' or 'agent-core'" >&2
        exit 64
        ;;
esac

if [ ! -f "$resolved" ]; then
    echo "protocol-pinned-revision: no lockfile at $resolved" >&2
    exit 1
fi

if ! command -v jq >/dev/null; then
    echo 'protocol-pinned-revision: jq is required to read Package.resolved' >&2
    exit 1
fi

if ! pinned_revision=$(
    jq -ers --arg canonical "$canonical" --arg mirror_stem "$mirror_stem" '
        # Slurp to reject empty input or multiple JSON documents.
        select(length == 1 and (.[0] | type) == "object") | .[0]
        | (if .pins == null or .pins == [] then .object.pins else .pins end)
        | select(type == "array")
        | ("\\A" + $mirror_stem + "-[0-9a-f]{40}\\z") as $mirror
        | [ .[]
            | select(any(.identity, .package;
                type == "string" and (. == $canonical or test($mirror))))
            | .state.revision | select(. != null)
          ]
        | unique
        | select(length == 1) | .[0]
        | select(type == "string" and test("\\A[0-9a-f]{40}\\z"))
    ' < "$resolved"
); then
    echo "protocol-pinned-revision: $resolved does not pin exactly one $package revision under identity '$canonical' or the mirror-rewritten '$mirror_stem-<revision>'" >&2
    exit 1
fi

case "$pinned_revision" in
    *[!0-9a-f]* | '')
        echo "protocol-pinned-revision: $resolved has no single hexadecimal $package revision" >&2
        exit 1
        ;;
esac
if [ "${#pinned_revision}" -ne 40 ]; then
    echo "protocol-pinned-revision: $resolved pins $package at '$pinned_revision', which is not a full 40-character revision" >&2
    exit 1
fi

printf '%s\n' "$pinned_revision"
