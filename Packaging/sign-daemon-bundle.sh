#!/bin/sh
# shellcheck disable=SC2086 # brewmdm_keychain_option is deliberately word-split
set -eu

: "${BREWMDM_APPLICATION_SIGNING_IDENTITY:?set BREWMDM_APPLICATION_SIGNING_IDENTITY}"
: "${BREWMDM_CONTAINMENT_BUNDLE:?set BREWMDM_CONTAINMENT_BUNDLE}"
: "${BREWMDM_DAEMON_BUNDLE:?set BREWMDM_DAEMON_BUNDLE}"
: "${BREWMDM_DAEMON_PROVISIONING_PROFILE:?set BREWMDM_DAEMON_PROVISIONING_PROFILE}"
: "${BREWMDM_PRODUCT_IDENTIFIER_PREFIX:?set BREWMDM_PRODUCT_IDENTIFIER_PREFIX}"

# Both bundle signings below contact Apple's timestamp server. Retry that one
# failure and nothing else - see Packaging/timestamped-signing.sh.
. "$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)/timestamped-signing.sh"

# Optional, mirrors build-package.sh: point codesign at an explicit keychain
# instead of the ambient search list, which a launchd-managed runner does not
# reliably see. Unset for local builds.
brewmdm_keychain_option=""
if [ -n "${BREWMDM_SIGNING_KEYCHAIN:-}" ]; then
    test -f "$BREWMDM_SIGNING_KEYCHAIN"
    case $BREWMDM_SIGNING_KEYCHAIN in
        *[[:space:]]*) exit 64 ;;
    esac
    brewmdm_keychain_option="--keychain $BREWMDM_SIGNING_KEYCHAIN"
fi

expected_identity='6CFC85F26110798A6C6F16AABA6D1797C4B90D2D'
expected_certificate_sha256='FF18BDE98AB70EAC327FF39F7BCC55E775C1D89D662CB774F1B042B4E62D03C0'
expected_team_identifier='YU65KTP3N8'
expected_application_identifier="$expected_team_identifier.$BREWMDM_PRODUCT_IDENTIFIER_PREFIX.daemon"
profile_keychain_access_group="$expected_team_identifier.*"
expected_keychain_access_group="$expected_application_identifier"

test "$BREWMDM_APPLICATION_SIGNING_IDENTITY" = "$expected_identity"
test -d "$BREWMDM_CONTAINMENT_BUNDLE"
test -f "$BREWMDM_CONTAINMENT_BUNDLE/Contents/Info.plist"
test -f "$BREWMDM_CONTAINMENT_BUNDLE/Contents/MacOS/brewmdm-containment"
test -d "$BREWMDM_DAEMON_BUNDLE"
test -f "$BREWMDM_DAEMON_BUNDLE/Contents/MacOS/brewmdmd"
test ! -e "$BREWMDM_DAEMON_BUNDLE/Contents/MacOS/brewmdm-containment"
test -f "$BREWMDM_DAEMON_PROVISIONING_PROFILE"

temporary_directory=$(mktemp -d "${TMPDIR:-/tmp}/brewmdm-daemon-signing.XXXXXX")
trap 'rm -rf -- "$temporary_directory"' EXIT HUP INT TERM
profile_plist="$temporary_directory/profile.plist"
containment_profile_plist="$temporary_directory/containment-profile.plist"
entitlements="$temporary_directory/entitlements.plist"
signed_entitlements="$temporary_directory/signed-entitlements.plist"
containment_signed_entitlements="$temporary_directory/containment-signed-entitlements.plist"
certificate_prefix="$temporary_directory/certificate"
containment_certificate_prefix="$temporary_directory/containment-certificate"

# security cms -D imports the profile's certificates into a keychain as a side
# effect and fails with "cert import failed: Write permissions error" on a
# headless runner whose service account has no usable keychain. openssl decodes
# the same CMS blob to byte-identical output with no keychain involved, on both
# Apple's LibreSSL and OpenSSL 3. The plist assertions below are unchanged and
# remain the actual check on the profile's contents.
/usr/bin/openssl smime -inform der -verify -noverify \
    -in "$BREWMDM_DAEMON_PROVISIONING_PROFILE" > "$profile_plist" 2>/dev/null
test "$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:com.apple.application-identifier' "$profile_plist")" = "$expected_application_identifier"
test "$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:com.apple.developer.team-identifier' "$profile_plist")" = "$expected_team_identifier"
test "$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:keychain-access-groups:0' "$profile_plist")" = "$profile_keychain_access_group"
if /usr/libexec/PlistBuddy -c 'Print :Entitlements:keychain-access-groups:1' "$profile_plist" >/dev/null 2>&1; then
    exit 1
fi

/usr/libexec/PlistBuddy -c 'Print :DeveloperCertificates:0' "$profile_plist" > "$temporary_directory/profile-certificate.der"
profile_certificate_sha256=$(
    /usr/bin/openssl x509 -inform der -in "$temporary_directory/profile-certificate.der" -noout -fingerprint -sha256 \
        | /usr/bin/awk -F= '{ print $2 }' | /usr/bin/tr -d ':'
)
test "$profile_certificate_sha256" = "$expected_certificate_sha256"

/usr/bin/plutil -create xml1 "$entitlements"
/usr/libexec/PlistBuddy -c "Add :com.apple.application-identifier string $expected_application_identifier" "$entitlements"
/usr/libexec/PlistBuddy -c "Add :com.apple.developer.team-identifier string $expected_team_identifier" "$entitlements"
/usr/libexec/PlistBuddy -c 'Add :keychain-access-groups array' "$entitlements"
/usr/libexec/PlistBuddy -c "Add :keychain-access-groups:0 string $expected_keychain_access_group" "$entitlements"

