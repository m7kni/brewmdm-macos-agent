#!/bin/sh
# shellcheck disable=SC2086 # brewmdm_keychain_option is deliberately word-split
set -eu

: "${BREWMDM_VERSION:?set BREWMDM_VERSION}"
: "${BREWMDM_BUILD_VARIANT:?set BREWMDM_BUILD_VARIANT}"
: "${BREWMDM_SIGNING_IDENTITY:?set BREWMDM_SIGNING_IDENTITY}"
: "${BREWMDM_APPLICATION_SIGNING_IDENTITY:?set BREWMDM_APPLICATION_SIGNING_IDENTITY}"
: "${BREWMDM_DAEMON_PROVISIONING_PROFILE:?set BREWMDM_DAEMON_PROVISIONING_PROFILE}"
: "${BREWMDM_NOTARY_KEY:?set BREWMDM_NOTARY_KEY}"
: "${BREWMDM_NOTARY_KEY_ID:?set BREWMDM_NOTARY_KEY_ID}"
: "${BREWMDM_NOTARY_ISSUER:?set BREWMDM_NOTARY_ISSUER}"
: "${BREWMDM_RELEASE_ARTIFACTS:?set BREWMDM_RELEASE_ARTIFACTS}"
: "${BREWMDM_PACKAGE_ROOT:?set BREWMDM_PACKAGE_ROOT}"

# Optional. When set, every signing tool is pointed at this keychain explicitly
# instead of relying on the ambient search list. A launchd-managed CI runner does
# not reliably see a search list set by an earlier command, and the failure is
# reported as "no identity found" rather than as a lookup problem. Unset for local
# builds, where the operator's own keychain is correct.
brewmdm_keychain_option=""
if [ -n "${BREWMDM_SIGNING_KEYCHAIN:-}" ]; then
    test -f "$BREWMDM_SIGNING_KEYCHAIN"
    case $BREWMDM_SIGNING_KEYCHAIN in
        *[[:space:]]*) exit 64 ;;
    esac
    brewmdm_keychain_option="--keychain $BREWMDM_SIGNING_KEYCHAIN"
fi
: "${BREWMDM_PACKAGE_OUTPUT:?set BREWMDM_PACKAGE_OUTPUT}"
: "${BREWMDM_SOURCE_REVISION:?set BREWMDM_SOURCE_REVISION}"
: "${BREWMDM_BUILD_TIMESTAMP:?set BREWMDM_BUILD_TIMESTAMP}"
: "${BREWMDM_ENDPOINT_UPDATE_LIMITS:?set BREWMDM_ENDPOINT_UPDATE_LIMITS}"
: "${BREWMDM_CONTAINMENT_RUNTIME_LIMITS:?set BREWMDM_CONTAINMENT_RUNTIME_LIMITS}"

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
# Every signing call below contacts Apple's timestamp server. Retry that one
# failure and nothing else - see Packaging/timestamped-signing.sh.
. "$repo_root/Packaging/timestamped-signing.sh"
endpoint_update_limits_directory=$(
    CDPATH= cd -- "$(dirname -- "$BREWMDM_ENDPOINT_UPDATE_LIMITS")" && pwd
)
endpoint_update_apply_limits="$endpoint_update_limits_directory/endpoint-update-apply-limits.v1.json"
test -f "$endpoint_update_apply_limits"
case "$BREWMDM_BUILD_VARIANT" in
    test|production) ;;
    *) exit 64 ;;
esac
package_version="$BREWMDM_VERSION-$BREWMDM_BUILD_VARIANT"
component_pkg="$BREWMDM_PACKAGE_OUTPUT/BrewMDMAgent.pkg"
distribution="$BREWMDM_PACKAGE_OUTPUT/Distribution.xml"

/bin/mkdir -p "$BREWMDM_PACKAGE_OUTPUT"
compiled_variant_directory=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/brewmdm-compiled-variant.XXXXXX")
case "$compiled_variant_directory" in
    "${TMPDIR:-/tmp}"/brewmdm-compiled-variant.*) ;;
    *) exit 64 ;;
esac
trap '/bin/rm -rf -- "$compiled_variant_directory"' EXIT HUP INT TERM

