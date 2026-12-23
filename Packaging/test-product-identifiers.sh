#!/bin/sh
set -eu

# Under `set -e`, a bare failing `test`/command exits silently with no
# diagnostic at all -- CI then shows only "Process completed with exit
# code 1" (see Scripts/resolve-protocol-root.sh's header). Name the exact
# command and line that failed before the shell unwinds.
set -o errtrace
trap 'case $- in *e*) echo "test-product-identifiers: FAILED at line $LINENO: $BASH_COMMAND (exit $?)" >&2;; esac' ERR

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
protocol_root=${BREWMDM_PROTOCOL_ROOT:-$("$repo_root/Scripts/resolve-protocol-root.sh")}
temporary_directory=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/brewmdm-product-identifiers.XXXXXX")
trap 'status=$?; /bin/rm -rf -- "$temporary_directory"; exit "$status"' EXIT HUP INT TERM

assert_no_tree_literal() {
    literal=$1
    shift
    inventory="$temporary_directory/tree-inventory"

    if ! /usr/bin/find "$@" -print > "$inventory"; then
        echo "product identifier path scan failed" >&2
        exit 1
    fi
    set +e
    /usr/bin/grep -F "$literal" "$inventory" >/dev/null
    status=$?
    set -e
    case "$status" in
        0) echo "forbidden product identifier path found: $literal" >&2; exit 1 ;;
        1) ;;
        *) echo "product identifier path match failed (exit $status)" >&2; exit 1 ;;
    esac

    set +e
    /usr/bin/grep -R -a -F "$literal" "$@" >/dev/null
    status=$?
    set -e
    case "$status" in
        0) echo "forbidden product identifier content found: $literal" >&2; exit 1 ;;
        1) ;;
        *) echo "product identifier content scan failed (exit $status)" >&2; exit 1 ;;
    esac
}

# A missing scan root must be an error, never evidence that a forbidden
# identifier is absent.
if (assert_no_tree_literal uk.brewmdm "$temporary_directory/missing-scan-root") 2>/dev/null; then
    echo 'negative product identifier scan accepted a scan error' >&2
    exit 1
fi

product_variant_checker="$repo_root/Packaging/check-product-variant.sh"
expect_variant_refusal() {
    expected_message=$1
    shift
    set +e
    "$product_variant_checker" "$@" 2> "$temporary_directory/variant-refusal.stderr"
    status=$?
    set -e
    if [ "$status" -ne 65 ]; then
        echo "product variant check did not refuse: $expected_message (exit $status)" >&2
        exit 1
    fi
    /usr/bin/grep -F "check-product-variant: $expected_message" \
        "$temporary_directory/variant-refusal.stderr" >/dev/null
}

/usr/bin/printf 'brewmdm-build-variant:test\n' > "$temporary_directory/test-product"
/usr/bin/printf 'brewmdm-build-variant:production\n' > "$temporary_directory/production-product"
/usr/bin/printf 'no marker\n' > "$temporary_directory/unmarked-product"
/bin/cat "$temporary_directory/production-product" "$temporary_directory/test-product" \
    > "$temporary_directory/mixed-product"
"$product_variant_checker" test "$temporary_directory/test-product"
"$product_variant_checker" production "$temporary_directory/production-product"
expect_variant_refusal 'test-product is a test product, not production' \
    production "$temporary_directory/production-product" "$temporary_directory/test-product"
expect_variant_refusal 'production-product is a production product, not test' \
    test "$temporary_directory/production-product"
expect_variant_refusal 'mixed-product is a test product, not production' \
    production "$temporary_directory/mixed-product"
expect_variant_refusal 'unmarked-product carries no production variant marker' \
    production "$temporary_directory/unmarked-product"
expect_variant_refusal 'could not read ' production "$temporary_directory/missing-product"
expect_variant_refusal 'unknown variant: staging' staging "$temporary_directory/test-product"

release_artifacts="$temporary_directory/release-artifacts"
package_root="$temporary_directory/package-root"
/bin/mkdir -p "$release_artifacts"
for executable in \
    brewmdmd \
    brewmdm-containment \
    BrewMDM \
    brewmdm-user-agent \
    brewmdm-install-lifecycle \
    brewmdm-command-observer \
    brewmdm-endpoint-apply \
    brewmdm-script-runner \
    brewmdm-root-helper \
    brewmdm-cli
