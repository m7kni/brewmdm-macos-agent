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
rejected_package_root="$temporary_root/rejected-root"
signed_entitlements="$temporary_root/signed-entitlements.plist"
containment_signed_entitlements="$temporary_root/containment-signed-entitlements.plist"
BREWMDM_BUILD_VARIANT=test /usr/bin/swift build -c release
release_artifacts=$(BREWMDM_BUILD_VARIANT=test /usr/bin/swift build -c release --show-bin-path | /usr/bin/tail -n 1)
protocol_root=$("$repo_root/Scripts/resolve-protocol-root.sh")
mkdir "$package_root"

if BREWMDM_RELEASE_ARTIFACTS="$release_artifacts" \
BREWMDM_PACKAGE_ROOT="$rejected_package_root" \
BREWMDM_VERSION=0.0.0 \
BREWMDM_BUILD_VARIANT=test \
BREWMDM_PRODUCT_IDENTIFIER_PREFIX=app.brewmdm \
BREWMDM_ENDPOINT_UPDATE_APPLY_LIMITS="$protocol_root/schema/endpoint-update-apply-limits.v1.json" \
BREWMDM_CONTAINMENT_RUNTIME_LIMITS="$protocol_root/schema/homebrew-containment-runtime-limits.v1.json" \
    "$repo_root/Packaging/stage-package-root.sh" >/dev/null 2>&1; then
    echo 'test variant accepted production product identifier prefix' >&2
    exit 1
fi

BREWMDM_RELEASE_ARTIFACTS="$release_artifacts" \
BREWMDM_PACKAGE_ROOT="$package_root" \
BREWMDM_VERSION=0.0.0 \
BREWMDM_BUILD_VARIANT=test \
BREWMDM_PRODUCT_IDENTIFIER_PREFIX=uk.brewmdm \
BREWMDM_ENDPOINT_UPDATE_APPLY_LIMITS="$protocol_root/schema/endpoint-update-apply-limits.v1.json" \
BREWMDM_CONTAINMENT_RUNTIME_LIMITS="$protocol_root/schema/homebrew-containment-runtime-limits.v1.json" \
    "$repo_root/Packaging/stage-package-root.sh"
BREWMDM_APPLICATION_SIGNING_IDENTITY=6CFC85F26110798A6C6F16AABA6D1797C4B90D2D \
BREWMDM_DAEMON_BUNDLE="$package_root/Library/Application Support/BrewMDM/BrewMDMDaemon.app" \
BREWMDM_CONTAINMENT_BUNDLE="$package_root/Library/Application Support/BrewMDM/BrewMDMContainment.app" \
BREWMDM_DAEMON_PROVISIONING_PROFILE="$BREWMDM_DAEMON_PROVISIONING_PROFILE" \
BREWMDM_PRODUCT_IDENTIFIER_PREFIX=uk.brewmdm \
    "$repo_root/Packaging/sign-daemon-bundle.sh"
/usr/bin/codesign -d --xml --entitlements "$signed_entitlements" \
    "$package_root/Library/Application Support/BrewMDM/BrewMDMDaemon.app"
test "$(/usr/libexec/PlistBuddy -c 'Print :keychain-access-groups:0' "$signed_entitlements")" = \
    YU65KTP3N8.uk.brewmdm.daemon
if /usr/libexec/PlistBuddy -c 'Print :keychain-access-groups:1' "$signed_entitlements" >/dev/null 2>&1; then
    exit 1
fi
/usr/bin/codesign -d --xml --entitlements "$containment_signed_entitlements" \
    "$package_root/Library/Application Support/BrewMDM/BrewMDMContainment.app"
test "$(/usr/libexec/PlistBuddy -c 'Print :com.apple.application-identifier' "$containment_signed_entitlements")" = \
    YU65KTP3N8.uk.brewmdm.daemon
test "$(/usr/libexec/PlistBuddy -c 'Print :com.apple.developer.team-identifier' "$containment_signed_entitlements")" = \
    YU65KTP3N8
test "$(/usr/libexec/PlistBuddy -c 'Print :keychain-access-groups:0' "$containment_signed_entitlements")" = \
    YU65KTP3N8.uk.brewmdm.daemon
if /usr/libexec/PlistBuddy -c 'Print :keychain-access-groups:1' "$containment_signed_entitlements" >/dev/null 2>&1; then
    exit 1
fi
test -f "$package_root/Library/Application Support/BrewMDM/BrewMDMContainment.app/Contents/embedded.provisionprofile"
cmp -s "$BREWMDM_DAEMON_PROVISIONING_PROFILE" \
    "$package_root/Library/Application Support/BrewMDM/BrewMDMContainment.app/Contents/embedded.provisionprofile"

echo 'daemon signing entitlement test passed'