# The requested identifier is a shell label, not evidence of which compile-time
# branch the release artifacts took. Link a tiny query to BrewMDMBuild.o and
# ask that compiled article for its own identifier before anything is signed.
compiled_variant_query="$compiled_variant_directory/compiled-installer-package-identifier.swift"
compiled_variant_executable="$compiled_variant_directory/compiled-installer-package-identifier"
/usr/bin/printf '%s\n' \
    'import BrewMDMBuild' \
    'print("\(BrewMDMAgentBuild.variant.productIdentifierPrefix)|\(BrewMDMAgentBuild.variant.installerPackageIdentifier)")' > "$compiled_variant_query"
/usr/bin/swiftc \
    -I "$BREWMDM_RELEASE_ARTIFACTS" \
    "$compiled_variant_query" \
    "$BREWMDM_RELEASE_ARTIFACTS/BrewMDMBuild.o" \
    "$BREWMDM_RELEASE_ARTIFACTS/BrewMDMProtocol.o" \
    -o "$compiled_variant_executable"
compiled_product_identifiers=$("$compiled_variant_executable")
case "$compiled_product_identifiers" in
    *'|'*) ;;
    *) exit 65 ;;
esac
product_identifier_prefix=${compiled_product_identifiers%%|*}
compiled_package_identifier=${compiled_product_identifiers#*|}
case "$BREWMDM_BUILD_VARIANT:$product_identifier_prefix:$compiled_package_identifier" in
    test:uk.brewmdm:uk.brewmdm.agent.test) ;;
    production:app.brewmdm:app.brewmdm.agent.production) ;;
    *)
        echo "build-package: compiled product identifiers do not match requested variant" >&2
        exit 65
        ;;
esac
if [ "${compiled_package_identifier##*.}" != "$BREWMDM_BUILD_VARIANT" ]; then
    echo "build-package: compiled installer package identifier does not match requested variant" >&2
    exit 65
fi
package_identifier=$compiled_package_identifier
compiled_package_version="$BREWMDM_VERSION-${compiled_package_identifier##*.}"
if [ "$package_version" != "$compiled_package_version" ]; then
    echo "build-package: compiled package version $compiled_package_version does not match requested $package_version" >&2
    exit 65
fi
package_version=$compiled_package_version
product_pkg="$BREWMDM_PACKAGE_OUTPUT/BrewMDM-$package_version.pkg"

package_scripts=$(/usr/bin/mktemp -d "$BREWMDM_PACKAGE_OUTPUT/package-scripts.XXXXXX")
case "$package_scripts" in
    "$BREWMDM_PACKAGE_OUTPUT"/package-scripts.*) ;;
    *) exit 64 ;;
esac
trap '/bin/rm -rf -- "$compiled_variant_directory" "$package_scripts"' EXIT HUP INT TERM
/usr/bin/sed \
    -e "s/__BREWMDM_BUILD_VARIANT__/$BREWMDM_BUILD_VARIANT/g" \
    -e "s/__BREWMDM_PRODUCT_IDENTIFIER_PREFIX__/$product_identifier_prefix/g" \
    "$repo_root/Installer/preinstall" \
    > "$package_scripts/preinstall"
/usr/bin/sed "s/__BREWMDM_PRODUCT_IDENTIFIER_PREFIX__/$product_identifier_prefix/g" \
    "$repo_root/Installer/postinstall" > "$package_scripts/postinstall"
/bin/chmod 755 "$package_scripts/preinstall" "$package_scripts/postinstall"
if /usr/bin/grep -F '__BREWMDM_BUILD_VARIANT__' "$package_scripts/preinstall" >/dev/null; then
    exit 65
fi
BREWMDM_RELEASE_ARTIFACTS="$BREWMDM_RELEASE_ARTIFACTS" \
BREWMDM_PACKAGE_ROOT="$BREWMDM_PACKAGE_ROOT" \
BREWMDM_VERSION="$BREWMDM_VERSION" \
BREWMDM_BUILD_VARIANT="$BREWMDM_BUILD_VARIANT" \
BREWMDM_PRODUCT_IDENTIFIER_PREFIX="$product_identifier_prefix" \
BREWMDM_ENDPOINT_UPDATE_APPLY_LIMITS="$endpoint_update_apply_limits" \
BREWMDM_CONTAINMENT_RUNTIME_LIMITS="$BREWMDM_CONTAINMENT_RUNTIME_LIMITS" \
    "$repo_root/Packaging/stage-package-root.sh"