do
    /usr/bin/printf '#!/bin/sh\n# brewmdm-build-variant:production\nexit 0\n' > "$release_artifacts/$executable"
done

BREWMDM_RELEASE_ARTIFACTS="$release_artifacts" \
BREWMDM_PACKAGE_ROOT="$package_root" \
BREWMDM_VERSION=1.2.3 \
BREWMDM_BUILD_VARIANT=production \
BREWMDM_PRODUCT_IDENTIFIER_PREFIX=app.brewmdm \
BREWMDM_CONTAINMENT_RUNTIME_LIMITS="$protocol_root/schema/homebrew-containment-runtime-limits.v1.json" \
BREWMDM_ENDPOINT_UPDATE_APPLY_LIMITS="$protocol_root/schema/endpoint-update-apply-limits.v1.json" \
    "$repo_root/Packaging/stage-package-root.sh"

for suffix in daemon apply scripts containment root-helper
do
    plist="$package_root/Library/LaunchDaemons/app.brewmdm.$suffix.plist"
    test -f "$plist"
    test "$(/usr/bin/plutil -extract Label raw -o - "$plist")" = "app.brewmdm.$suffix"
done
test "$(/usr/bin/plutil -extract Label raw -o - "$package_root/Library/LaunchAgents/app.brewmdm.user-agent.plist")" = \
    app.brewmdm.user-agent
test -x "$package_root/Library/PrivilegedHelperTools/app.brewmdm.root-helper"

daemon_plist="$package_root/Library/LaunchDaemons/app.brewmdm.daemon.plist"
test "$(/usr/libexec/PlistBuddy -c 'Print :MachServices:app.brewmdm.daemon.status' "$daemon_plist")" = true
test "$(/usr/libexec/PlistBuddy -c 'Print :MachServices:app.brewmdm.daemon.policy-refresh' "$daemon_plist")" = true
test "$(/usr/bin/xmllint --xpath 'count(/plist/dict/key)' - <<EOF
$(/usr/bin/plutil -extract MachServices xml1 -o - "$daemon_plist")
EOF
)" = 2

root_helper_plist="$package_root/Library/LaunchDaemons/app.brewmdm.root-helper.plist"
test "$(/usr/bin/plutil -extract Program raw -o - "$root_helper_plist")" = \
    /Library/PrivilegedHelperTools/app.brewmdm.root-helper
test "$(/usr/libexec/PlistBuddy -c 'Print :MachServices:app.brewmdm.root-helper' "$root_helper_plist")" = true
test "$(/usr/libexec/PlistBuddy -c 'Print :MachServices:app.brewmdm.root-helper.device-identity' "$root_helper_plist")" = true
test "$(/usr/bin/xmllint --xpath 'count(/plist/dict/key)' - <<EOF
$(/usr/bin/plutil -extract MachServices xml1 -o - "$root_helper_plist")
EOF
)" = 2

user_agent_plist="$package_root/Library/LaunchAgents/app.brewmdm.user-agent.plist"
test "$(/usr/bin/plutil -extract Program raw -o - "$user_agent_plist")" = \
    '/Library/Application Support/BrewMDM/brewmdm-user-agent'
if /usr/bin/plutil -extract MachServices raw -o - "$user_agent_plist" >/dev/null 2>&1; then
    echo 'user agent unexpectedly declares MachServices' >&2
    exit 1
fi

uninstaller="$package_root/Library/Application Support/BrewMDM/brewmdm-uninstall"
/usr/bin/grep -F 'for suffix in scripts apply containment root-helper daemon' "$uninstaller" >/dev/null
/usr/bin/grep -F 'for suffix in root-helper daemon containment apply scripts' "$uninstaller" >/dev/null

# Production is the refusal case: a staged production product must contain no
# test-namespace literal or unresolved product-identifier placeholder in any
# filename or file content.
assert_no_tree_literal uk.brewmdm "$package_root"
assert_no_tree_literal __BREWMDM_PRODUCT_IDENTIFIER_PREFIX__ "$package_root"
