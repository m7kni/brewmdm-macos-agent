#!/bin/sh
set -eu

# Under `set -e`, a bare failing `test`/command exits silently with no
# diagnostic at all -- CI then shows only "Process completed with exit
# code 1". Name the exact command and line that failed before the shell
# unwinds. (Does not apply to the `${VAR:?...}` guards just below: those
# already print their own message on failure.)
set -o errtrace
trap 'case $- in *e*) echo "stage-package-root: FAILED at line $LINENO: $BASH_COMMAND (exit $?)" >&2;; esac' ERR

: "${BREWMDM_RELEASE_ARTIFACTS:?set BREWMDM_RELEASE_ARTIFACTS}"
: "${BREWMDM_PACKAGE_ROOT:?set BREWMDM_PACKAGE_ROOT}"
: "${BREWMDM_VERSION:?set BREWMDM_VERSION}"
: "${BREWMDM_BUILD_VARIANT:?set BREWMDM_BUILD_VARIANT}"
: "${BREWMDM_PRODUCT_IDENTIFIER_PREFIX:?set BREWMDM_PRODUCT_IDENTIFIER_PREFIX}"
: "${BREWMDM_CONTAINMENT_RUNTIME_LIMITS:?set BREWMDM_CONTAINMENT_RUNTIME_LIMITS}"
: "${BREWMDM_ENDPOINT_UPDATE_APPLY_LIMITS:?set BREWMDM_ENDPOINT_UPDATE_APPLY_LIMITS}"

case "$BREWMDM_BUILD_VARIANT" in
    test) test "$BREWMDM_PRODUCT_IDENTIFIER_PREFIX" = "uk.brewmdm" ;;
    production) test "$BREWMDM_PRODUCT_IDENTIFIER_PREFIX" = "app.brewmdm" ;;
    *) exit 1 ;;
esac

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)

test -d "$BREWMDM_RELEASE_ARTIFACTS"
test -f "$BREWMDM_CONTAINMENT_RUNTIME_LIMITS"
test -f "$BREWMDM_ENDPOINT_UPDATE_APPLY_LIMITS"
if [ -e "$BREWMDM_PACKAGE_ROOT" ]; then
    test -d "$BREWMDM_PACKAGE_ROOT"
    test -z "$(/usr/bin/find "$BREWMDM_PACKAGE_ROOT" -mindepth 1 -maxdepth 1 -print -quit)"
else
    /bin/mkdir -p "$BREWMDM_PACKAGE_ROOT"
fi

# Every built product enters the package here, so a product of the other variant
# is refused before anything is signed.
stage_executable() {
    source=$1
    destination=$2
    test -f "$source"
    "$repo_root/Packaging/check-product-variant.sh" "$BREWMDM_BUILD_VARIANT" "$source"
    /usr/bin/install -m 755 "$source" "$destination"
}

stage_plist() {
    source=$1
    destination=$2
    test -f "$source"
    /usr/bin/plutil -lint "$source" >/dev/null
    /usr/bin/install -m 644 "$source" "$destination"
}

stage_identifier_plist() {
    source=$1
    destination=$2
    test -f "$source"
    /usr/bin/sed \
        "s/__BREWMDM_PRODUCT_IDENTIFIER_PREFIX__/$BREWMDM_PRODUCT_IDENTIFIER_PREFIX/g" \
        "$source" > "$destination"
    /usr/bin/plutil -lint "$destination" >/dev/null
    if /usr/bin/grep -F '__BREWMDM_PRODUCT_IDENTIFIER_PREFIX__' "$destination" >/dev/null; then
        exit 65
    fi
    /bin/chmod 644 "$destination"
}

stage_bundle_plist() {
    source=$1
    destination=$2
    test "$(/usr/bin/plutil -extract CFBundleShortVersionString raw -o - "$source")" = \
        __BREWMDM_VERSION__
    test "$(/usr/bin/plutil -extract BrewMDMBuildVariant raw -o - "$source")" = \
        __BREWMDM_BUILD_VARIANT__
    stage_identifier_plist "$source" "$destination"
    /usr/bin/plutil -replace CFBundleShortVersionString -string "$BREWMDM_VERSION" "$destination"
    /usr/bin/plutil -replace BrewMDMBuildVariant -string "$BREWMDM_BUILD_VARIANT" "$destination"
    test "$(/usr/bin/plutil -extract CFBundleShortVersionString raw -o - "$destination")" = \
        "$BREWMDM_VERSION"
    test "$(/usr/bin/plutil -extract BrewMDMBuildVariant raw -o - "$destination")" = \
        "$BREWMDM_BUILD_VARIANT"
}