/usr/bin/sed \
    -e "s/__BREWMDM_PACKAGE_IDENTIFIER__/$package_identifier/g" \
    -e "s/__BREWMDM_PACKAGE_VERSION__/$package_version/g" \
    "$repo_root/Packaging/Distribution.xml" > "$distribution"

sign_payload() {
    executable=$1
    identifier=$2
    test -f "$executable"
    brewmdm_run_timestamped_signing \
        /usr/bin/codesign --force --options runtime --timestamp \
        --identifier "$identifier" \
        $brewmdm_keychain_option \
        --sign "$BREWMDM_APPLICATION_SIGNING_IDENTITY" "$executable"
    /usr/bin/codesign --verify --strict --verbose=4 "$executable"
    test "$(/usr/bin/codesign -d --verbose=4 "$executable" 2>&1 | /usr/bin/sed -n 's/^Identifier=//p')" = "$identifier"
}

sign_app_bundle() {
    bundle=$1
    test -d "$bundle"
    test -f "$bundle/Contents/MacOS/BrewMDM"
    test -f "$bundle/Contents/Resources/BrewMDMApp.icns"
    test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIconFile' "$bundle/Contents/Info.plist")" = BrewMDMApp
    test "$(/usr/libexec/PlistBuddy -c 'Print :LSUIElement' "$bundle/Contents/Info.plist")" = true
    test ! -e "$bundle/Contents/embedded.provisionprofile"
    brewmdm_run_timestamped_signing \
        /usr/bin/codesign --force --options runtime --timestamp \
        --identifier "$product_identifier_prefix.app" \
        $brewmdm_keychain_option \
        --sign "$BREWMDM_APPLICATION_SIGNING_IDENTITY" "$bundle"
    /usr/bin/codesign --verify --strict --verbose=4 "$bundle"
    test "$(/usr/bin/codesign -d --verbose=4 "$bundle" 2>&1 | /usr/bin/sed -n 's/^Identifier=//p')" = "$product_identifier_prefix.app"
    signed_entitlements="$BREWMDM_PACKAGE_OUTPUT/BrewMDMApp-entitlements.plist"
    /usr/bin/codesign -d --xml --entitlements "$signed_entitlements" "$bundle"
    if /usr/libexec/PlistBuddy -c 'Print :keychain-access-groups' "$signed_entitlements" >/dev/null 2>&1; then
        exit 1
    fi
}

printf '%s\n' '[release-package] Sign agent package payload'
BREWMDM_APPLICATION_SIGNING_IDENTITY="$BREWMDM_APPLICATION_SIGNING_IDENTITY" \
BREWMDM_SIGNING_KEYCHAIN="${BREWMDM_SIGNING_KEYCHAIN:-}" \
BREWMDM_DAEMON_BUNDLE="$BREWMDM_PACKAGE_ROOT/Library/Application Support/BrewMDM/BrewMDMDaemon.app" \
BREWMDM_CONTAINMENT_BUNDLE="$BREWMDM_PACKAGE_ROOT/Library/Application Support/BrewMDM/BrewMDMContainment.app" \
BREWMDM_DAEMON_PROVISIONING_PROFILE="$BREWMDM_DAEMON_PROVISIONING_PROFILE" \
BREWMDM_PRODUCT_IDENTIFIER_PREFIX="$product_identifier_prefix" \
    "$repo_root/Packaging/sign-daemon-bundle.sh"
