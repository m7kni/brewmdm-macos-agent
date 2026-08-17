#!/bin/sh
set -eu

: "${BREWMDM_RELEASE_PACKAGE:?set BREWMDM_RELEASE_PACKAGE}"
: "${BREWMDM_ENDPOINT_UPDATE_LIMITS:?set BREWMDM_ENDPOINT_UPDATE_LIMITS}"

validate_only=false
case "$#" in
    0) ;;
    1)
        test "$1" = --validate-size
        validate_only=true
        ;;
    *) exit 1 ;;
esac

test -f "$BREWMDM_RELEASE_PACKAGE"
test -f "$BREWMDM_ENDPOINT_UPDATE_LIMITS"
minimum_package_size=$(
    /usr/bin/plutil -extract minimumPackageSizeBytes raw -o - \
        "$BREWMDM_ENDPOINT_UPDATE_LIMITS"
)
maximum_package_size=$(
    /usr/bin/plutil -extract maximumPackageSizeBytes raw -o - \
        "$BREWMDM_ENDPOINT_UPDATE_LIMITS"
)
case "$minimum_package_size:$maximum_package_size" in
    *[!0-9:]*|:*|*:) exit 1 ;;
esac
test "$minimum_package_size" -le "$maximum_package_size"
byte_size=$(/usr/bin/stat -f '%z' "$BREWMDM_RELEASE_PACKAGE")
test "$byte_size" -ge "$minimum_package_size"
test "$byte_size" -le "$maximum_package_size"

if $validate_only; then
    exit 0
fi

: "${BREWMDM_VERSION:?set BREWMDM_VERSION}"
: "${BREWMDM_BUILD_VARIANT:?set BREWMDM_BUILD_VARIANT}"
: "${BREWMDM_PRODUCT_IDENTIFIER_PREFIX:?set BREWMDM_PRODUCT_IDENTIFIER_PREFIX}"
: "${BREWMDM_SOURCE_REVISION:?set BREWMDM_SOURCE_REVISION}"
: "${BREWMDM_BUILD_TIMESTAMP:?set BREWMDM_BUILD_TIMESTAMP}"
case "$BREWMDM_SOURCE_REVISION" in
    *[!0-9a-f]*|'') exit 1 ;;
esac
test "${#BREWMDM_SOURCE_REVISION}" -eq 40
case "$BREWMDM_BUILD_TIMESTAMP" in
    ????-??-??T??:??:??Z) ;;
    *) exit 1 ;;
esac
case "$BREWMDM_BUILD_VARIANT" in
    test) test "$BREWMDM_PRODUCT_IDENTIFIER_PREFIX" = "uk.brewmdm" ;;
    production) test "$BREWMDM_PRODUCT_IDENTIFIER_PREFIX" = "app.brewmdm" ;;
    *) exit 1 ;;
esac
package_identifier="$BREWMDM_PRODUCT_IDENTIFIER_PREFIX.agent.$BREWMDM_BUILD_VARIANT"
package_version="$BREWMDM_VERSION-$BREWMDM_BUILD_VARIANT"

package_directory=$(CDPATH= cd -- "$(dirname -- "$BREWMDM_RELEASE_PACKAGE")" && pwd)
package_filename=$(basename -- "$BREWMDM_RELEASE_PACKAGE")
case "$package_filename" in
    *[!A-Za-z0-9._-]*|'') exit 1 ;;
esac

digest=$(/usr/bin/shasum -a 256 "$BREWMDM_RELEASE_PACKAGE" | /usr/bin/awk '{ print $1 }')
sidecar="$BREWMDM_RELEASE_PACKAGE.sha256"
provenance="$BREWMDM_RELEASE_PACKAGE.provenance.json"
temporary_directory=$(mktemp -d "$package_directory/.brewmdm-release-metadata.XXXXXX")
temporary_sidecar="$temporary_directory/package.sha256"
temporary_provenance_plist="$temporary_directory/provenance.plist"
temporary_provenance="$temporary_directory/provenance.json"
trap 'rm -rf -- "$temporary_directory"' EXIT HUP INT TERM

printf '%s  %s\n' "$digest" "$package_filename" > "$temporary_sidecar"

/usr/bin/plutil -create xml1 "$temporary_provenance_plist"
/usr/bin/plutil -insert schemaVersion -string brewmdm.release-provenance/v1 "$temporary_provenance_plist"
/usr/bin/plutil -insert package -dictionary "$temporary_provenance_plist"
/usr/bin/plutil -insert package.filename -string "$package_filename" "$temporary_provenance_plist"
/usr/bin/plutil -insert package.identifier -string "$package_identifier" "$temporary_provenance_plist"
/usr/bin/plutil -insert package.version -string "$package_version" "$temporary_provenance_plist"
/usr/bin/plutil -insert package.sha256 -string "$digest" "$temporary_provenance_plist"
/usr/bin/plutil -insert package.byteSize -integer "$byte_size" "$temporary_provenance_plist"
/usr/bin/plutil -insert source -dictionary "$temporary_provenance_plist"
/usr/bin/plutil -insert source.repository -string m7kni/brewmdm-macos-agent "$temporary_provenance_plist"
/usr/bin/plutil -insert source.revision -string "$BREWMDM_SOURCE_REVISION" "$temporary_provenance_plist"
/usr/bin/plutil -insert build -dictionary "$temporary_provenance_plist"
/usr/bin/plutil -insert build.timestamp -string "$BREWMDM_BUILD_TIMESTAMP" "$temporary_provenance_plist"
/usr/bin/plutil -insert build.variant -string "$BREWMDM_BUILD_VARIANT" "$temporary_provenance_plist"
/usr/bin/plutil -convert json -o "$temporary_provenance" "$temporary_provenance_plist"

/bin/mv -f -- "$temporary_sidecar" "$sidecar"
/bin/mv -f -- "$temporary_provenance" "$provenance"
/bin/rm -f -- "$temporary_provenance_plist"
/bin/rmdir "$temporary_directory"
trap - EXIT HUP INT TERM
