#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
protocol_root=${BREWMDM_PROTOCOL_ROOT:-$("$repo_root/Scripts/resolve-protocol-root.sh")}
temporary_directory=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/brewmdm-product-identifiers.XXXXXX")
trap 'status=$?; /bin/rm -rf -- "$temporary_directory"; exit "$status"' EXIT HUP INT TERM

release_artifacts="$temporary_directory/release-artifacts"
package_root="$temporary_directory/package-root"
/bin/mkdir -p "$release_artifacts"
for executable in \
    brewmdmd \
    brewmdm-containment \
    BrewMDM \
    brewmdm-user-agent \
    brewmdm-install-lifecycle \
    brewmdm-endpoint-apply \
    brewmdm-root-helper \
    brewmdm-cli
do
    /usr/bin/printf '#!/bin/sh\nexit 0\n' > "$release_artifacts/$executable"
done

BREWMDM_RELEASE_ARTIFACTS="$release_artifacts" \
BREWMDM_PACKAGE_ROOT="$package_root" \
BREWMDM_VERSION=1.2.3 \
BREWMDM_BUILD_VARIANT=production \
BREWMDM_PRODUCT_IDENTIFIER_PREFIX=app.brewmdm \
BREWMDM_CONTAINMENT_RUNTIME_LIMITS="$protocol_root/schema/homebrew-containment-runtime-limits.v1.json" \
BREWMDM_ENDPOINT_UPDATE_APPLY_LIMITS="$protocol_root/schema/endpoint-update-apply-limits.v1.json" \
    "$repo_root/Packaging/stage-package-root.sh"

for suffix in daemon apply containment root-helper
do
    plist="$package_root/Library/LaunchDaemons/app.brewmdm.$suffix.plist"
    test -f "$plist"
    test "$(/usr/bin/plutil -extract Label raw -o - "$plist")" = "app.brewmdm.$suffix"
done
test "$(/usr/bin/plutil -extract Label raw -o - "$package_root/Library/LaunchAgents/app.brewmdm.user-agent.plist")" = \
    app.brewmdm.user-agent
test -x "$package_root/Library/PrivilegedHelperTools/app.brewmdm.root-helper"

uninstaller="$package_root/Library/Application Support/BrewMDM/brewmdm-uninstall"
/usr/bin/grep -F 'for suffix in apply containment root-helper daemon' "$uninstaller" >/dev/null
/usr/bin/grep -F 'for suffix in root-helper daemon containment apply' "$uninstaller" >/dev/null

# Production is the refusal case: a staged production product must contain no
# test-namespace literal in any filename or file content.
if /usr/bin/find "$package_root" -print | /usr/bin/grep -F 'uk.brewmdm' >/dev/null; then
    exit 1
fi
if /usr/bin/grep -R -a -F 'uk.brewmdm' "$package_root" >/dev/null; then
    exit 1
fi