sign_app_bundle "$BREWMDM_PACKAGE_ROOT/Applications/BrewMDM.app"
sign_payload "$BREWMDM_PACKAGE_ROOT/Library/Application Support/BrewMDM/brewmdm-user-agent" "$product_identifier_prefix.user-agent"
sign_payload "$BREWMDM_PACKAGE_ROOT/Library/Application Support/BrewMDM/brewmdm-install-lifecycle" "$product_identifier_prefix.install-lifecycle"
sign_payload "$BREWMDM_PACKAGE_ROOT/Library/Application Support/BrewMDM/brewmdm-command-observer" "$product_identifier_prefix.command-observer"
sign_payload "$BREWMDM_PACKAGE_ROOT/Library/Application Support/BrewMDM/brewmdm-endpoint-apply" "$product_identifier_prefix.endpoint-apply"
sign_payload "$BREWMDM_PACKAGE_ROOT/Library/Application Support/BrewMDM/brewmdm-script-runner" "$product_identifier_prefix.script-runner"
sign_payload "$BREWMDM_PACKAGE_ROOT/Library/PrivilegedHelperTools/$product_identifier_prefix.root-helper" "$product_identifier_prefix.root-helper"
sign_payload "$BREWMDM_PACKAGE_ROOT/usr/local/bin/brewmdm" "$product_identifier_prefix.cli"

printf '%s\n' '[release-package] Build and sign agent installer package'
brewmdm_run_timestamped_signing \
    /usr/bin/pkgbuild \
    --root "$BREWMDM_PACKAGE_ROOT" \
    --component-plist "$repo_root/Packaging/BrewMDM-components.plist" \
    --scripts "$package_scripts" \
    --identifier "$package_identifier" \
    --version "$package_version" \
    --install-location / \
    --ownership recommended \
    $brewmdm_keychain_option \
    --sign "$BREWMDM_SIGNING_IDENTITY" \
    "$component_pkg"

brewmdm_run_timestamped_signing \
    /usr/bin/productbuild \
    --distribution "$distribution" \
    --package-path "$BREWMDM_PACKAGE_OUTPUT" \
    $brewmdm_keychain_option \
    --sign "$BREWMDM_SIGNING_IDENTITY" \
    "$product_pkg"

printf '%s\n' '[release-package] Notarise agent installer package'
/usr/bin/xcrun notarytool submit "$product_pkg" \
    --key "$BREWMDM_NOTARY_KEY" \
    --key-id "$BREWMDM_NOTARY_KEY_ID" \
    --issuer "$BREWMDM_NOTARY_ISSUER" \
    --wait
printf '%s\n' '[release-package] Staple agent installer package'
/usr/bin/xcrun stapler staple "$product_pkg"
printf '%s\n' '[release-package] Assess agent installer package with Gatekeeper'
/usr/sbin/spctl --assess --type install --verbose=4 "$product_pkg"
printf '%s\n' '[release-package] Generate agent package metadata'
BREWMDM_RELEASE_PACKAGE="$product_pkg" \
BREWMDM_VERSION="$BREWMDM_VERSION" \
BREWMDM_BUILD_VARIANT="$BREWMDM_BUILD_VARIANT" \
BREWMDM_PRODUCT_IDENTIFIER_PREFIX="$product_identifier_prefix" \
BREWMDM_SOURCE_REVISION="$BREWMDM_SOURCE_REVISION" \
BREWMDM_BUILD_TIMESTAMP="$BREWMDM_BUILD_TIMESTAMP" \
BREWMDM_ENDPOINT_UPDATE_LIMITS="$BREWMDM_ENDPOINT_UPDATE_LIMITS" \
    "$repo_root/Packaging/generate-release-metadata.sh"

# The distinct preparation receipt is never an endpoint-update target. It
# carries only PackageKit scripts and the already-signed fixed lifecycle tool.
printf '%s\n' '[release-package] Build and sign Homebrew preparation package'
. "$repo_root/Packaging/homebrew-preparation-package.sh"
preparation_pkg="$BREWMDM_PACKAGE_OUTPUT/BrewMDM-Homebrew-Preparation-$package_version.pkg"
build_homebrew_preparation_package \
    "$compiled_variant_directory/preparation-scripts" \
    "$BREWMDM_PACKAGE_ROOT/Library/Application Support/BrewMDM/brewmdm-install-lifecycle" \
    "$package_identifier" "$package_version" "$preparation_pkg" \
    $brewmdm_keychain_option --sign "$BREWMDM_SIGNING_IDENTITY"
notarise_homebrew_preparation_package "$preparation_pkg"
printf '%s\n' '[release-package] Write Homebrew preparation package checksum'
(
    cd "$BREWMDM_PACKAGE_OUTPUT"
    /usr/bin/shasum -a 256 "${preparation_pkg##*/}" > "${preparation_pkg##*/}.sha256"
)
