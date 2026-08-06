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
daemon_fixture="$temporary_root/BrewMDMDaemon.app"
containment_fixture="$temporary_root/BrewMDMContainment.app"
app_fixture="$temporary_root/BrewMDM.app"
/bin/mkdir -p \
    "$daemon_fixture/Contents/MacOS" \
    "$containment_fixture/Contents/MacOS" \
    "$app_fixture/Contents/MacOS"
/usr/bin/touch "$daemon_fixture/Contents/MacOS/brewmdmd"
/usr/bin/touch "$containment_fixture/Contents/MacOS/brewmdm-containment"
/usr/bin/touch "$app_fixture/Contents/MacOS/BrewMDM"

/usr/bin/sed -n '/^remove_daemon_bundle_and_prove_absent() {$/,/^}$/p' \
    "$repo_root/Installer/brewmdm-uninstall" \
    | /usr/bin/sed "s|/Library/Application Support/BrewMDM/BrewMDMDaemon.app|$daemon_fixture|g" \
    > "$driver"
/usr/bin/sed -n '/^remove_containment_bundle_and_prove_absent() {$/,/^}$/p' \
    "$repo_root/Installer/brewmdm-uninstall" \
    | /usr/bin/sed "s|/Library/Application Support/BrewMDM/BrewMDMContainment.app|$containment_fixture|g" \
    >> "$driver"
/usr/bin/sed -n '/^remove_app_bundle_and_prove_absent() {$/,/^}$/p' \
    "$repo_root/Installer/brewmdm-uninstall" \
    | /usr/bin/sed "s|/Applications/BrewMDM.app|$app_fixture|g" \
    >> "$driver"
test -s "$driver"
/bin/chmod 700 "$driver"
printf '%s\n' 'remove_daemon_bundle_and_prove_absent' >> "$driver"
printf '%s\n' 'remove_containment_bundle_and_prove_absent' >> "$driver"
printf '%s\n' 'remove_app_bundle_and_prove_absent' >> "$driver"

/bin/sh "$driver"
test ! -e "$daemon_fixture"
test ! -L "$daemon_fixture"
test ! -e "$containment_fixture"
test ! -L "$containment_fixture"
test ! -e "$app_fixture"
test ! -L "$app_fixture"

echo 'uninstaller bundle removal passed'
