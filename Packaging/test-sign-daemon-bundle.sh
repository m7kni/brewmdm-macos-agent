#!/bin/sh
set -eu

: "${BREWMDM_DAEMON_PROVISIONING_PROFILE:?set BREWMDM_DAEMON_PROVISIONING_PROFILE}"

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
temporary_root=$(mktemp -d "${TMPDIR:-/tmp}/brewmdm-daemon-signing-test.XXXXXX")
case "$temporary_root" in
  "${TMPDIR:-/tmp}"/brewmdm-daemon-signing-test.*) ;;
  *) echo 'unexpected temporary path' >&2; exit 1 ;;
esac
trap 'rm -rf -- "$temporary_root"' EXIT HUP INT TERM

package_root="$temporary_root/root"
signed_entitlements="$temporary_root/signed-entitlements.plist"
release_artifacts=$(/usr/bin/swift build -c release --show-bin-path)
mkdir "$package_root"

BREWMDM_RELEASE_ARTIFACTS="$release_artifacts" \
BREWMDM_PACKAGE_ROOT="$package_root" \
BREWMDM_VERSION=0.0.0 \
    "$repo_root/Packaging/stage-package-root.sh"
BREWMDM_APPLICATION_SIGNING_IDENTITY=5FEA66BE5C6A2C256757C0DA60161B1AC6192B5E \
BREWMDM_DAEMON_BUNDLE="$package_root/Library/Application Support/BrewMDM/BrewMDMDaemon.app" \
BREWMDM_DAEMON_PROVISIONING_PROFILE="$BREWMDM_DAEMON_PROVISIONING_PROFILE" \
    "$repo_root/Packaging/sign-daemon-bundle.sh"
/usr/bin/codesign -d --xml --entitlements "$signed_entitlements" \
    "$package_root/Library/Application Support/BrewMDM/BrewMDMDaemon.app"
test "$(/usr/libexec/PlistBuddy -c 'Print :keychain-access-groups:0' "$signed_entitlements")" = \
    D3CJ67Z95V.uk.brewmdm.daemon
if /usr/libexec/PlistBuddy -c 'Print :keychain-access-groups:1' "$signed_entitlements" >/dev/null 2>&1; then
    exit 1
fi

echo 'daemon signing entitlement test passed'