stage_daemon_bundle_plist() {
    source=$1
    destination=$2
    test "$(/usr/bin/plutil -extract BrewMDMEndpointUpdateReleaseVersion raw -o - "$source")" = \
        __BREWMDM_ENDPOINT_UPDATE_RELEASE_VERSION__
    stage_bundle_plist "$source" "$destination"
    endpoint_update_release_version="$BREWMDM_VERSION-$BREWMDM_BUILD_VARIANT"
    /usr/bin/plutil -replace BrewMDMEndpointUpdateReleaseVersion \
        -string "$endpoint_update_release_version" "$destination"
    test "$(/usr/bin/plutil -extract BrewMDMEndpointUpdateReleaseVersion raw -o - "$destination")" = \
        "$endpoint_update_release_version"
}

application_support="$BREWMDM_PACKAGE_ROOT/Library/Application Support/BrewMDM"
daemon_bundle="$application_support/BrewMDMDaemon.app"
containment_bundle="$application_support/BrewMDMContainment.app"
app_bundle="$BREWMDM_PACKAGE_ROOT/Applications/BrewMDM.app"
privileged_helpers="$BREWMDM_PACKAGE_ROOT/Library/PrivilegedHelperTools"
launch_daemons="$BREWMDM_PACKAGE_ROOT/Library/LaunchDaemons"
launch_agents="$BREWMDM_PACKAGE_ROOT/Library/LaunchAgents"
cli_directory="$BREWMDM_PACKAGE_ROOT/usr/local/bin"

/usr/bin/install -d -m 755 \
    "$BREWMDM_PACKAGE_ROOT" \
    "$BREWMDM_PACKAGE_ROOT/Applications" \
    "$app_bundle" \
    "$app_bundle/Contents" \
    "$app_bundle/Contents/MacOS" \
    "$app_bundle/Contents/Resources" \
    "$BREWMDM_PACKAGE_ROOT/Library" \
    "$BREWMDM_PACKAGE_ROOT/Library/Application Support" \
    "$application_support" \
    "$daemon_bundle" \
    "$daemon_bundle/Contents" \
    "$daemon_bundle/Contents/MacOS" \
    "$containment_bundle" \
    "$containment_bundle/Contents" \
    "$containment_bundle/Contents/MacOS" \
    "$privileged_helpers" \
    "$launch_daemons" \
    "$launch_agents" \
    "$BREWMDM_PACKAGE_ROOT/usr" \
    "$BREWMDM_PACKAGE_ROOT/usr/local" \
    "$cli_directory"

stage_executable "$BREWMDM_RELEASE_ARTIFACTS/brewmdmd" "$daemon_bundle/Contents/MacOS/brewmdmd"
stage_daemon_bundle_plist "$repo_root/Packaging/BrewMDMDaemon-Info.plist" "$daemon_bundle/Contents/Info.plist"
stage_executable "$BREWMDM_RELEASE_ARTIFACTS/brewmdm-containment" "$containment_bundle/Contents/MacOS/brewmdm-containment"
stage_bundle_plist "$repo_root/Packaging/BrewMDMContainment-Info.plist" "$containment_bundle/Contents/Info.plist"
stage_executable "$BREWMDM_RELEASE_ARTIFACTS/BrewMDM" "$app_bundle/Contents/MacOS/BrewMDM"
stage_bundle_plist "$repo_root/Packaging/BrewMDMApp-Info.plist" "$app_bundle/Contents/Info.plist"
test -f "$repo_root/Packaging/BrewMDMApp.icns"
/usr/bin/install -m 644 "$repo_root/Packaging/BrewMDMApp.icns" \
    "$app_bundle/Contents/Resources/BrewMDMApp.icns"
