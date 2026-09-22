#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
temporary_root=$(mktemp -d "${TMPDIR:-/tmp}/brewmdm-preinstall.XXXXXX")
trap 'rm -rf -- "$temporary_root"' EXIT HUP INT TERM

fake_sw_vers="$temporary_root/sw_vers"
fake_logger="$temporary_root/logger"
fake_pkgutil="$temporary_root/pkgutil"
printf '#!/bin/sh\nprintf "%%s\\n" "${BREWMDM_TEST_MACOS_VERSION:?}"\n' > "$fake_sw_vers"
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >&2\n' > "$fake_logger"
printf '#!/bin/sh\nexit 2\n' > "$fake_pkgutil"
chmod 700 "$fake_sw_vers" "$fake_logger" "$fake_pkgutil"

sed \
    -e "s|/usr/bin/id -u|printf 0|g" \
    -e "s|/usr/bin/sw_vers|$fake_sw_vers|g" \
    -e "s|/usr/bin/logger|$fake_logger|g" \
    -e "s|/usr/sbin/pkgutil|$fake_pkgutil|g" \
    -e 's|__BREWMDM_BUILD_VARIANT__|test|g' \
    -e 's|__BREWMDM_PRODUCT_IDENTIFIER_PREFIX__|uk.brewmdm|g' \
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