/usr/bin/install -m 644 "$BREWMDM_DAEMON_PROVISIONING_PROFILE" \
    "$BREWMDM_DAEMON_BUNDLE/Contents/embedded.provisionprofile"
/usr/bin/install -m 644 "$BREWMDM_DAEMON_PROVISIONING_PROFILE" \
    "$BREWMDM_CONTAINMENT_BUNDLE/Contents/embedded.provisionprofile"
cmp -s "$BREWMDM_DAEMON_BUNDLE/Contents/embedded.provisionprofile" \
    "$BREWMDM_CONTAINMENT_BUNDLE/Contents/embedded.provisionprofile"
/usr/bin/openssl smime -inform der -verify -noverify \
    -in "$BREWMDM_CONTAINMENT_BUNDLE/Contents/embedded.provisionprofile" \
    > "$containment_profile_plist" 2>/dev/null
/usr/libexec/PlistBuddy -c 'Print :DeveloperCertificates:0' \
    "$containment_profile_plist" > "$temporary_directory/containment-profile-certificate.der"
containment_profile_certificate_sha256=$(
    /usr/bin/openssl x509 -inform der \
        -in "$temporary_directory/containment-profile-certificate.der" \
        -noout -fingerprint -sha256 \
        | /usr/bin/awk -F= '{ print $2 }' | /usr/bin/tr -d ':'
)
test "$containment_profile_certificate_sha256" = "$expected_certificate_sha256"
brewmdm_run_timestamped_signing \
    /usr/bin/codesign --force --options runtime --timestamp \
    $brewmdm_keychain_option \
    --identifier "$BREWMDM_PRODUCT_IDENTIFIER_PREFIX.containment" \
    --entitlements "$entitlements" \
    --sign "$BREWMDM_APPLICATION_SIGNING_IDENTITY" \
    "$BREWMDM_CONTAINMENT_BUNDLE"
/usr/bin/codesign --verify --strict --verbose=4 "$BREWMDM_CONTAINMENT_BUNDLE"
test "$(/usr/bin/codesign -d --verbose=4 "$BREWMDM_CONTAINMENT_BUNDLE" 2>&1 | /usr/bin/sed -n 's/^Identifier=//p')" = "$BREWMDM_PRODUCT_IDENTIFIER_PREFIX.containment"
/usr/bin/codesign -d --xml --entitlements "$containment_signed_entitlements" \
    "$BREWMDM_CONTAINMENT_BUNDLE"
test "$(/usr/libexec/PlistBuddy -c 'Print :com.apple.application-identifier' "$containment_signed_entitlements")" = "$expected_application_identifier"
test "$(/usr/libexec/PlistBuddy -c 'Print :com.apple.developer.team-identifier' "$containment_signed_entitlements")" = "$expected_team_identifier"
test "$(/usr/libexec/PlistBuddy -c 'Print :keychain-access-groups:0' "$containment_signed_entitlements")" = "$expected_keychain_access_group"
if /usr/libexec/PlistBuddy -c 'Print :keychain-access-groups:1' "$containment_signed_entitlements" >/dev/null 2>&1; then
    exit 1
fi
/usr/bin/codesign -d --extract-certificates="$containment_certificate_prefix" \
    "$BREWMDM_CONTAINMENT_BUNDLE"
containment_certificate_sha256=$(
    /usr/bin/openssl x509 -inform der -in "${containment_certificate_prefix}0" -noout -fingerprint -sha256 \
        | /usr/bin/awk -F= '{ print $2 }' | /usr/bin/tr -d ':'
)
test "$containment_certificate_sha256" = "$expected_certificate_sha256"
brewmdm_run_timestamped_signing \
    /usr/bin/codesign --force --options runtime --timestamp \
    $brewmdm_keychain_option \
    --identifier "$BREWMDM_PRODUCT_IDENTIFIER_PREFIX.daemon" \
    --entitlements "$entitlements" \
    --sign "$BREWMDM_APPLICATION_SIGNING_IDENTITY" \
    "$BREWMDM_DAEMON_BUNDLE"
/usr/bin/codesign --verify --deep --strict --verbose=4 "$BREWMDM_DAEMON_BUNDLE"
test "$(/usr/bin/codesign -d --verbose=4 "$BREWMDM_DAEMON_BUNDLE" 2>&1 | /usr/bin/sed -n 's/^Identifier=//p')" = "$BREWMDM_PRODUCT_IDENTIFIER_PREFIX.daemon"
/usr/bin/codesign -d --xml --entitlements "$signed_entitlements" "$BREWMDM_DAEMON_BUNDLE"
test "$(/usr/libexec/PlistBuddy -c 'Print :com.apple.application-identifier' "$signed_entitlements")" = "$expected_application_identifier"
test "$(/usr/libexec/PlistBuddy -c 'Print :com.apple.developer.team-identifier' "$signed_entitlements")" = "$expected_team_identifier"
test "$(/usr/libexec/PlistBuddy -c 'Print :keychain-access-groups:0' "$signed_entitlements")" = "$expected_keychain_access_group"
if /usr/libexec/PlistBuddy -c 'Print :keychain-access-groups:1' "$signed_entitlements" >/dev/null 2>&1; then
    exit 1
fi
/usr/bin/codesign -d --extract-certificates="$certificate_prefix" "$BREWMDM_DAEMON_BUNDLE"
signed_certificate_sha256=$(
    /usr/bin/openssl x509 -inform der -in "${certificate_prefix}0" -noout -fingerprint -sha256 \
        | /usr/bin/awk -F= '{ print $2 }' | /usr/bin/tr -d ':'
)
test "$signed_certificate_sha256" = "$expected_certificate_sha256"