stage_executable "$BREWMDM_RELEASE_ARTIFACTS/brewmdm-user-agent" "$application_support/brewmdm-user-agent"
stage_executable "$BREWMDM_RELEASE_ARTIFACTS/brewmdm-install-lifecycle" "$application_support/brewmdm-install-lifecycle"
stage_executable "$BREWMDM_RELEASE_ARTIFACTS/brewmdm-command-observer" "$application_support/brewmdm-command-observer"
stage_executable "$BREWMDM_RELEASE_ARTIFACTS/brewmdm-endpoint-apply" "$application_support/brewmdm-endpoint-apply"
stage_executable "$BREWMDM_RELEASE_ARTIFACTS/brewmdm-script-runner" "$application_support/brewmdm-script-runner"
/usr/bin/install -m 755 "$repo_root/Resources/BrewCommandPathShim/brew-command-launcher" \
    "$application_support/brew-command-launcher"
/usr/bin/install -m 755 "$repo_root/Resources/BrewCommandPathShim/brew-command-tombstone" \
    "$application_support/brew-command-tombstone"
/usr/bin/sed \
    "s/__BREWMDM_PRODUCT_IDENTIFIER_PREFIX__/$BREWMDM_PRODUCT_IDENTIFIER_PREFIX/g" \
    "$repo_root/Installer/brewmdm-uninstall" > "$application_support/brewmdm-uninstall"
/bin/chmod 755 "$application_support/brewmdm-uninstall"
stage_executable "$BREWMDM_RELEASE_ARTIFACTS/brewmdm-root-helper" \
    "$privileged_helpers/$BREWMDM_PRODUCT_IDENTIFIER_PREFIX.root-helper"
stage_executable "$BREWMDM_RELEASE_ARTIFACTS/brewmdm-cli" "$cli_directory/brewmdm"

stage_identifier_plist "$repo_root/Launchd/uk.brewmdm.daemon.plist" \
    "$launch_daemons/$BREWMDM_PRODUCT_IDENTIFIER_PREFIX.daemon.plist"
apply_plist="$launch_daemons/$BREWMDM_PRODUCT_IDENTIFIER_PREFIX.apply.plist"
stage_identifier_plist "$repo_root/Launchd/uk.brewmdm.apply.plist" "$apply_plist"
apply_cadence=$(
    /usr/bin/plutil -extract applyIntervalSeconds raw -o - \
        "$BREWMDM_ENDPOINT_UPDATE_APPLY_LIMITS"
)
case "$apply_cadence" in
    ''|*[!0-9]*) exit 1 ;;
esac
test "$apply_cadence" -gt 0
/usr/bin/plutil -replace StartInterval -integer "$apply_cadence" "$apply_plist"
test "$(/usr/bin/plutil -extract StartInterval raw -o - "$apply_plist")" = \
    "$apply_cadence"
stage_identifier_plist "$repo_root/Launchd/uk.brewmdm.scripts.plist" \
    "$launch_daemons/$BREWMDM_PRODUCT_IDENTIFIER_PREFIX.scripts.plist"
containment_plist="$launch_daemons/$BREWMDM_PRODUCT_IDENTIFIER_PREFIX.containment.plist"
stage_identifier_plist "$repo_root/Launchd/uk.brewmdm.containment.plist" "$containment_plist"
containment_cadence=$(
    /usr/bin/plutil -extract scheduledReconciliationCadenceSeconds raw -o - \
        "$BREWMDM_CONTAINMENT_RUNTIME_LIMITS"
)
case "$containment_cadence" in
    ''|*[!0-9]*) exit 1 ;;
esac
test "$containment_cadence" -gt 0
/usr/bin/plutil -replace StartInterval -integer "$containment_cadence" "$containment_plist"
test "$(/usr/bin/plutil -extract StartInterval raw -o - "$containment_plist")" = \
    "$containment_cadence"
stage_identifier_plist "$repo_root/Launchd/uk.brewmdm.root-helper.plist" \
    "$launch_daemons/$BREWMDM_PRODUCT_IDENTIFIER_PREFIX.root-helper.plist"
stage_identifier_plist "$repo_root/Launchd/uk.brewmdm.user-agent.plist" \
    "$launch_agents/$BREWMDM_PRODUCT_IDENTIFIER_PREFIX.user-agent.plist"
