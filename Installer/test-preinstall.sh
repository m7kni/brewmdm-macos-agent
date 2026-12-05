#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
temporary_root=$(mktemp -d "${TMPDIR:-/tmp}/brewmdm-preinstall.XXXXXX")
trap 'rm -rf -- "$temporary_root"' EXIT HUP INT TERM

fake_sw_vers="$temporary_root/sw_vers"
fake_logger="$temporary_root/logger"
fake_pkgutil="$temporary_root/pkgutil"
fake_stat="$temporary_root/stat"
homebrew_prefix="$temporary_root/homebrew"
installer_state="$temporary_root/state"
printf '#!/bin/sh\nprintf "%%s\\n" "${BREWMDM_TEST_MACOS_VERSION:?}"\n' > "$fake_sw_vers"
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >&2\n' > "$fake_logger"
printf '#!/bin/sh\nexit "${BREWMDM_TEST_PKGUTIL_STATUS:-2}"\n' > "$fake_pkgutil"
printf '#!/bin/sh\ntest -d "$3" && printf "%%s\\n" 0:0:700\n' > "$fake_stat"
chmod 700 "$fake_sw_vers" "$fake_logger" "$fake_pkgutil" "$fake_stat"

sed \
    -e "s|/usr/bin/id -u|printf 0|g" \
    -e "s|/usr/bin/sw_vers|$fake_sw_vers|g" \
    -e "s|/usr/bin/logger|$fake_logger|g" \
    -e "s|/usr/sbin/pkgutil|$fake_pkgutil|g" \
    -e 's|__BREWMDM_BUILD_VARIANT__|test|g' \
    -e 's|__BREWMDM_PRODUCT_IDENTIFIER_PREFIX__|uk.brewmdm|g' \
    -e "s|/Applications/BrewMDM.app|$temporary_root/BrewMDM.app|g" \
    -e "s|/Library/Application Support/BrewMDM/|$temporary_root/|g" \
    -e "s|/opt/homebrew|$homebrew_prefix|g" \
    -e "s|/private/var/db/brewmdm-installer|$installer_state|g" \
    -e 's|/usr/bin/install -d -o 0 -g 0 -m 700|mkdir -m 700|g' \
    -e "s|/usr/bin/stat|$fake_stat|g" \
    "$repo_root/Installer/preinstall" > "$temporary_root/preinstall"
chmod 700 "$temporary_root/preinstall"

set +e
BREWMDM_TEST_MACOS_VERSION=26.4 "$temporary_root/preinstall" ignored ignored / \
    >"$temporary_root/stdout" 2>"$temporary_root/stderr"
result=$?
set -e
if [ "$result" -ne 65 ]; then
    echo "preinstall exited $result on macOS 26.4; expected 65" >&2
    exit 1
fi
grep -F 'requires macOS 27 or later' "$temporary_root/stderr" >/dev/null

set +e
BREWMDM_TEST_MACOS_VERSION=28.0 "$temporary_root/preinstall" ignored ignored / \
    >"$temporary_root/future.stdout" 2>"$temporary_root/future.stderr"
result=$?
set -e
if [ "$result" -ne 65 ]; then
    echo "preinstall exited $result on macOS 28.0; expected later receipt preflight refusal 65" >&2
    exit 1
fi
if grep -F 'requires macOS 27 or later' "$temporary_root/future.stderr" >/dev/null; then
    echo 'preinstall rejected macOS 28.0 at the macOS 27 floor' >&2
    exit 1
fi
grep -F 'unable to inspect existing package receipts' "$temporary_root/future.stderr" >/dev/null

echo 'preinstall macOS floor policy passed'

run_homebrew_preflight() {
    BREWMDM_TEST_MACOS_VERSION=27.0 BREWMDM_TEST_PKGUTIL_STATUS=1 \
        "$temporary_root/preinstall" ignored ignored / > /dev/null 2> "$1"
}

homebrew_guidance='https://docs.brew.sh/Installation'
if run_homebrew_preflight "$temporary_root/missing-homebrew.stderr"; then
    echo 'preinstall accepted a missing Homebrew prefix' >&2
    exit 1
else
    test "$?" -eq 65
fi
test ! -e "$installer_state"
grep -F 'BrewMDM requires Homebrew.' "$temporary_root/missing-homebrew.stderr" >/dev/null
if ! grep -F "$homebrew_guidance" "$temporary_root/missing-homebrew.stderr" >/dev/null; then
    echo 'preinstall did not point the operator to the official Homebrew installer' >&2
    exit 1
fi

mkdir -p "$homebrew_prefix/bin"
: > "$homebrew_prefix/bin/brew"
run_homebrew_preflight "$temporary_root/present-homebrew.stderr"
test -d "$installer_state"
test ! -s "$temporary_root/present-homebrew.stderr"
echo 'preinstall Homebrew prerequisite policy passed'
