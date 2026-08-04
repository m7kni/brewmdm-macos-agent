#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
temporary_root=$(mktemp -d "${TMPDIR:-/tmp}/brewmdm-uninstall-test.XXXXXX")
case "$temporary_root" in
  "${TMPDIR:-/tmp}"/brewmdm-uninstall-test.*) ;;
  *) echo 'unexpected temporary path' >&2; exit 1 ;;
esac
trap 'rm -rf -- "$temporary_root"' EXIT HUP INT TERM

driver="$temporary_root/remove-tree.sh"
fixture="$temporary_root/BrewMDMDaemon.app"
/bin/mkdir -p "$fixture/Contents/MacOS"
/usr/bin/touch "$fixture/Contents/MacOS/brewmdmd"

/usr/bin/sed -n '/^remove_daemon_bundle_and_prove_absent() {$/,/^}$/p' \
    "$repo_root/Installer/brewmdm-uninstall" \
    | /usr/bin/sed "s|/Library/Application Support/BrewMDM/BrewMDMDaemon.app|$fixture|g" \
    > "$driver"
test -s "$driver"
/bin/chmod 700 "$driver"
printf '%s\n' 'remove_daemon_bundle_and_prove_absent' >> "$driver"

/bin/sh "$driver"
test ! -e "$fixture"
test ! -L "$fixture"

echo 'uninstaller bundle removal passed'
