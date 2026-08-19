#!/bin/sh
set -eu

script_directory=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
target_manifest="$script_directory/linux-neutral-targets.txt"
scratch_path=${LINUX_NEUTRAL_SWIFTPM_SCRATCH:-"${TMPDIR:-/tmp}/brewmdm-linux-neutral-swiftpm"}

test -f "$target_manifest"
mkdir -p "$scratch_path"

while IFS= read -r target || [ -n "$target" ]; do
    case "$target" in
        ''|'#'*) continue ;;
        *[!A-Za-z0-9_]* )
            echo "invalid Linux-neutral SwiftPM target: $target" >&2
            exit 1
            ;;
    esac
    swift build --disable-dependency-cache --scratch-path "$scratch_path" --target "$target"
done < "$target_manifest"
