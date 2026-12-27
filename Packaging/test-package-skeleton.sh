#!/bin/sh
set -eu

# Under `set -e`, a bare failing `test`/command exits silently with no
# diagnostic at all -- CI then shows only "Process completed with exit
# code 1" (see Scripts/resolve-protocol-root.sh's header). Name the exact
# command and line that failed before the shell unwinds.
set -o errtrace
trap 'case $- in *e*) echo "test-package-skeleton: FAILED at line $LINENO: $BASH_COMMAND (exit $?)" >&2;; esac' ERR

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
"$repo_root/Packaging/test-product-identifiers.sh"
temporary_root=$(mktemp -d "${TMPDIR:-/tmp}/brewmdm-package-skeleton.XXXXXX")
case "$temporary_root" in
  "${TMPDIR:-/tmp}"/brewmdm-package-skeleton.*) ;;
  *) echo 'unexpected temporary path' >&2; exit 1 ;;
esac
trap 'status=$?; rm -rf -- "$temporary_root"; exit "$status"' EXIT HUP INT TERM

production_gap_status=0

# Declarative package installation opens Distribution before running any
# component scripts. A flat component alone can pass signature assessment.
check_installer_product() (
    product=$1
    unpacked=$2
    identifier=$3
    version=$4
    /usr/sbin/pkgutil --expand-full "$product" "$unpacked"
    distribution="$unpacked/Distribution"
    if [ ! -f "$distribution" ]; then
        echo "Missing Distribution in ${product##*/}" >&2
        exit 1
    fi
    test "$(/usr/bin/xmllint --xpath 'string(/installer-gui-script/options/@hostArchitectures)' "$distribution")" = arm64
    test "$(/usr/bin/xmllint --xpath "count(/installer-gui-script/choice/pkg-ref[@id='$identifier'])" "$distribution")" = 1
    test "$(/usr/bin/xmllint --xpath "count(/installer-gui-script/pkg-ref[@id='$identifier' and @version='$version'])" "$distribution")" = 1
    info="$unpacked/BrewMDMAgent.pkg/PackageInfo"
    test "$(/usr/bin/xmllint --xpath 'string(/pkg-info/@identifier)' "$info")" = "$identifier"
    test "$(/usr/bin/xmllint --xpath 'string(/pkg-info/@version)' "$info")" = "$version"
)

# Exercise the very same payload-free assembly used by protected releases.
# The extracted script only ever executes the synthetic lifecycle below.
preparation_builder="$repo_root/Packaging/homebrew-preparation-package.sh"
if [ ! -f "$preparation_builder" ]; then
    echo 'missing opt-in Homebrew preparation package assembly' >&2
    exit 1
fi
. "$preparation_builder"
preparation_lifecycle="$temporary_root/synthetic-lifecycle"
/usr/bin/printf '#!/bin/sh\n[ "$#" -eq 1 ] && [ "$1" = prepare-homebrew ] || exit 64\nexit 42\n' > "$preparation_lifecycle"
preparation_package="$temporary_root/preparation.pkg"
build_homebrew_preparation_package "$temporary_root/preparation-scripts" \
    "$preparation_lifecycle" app.brewmdm.agent.production 1.2.3-wave.4.123abcd-production "$preparation_package"
check_installer_product "$preparation_package" "$temporary_root/preparation-expanded" \
    app.brewmdm.agent.production.homebrew-preparation 1.2.3-wave.4.123abcd-production
preparation_expanded="$temporary_root/preparation-expanded/BrewMDMAgent.pkg"
test ! -e "$preparation_expanded/Payload"
test -f "$preparation_expanded/Scripts/postinstall"
test -x "$preparation_expanded/Scripts/brewmdm-install-lifecycle"
/usr/bin/sed 's|/usr/bin/id -u|printf 0|' "$preparation_expanded/Scripts/postinstall" \
    > "$preparation_expanded/Scripts/test-postinstall"
preparation_status=0
/bin/sh "$preparation_expanded/Scripts/test-postinstall" ignored ignored / || preparation_status=$?
test "$preparation_status" -eq 42
preparation_status=0
/bin/sh "$preparation_expanded/Scripts/test-postinstall" ignored ignored /Volumes/synthetic || preparation_status=$?
test "$preparation_status" -eq 64

assert_no_tree_literal() {
    literal=$1
    shift
    inventory="$temporary_root/tree-inventory"

    if ! /usr/bin/find "$@" -print > "$inventory"; then
        echo "package path scan failed" >&2
        exit 1
    fi
    set +e
    /usr/bin/grep -F "$literal" "$inventory" >/dev/null
    status=$?
    set -e
    case "$status" in
        0) echo "forbidden package path found: $literal" >&2; exit 1 ;;
        1) ;;
        *) echo "package path match failed (exit $status)" >&2; exit 1 ;;
    esac

    set +e
    /usr/bin/grep -R -a -F "$literal" "$@" >/dev/null
    status=$?
    set -e
    case "$status" in
        0) echo "forbidden package content found: $literal" >&2; exit 1 ;;
        1) ;;
        *) echo "package content scan failed (exit $status)" >&2; exit 1 ;;
    esac
}

if (assert_no_tree_literal uk.brewmdm "$temporary_root/missing-scan-root") 2>/dev/null; then
    echo 'negative package scan accepted a scan error' >&2
    exit 1
fi

# Execute the production script-generation block with its first input absent.
# The preinstall render must fail instead of being masked by later work.
missing_source_root="$temporary_root/missing-preinstall-source"
missing_source_output="$temporary_root/missing-preinstall-output"
missing_source_driver="$temporary_root/missing-preinstall-driver"
/bin/mkdir -p "$missing_source_root/Installer" "$missing_source_output"
/bin/cp "$repo_root/Installer/postinstall" "$missing_source_root/Installer/postinstall"
/usr/bin/sed -n \
    '/^package_scripts=.*mktemp/,/^\/bin\/chmod 755 "$package_scripts\/preinstall" "$package_scripts\/postinstall"/p' \
    "$repo_root/Packaging/build-package.sh" > "$missing_source_driver"
test -s "$missing_source_driver"
set +e
BREWMDM_PACKAGE_OUTPUT="$missing_source_output" \
BREWMDM_BUILD_VARIANT=production \
repo_root="$missing_source_root" \
product_identifier_prefix=app.brewmdm \
compiled_variant_directory="$temporary_root/missing-preinstall-compiled-variant" \
    /bin/sh -eu "$missing_source_driver" 2> "$temporary_root/missing-preinstall.stderr"
missing_source_status=$?
set -e
if [ "$missing_source_status" -eq 0 ]; then
    echo 'build-package script generation accepted a missing preinstall source' >&2
    production_gap_status=1
fi

apply_plist_template="$repo_root/Launchd/uk.brewmdm.apply.plist"
test -f "$apply_plist_template"
/usr/bin/plutil -lint "$apply_plist_template" >/dev/null
test "$(/usr/bin/plutil -extract Label raw -o - "$apply_plist_template")" = \
    __BREWMDM_PRODUCT_IDENTIFIER_PREFIX__.apply
test "$(/usr/bin/plutil -extract ProgramArguments.0 raw -o - "$apply_plist_template")" = \
    "/Library/Application Support/BrewMDM/brewmdm-endpoint-apply"
test "$(/usr/bin/plutil -extract ProgramArguments raw -o - "$apply_plist_template" | /usr/bin/wc -l | /usr/bin/tr -d ' ')" = 1
if /usr/bin/plutil -extract Program raw -o - "$apply_plist_template" >/dev/null 2>&1; then
    exit 1
fi
if /usr/bin/plutil -extract MachServices raw -o - "$apply_plist_template" >/dev/null 2>&1; then
    exit 1
fi
if /usr/bin/plutil -extract KeepAlive raw -o - "$apply_plist_template" >/dev/null 2>&1; then
    exit 1
fi
if /usr/bin/plutil -extract UserName raw -o - "$apply_plist_template" >/dev/null 2>&1; then
    exit 1
fi
if /usr/bin/plutil -extract GroupName raw -o - "$apply_plist_template" >/dev/null 2>&1; then
    exit 1
fi
test "$(/usr/bin/plutil -extract RunAtLoad raw -o - "$apply_plist_template")" = false
test "$(/usr/bin/plutil -type StartInterval "$apply_plist_template")" = string
test "$(/usr/bin/plutil -extract StartInterval raw -o - "$apply_plist_template")" = \
    __BREWMDM_ENDPOINT_APPLY_INTERVAL_SECONDS__

# The root script job answers no local caller: it has no service, and only launchd starts it.
check_scripts_plist() {
    path=$1
    prefix=$2
    /usr/bin/plutil -lint "$path" >/dev/null
    test "$(/usr/bin/plutil -extract Label raw -o - "$path")" = "$prefix.scripts"
    test "$(/usr/bin/plutil -extract ProgramArguments.0 raw -o - "$path")" = \
        "/Library/Application Support/BrewMDM/brewmdm-script-runner"
    test "$(/usr/bin/plutil -extract ProgramArguments raw -o - "$path")" = 1
    test "$(/usr/bin/plutil -extract WatchPaths raw -o - "$path")" = 1
    test "$(/usr/bin/plutil -extract WatchPaths.0 raw -o - "$path")" = \
        /private/var/db/brewmdm/script-work.v1.json
    test "$(/usr/bin/plutil -extract StartInterval raw -o - "$path")" = 300
    test "$(/usr/bin/plutil -extract ExitTimeOut raw -o - "$path")" = 30
    test "$(/usr/bin/plutil -extract RunAtLoad raw -o - "$path")" = true
    test "$(/usr/bin/plutil -extract ProcessType raw -o - "$path")" = Standard
    for forbidden_key in Program MachServices Sockets KeepAlive UserName GroupName EnvironmentVariables
    do
        if /usr/bin/plutil -extract "$forbidden_key" xml1 -o - "$path" >/dev/null 2>&1; then
            echo "the script job declares $forbidden_key" >&2
            exit 1
        fi
    done
}
check_scripts_plist "$repo_root/Launchd/uk.brewmdm.scripts.plist" __BREWMDM_PRODUCT_IDENTIFIER_PREFIX__

postinstall_source="$repo_root/Installer/postinstall"
/usr/bin/grep -Fx '    for suffix in root-helper daemon containment apply scripts' "$postinstall_source" >/dev/null
/usr/bin/grep -Fx 'ensure_system_service "$identifier_prefix.apply"' "$postinstall_source" >/dev/null
if /usr/bin/grep -F 'restart_system_service "$identifier_prefix.apply"' "$postinstall_source" >/dev/null; then
    exit 1
fi
/usr/bin/grep -F '"$script_runner" reload || ' "$postinstall_source" >/dev/null
if /usr/bin/grep -F 'restart_system_service "$identifier_prefix.scripts"' "$postinstall_source" >/dev/null; then
    exit 1
fi
compensation_trap_line=$(/usr/bin/grep -nF \
    "trap 'recover_fixed_services || true' EXIT HUP INT TERM" \
    "$postinstall_source" | /usr/bin/cut -d: -f1)
lifecycle_install_line=$(/usr/bin/grep -nFx '"$lifecycle" install' "$postinstall_source" | /usr/bin/cut -d: -f1)
test "$compensation_trap_line" -lt "$lifecycle_install_line"

uninstall_source="$repo_root/Installer/brewmdm-uninstall"
/usr/bin/grep -Fx 'for suffix in scripts apply containment root-helper daemon' "$uninstall_source" >/dev/null
/usr/bin/grep -Fx 'for suffix in root-helper daemon containment apply scripts' "$uninstall_source" >/dev/null
/usr/bin/grep -Fx 'remove_and_prove_absent "/Library/Application Support/BrewMDM/brewmdm-endpoint-apply"' "$uninstall_source" >/dev/null
/usr/bin/grep -Fx 'remove_and_prove_absent "/private/var/db/brewmdm-installer/endpoint-update-apply-v1.pkg"' "$uninstall_source" >/dev/null
/usr/bin/grep -Fx 'remove_and_prove_absent "/private/var/db/brewmdm-installer/.endpoint-update-apply-v1.lock"' "$uninstall_source" >/dev/null
/usr/bin/grep -Fx 'remove_and_prove_absent "/private/var/db/brewmdm-installer/endpoint-update-apply-attempts-v1.json"' "$uninstall_source" >/dev/null
/usr/bin/grep -Fx 'remove_and_prove_absent "/private/var/db/brewmdm-installer/.endpoint-update-apply-attempts-v1.json.tmp"' "$uninstall_source" >/dev/null
/usr/bin/grep -Fx 'remove_and_prove_absent "/private/var/db/brewmdm/endpoint-update-apply-failure-v1.json"' "$uninstall_source" >/dev/null
/usr/bin/grep -Fx 'remove_and_prove_absent "/private/var/db/brewmdm/.endpoint-update-apply-failure-v1.lock"' "$uninstall_source" >/dev/null
/usr/bin/grep -Fx 'remove_and_prove_absent "/private/var/db/brewmdm/.endpoint-update-apply-failure-v1.json.tmp"' "$uninstall_source" >/dev/null
/usr/bin/grep -Fx 'remove_and_prove_absent "/private/var/db/brewmdm/endpoint-log-stream.v1.json"' "$uninstall_source" >/dev/null
/usr/bin/grep -Fx 'remove_and_prove_absent "/private/var/db/brewmdm/.endpoint-log-stream.v1.json.lock"' "$uninstall_source" >/dev/null
/usr/bin/grep -Fx 'remove_and_prove_absent "/private/var/db/brewmdm/.endpoint-log-stream.v1.json.tmp"' "$uninstall_source" >/dev/null
if /usr/bin/grep -F 'enrollment-binding' "$uninstall_source" >/dev/null; then
    exit 1
fi
if /usr/bin/grep -E 'remove_[^( ]+ "/private/var/db/brewmdm(-installer)?"' "$uninstall_source" >/dev/null; then
    exit 1
fi

build_package_source="$repo_root/Packaging/build-package.sh"
/usr/bin/grep -Fx \
    'sign_payload "$BREWMDM_PACKAGE_ROOT/Library/Application Support/BrewMDM/brewmdm-command-observer" "$product_identifier_prefix.command-observer"' \
    "$build_package_source" >/dev/null
/usr/bin/grep -Fx \
    'sign_payload "$BREWMDM_PACKAGE_ROOT/Library/Application Support/BrewMDM/brewmdm-endpoint-apply" "$product_identifier_prefix.endpoint-apply"' \
    "$build_package_source" >/dev/null
/usr/bin/grep -Fx \
    'sign_payload "$BREWMDM_PACKAGE_ROOT/Library/Application Support/BrewMDM/brewmdm-script-runner" "$product_identifier_prefix.script-runner"' \
    "$build_package_source" >/dev/null

/usr/bin/grep -F '<options customize="never" require-scripts="true" hostArchitectures="arm64"/>' "$repo_root/Packaging/Distribution.xml" >/dev/null
if /usr/bin/grep -F 'system.runOnce' "$repo_root/Packaging/Distribution.xml" >/dev/null; then
    exit 1
fi

package_root="$temporary_root/root"
expanded="$temporary_root/expanded"
component="$temporary_root/BrewMDMAgent.pkg"
component_plist="$repo_root/Packaging/BrewMDM-components.plist"
package_scripts="$temporary_root/package-scripts"
umask 077
mkdir -p "$package_root" "$package_scripts"
/usr/bin/sed \
    -e 's/__BREWMDM_BUILD_VARIANT__/production/g' \
    -e 's/__BREWMDM_PRODUCT_IDENTIFIER_PREFIX__/app.brewmdm/g' \
    "$repo_root/Installer/preinstall" > "$package_scripts/preinstall"
/usr/bin/sed 's/__BREWMDM_PRODUCT_IDENTIFIER_PREFIX__/app.brewmdm/g' \
    "$repo_root/Installer/postinstall" > "$package_scripts/postinstall"
/bin/chmod 755 "$package_scripts/preinstall" "$package_scripts/postinstall"

/usr/bin/plutil -lint "$component_plist" >/dev/null
test "$(/usr/libexec/PlistBuddy -c 'Print :0:RootRelativeBundlePath' "$component_plist")" = \
    'Library/Application Support/BrewMDM/BrewMDMDaemon.app'
test "$(/usr/libexec/PlistBuddy -c 'Print :0:BundleIsVersionChecked' "$component_plist")" = false
test "$(/usr/libexec/PlistBuddy -c 'Print :0:BundleIsRelocatable' "$component_plist")" = false
test "$(/usr/libexec/PlistBuddy -c 'Print :0:BundleHasStrictIdentifier' "$component_plist")" = true
test "$(/usr/libexec/PlistBuddy -c 'Print :0:BundleOverwriteAction' "$component_plist")" = upgrade
test "$(/usr/libexec/PlistBuddy -c 'Print :1:RootRelativeBundlePath' "$component_plist")" = \
    'Library/Application Support/BrewMDM/BrewMDMContainment.app'
test "$(/usr/libexec/PlistBuddy -c 'Print :1:BundleIsVersionChecked' "$component_plist")" = false
test "$(/usr/libexec/PlistBuddy -c 'Print :1:BundleIsRelocatable' "$component_plist")" = false
test "$(/usr/libexec/PlistBuddy -c 'Print :1:BundleHasStrictIdentifier' "$component_plist")" = true
test "$(/usr/libexec/PlistBuddy -c 'Print :1:BundleOverwriteAction' "$component_plist")" = upgrade
test "$(/usr/libexec/PlistBuddy -c 'Print :2:RootRelativeBundlePath' "$component_plist")" = \
    'Applications/BrewMDM.app'
test "$(/usr/libexec/PlistBuddy -c 'Print :2:BundleIsVersionChecked' "$component_plist")" = false
test "$(/usr/libexec/PlistBuddy -c 'Print :2:BundleIsRelocatable' "$component_plist")" = false
test "$(/usr/libexec/PlistBuddy -c 'Print :2:BundleHasStrictIdentifier' "$component_plist")" = true
test "$(/usr/libexec/PlistBuddy -c 'Print :2:BundleOverwriteAction' "$component_plist")" = upgrade

protocol_checkout=${BREWMDM_PROTOCOL_ROOT:-$("$repo_root/Scripts/resolve-protocol-root.sh")}
protocol_checkout=$(CDPATH= cd -- "$protocol_checkout" && pwd -P)
protocol_revision=$("$repo_root/Scripts/protocol-pinned-revision.sh" "$repo_root/Package.resolved")
if [ "$(git -C "$protocol_checkout" rev-parse HEAD)" != "$protocol_revision" ]; then
    echo "resolved protocol checkout revision does not match Package.resolved" >&2
    exit 1
fi

# Preserve the canonical requirement and resolution before the production build.
# A file mirror whose checkout directory embeds a revision may rewrite the root
# lockfile's identities even though it selects the same immutable commits.
test_build_root="$temporary_root/test-variant-build"
test_package_root="$temporary_root/test-variant-package"
/bin/mkdir -p "$test_package_root"
/bin/cp "$repo_root/Package.swift" "$repo_root/Package.resolved" "$test_package_root/"
/bin/ln -s "$repo_root/Sources" "$test_package_root/Sources"
/bin/ln -s "$repo_root/Tests" "$test_package_root/Tests"

BREWMDM_BUILD_VARIANT=production /usr/bin/swift build --disable-dependency-cache -c release
release_artifacts=$(BREWMDM_BUILD_VARIANT=production /usr/bin/swift build --disable-dependency-cache -c release --show-bin-path | /usr/bin/tail -n 1)
for executable in brewmdmd brewmdm-containment brewmdm-user-agent brewmdm-install-lifecycle brewmdm-command-observer brewmdm-endpoint-apply brewmdm-script-runner brewmdm-root-helper brewmdm-cli BrewMDM
do
    if [ ! -f "$release_artifacts/$executable" ]; then
        echo "release artifact missing: $release_artifacts/$executable" >&2
        exit 1
    fi
done

# The Homebrew account owns the Homebrew prefix, so the root script runner must
# not load anything from there or from another place that is not root's alone.
script_runner_loads=$(/usr/bin/otool -l "$release_artifacts/brewmdm-script-runner")
if printf '%s\n' "$script_runner_loads" | /usr/bin/grep -E '(name|path) (/opt/homebrew|/usr/local|/opt/local)' >&2; then
    echo 'the script runner can load a library from a Homebrew prefix' >&2
    exit 1
fi

# A clean local run creates the default checkout in the production build above;
# CI supplies the already-verified private checkout explicitly so this second,
# isolated SwiftPM configuration never needs credentials or network access. The
# release workflow supplies neither: it reaches this script through
# the complete gate with no environment of its own, so the checkout is RESOLVED
# here rather than assumed at the plain, unqualified checkout name SwiftPM only
# produces when no mirror is configured -- see Scripts/resolve-agent-core-root.sh
# for the candidates (run 32655446203 died on the `cd` below). It is resolved
# exactly once, so the variable cannot be honoured by one line and ignored by
# the next.
#
# The revision is read from $test_package_root/Package.resolved, NOT
# $repo_root/Package.resolved, and deliberately so: this asserts the lockfile
# the test-variant build below will actually consume. The two are a copy of each
# other at this point and diverge the moment that package gets its own mirrors.
# Identity is matched by the shared reader, which tolerates the
# `agent-core-<revision>` spelling a revision-named mirror writes in place of
# `brewmdm-agent-core` -- an exact-string scan found zero pins there and failed
# the count guard instead.
agent_core_checkout=${BREWMDM_AGENT_CORE_ROOT:-$("$repo_root/Scripts/resolve-agent-core-root.sh")}
agent_core_checkout=$(CDPATH= cd -- "$agent_core_checkout" && pwd -P)
agent_core_revision=$("$repo_root/Scripts/protocol-pinned-revision.sh" "$test_package_root/Package.resolved" agent-core)
if [ "$(git -C "$agent_core_checkout" rev-parse HEAD)" != "$agent_core_revision" ]; then
    echo "agent-core checkout revision does not match Package.resolved" >&2
    exit 1
fi

# Build the opposite variant under a separate scratch path. This is a real
# compiled-artifact mutation, not a relabelled receipt: require its BrewMDMBuild
# object to differ byte-for-byte before asking the packager to reject it.
# The pinned agent-core still declares the second origin. Neither URL is fetched.
for origin in https://github.com/m7kni/brewmdm-protocol.git https://github.com/brewmdm/protocol.git; do
    /usr/bin/swift package --package-path "$test_package_root" config set-mirror \
        --original "$origin" \
        --mirror "file://$protocol_checkout"
    test "$(/usr/bin/swift package --package-path "$test_package_root" config get-mirror --original "$origin")" = "file://$protocol_checkout"
done
/usr/bin/swift package --package-path "$test_package_root" config set-mirror \
    --original https://github.com/m7kni/brewmdm-agent-core.git \
    --mirror "file://$agent_core_checkout"
test "$(/usr/bin/swift package --package-path "$test_package_root" config get-mirror --original https://github.com/m7kni/brewmdm-agent-core.git)" = "file://$agent_core_checkout"
# Hand the second build the clones the first one made. Its pins are the same, so it
# has nothing to fetch and a network fault cannot fail it.
/bin/mkdir -p "$test_build_root"
/bin/cp -R "$repo_root/.build/repositories" "$test_build_root/"
BREWMDM_BUILD_VARIANT=test /usr/bin/swift build --disable-dependency-cache \
    --package-path "$test_package_root" \
    --scratch-path "$test_build_root" --skip-update -c release
test_release_artifacts=$(BREWMDM_BUILD_VARIANT=test /usr/bin/swift build --disable-dependency-cache \
    --package-path "$test_package_root" \
    --scratch-path "$test_build_root" --skip-update -c release --show-bin-path | /usr/bin/tail -n 1)
# Each compiled daemon must have taken the branch its variant implies. Read the
# two binaries built above rather than building either of them again.
"$repo_root/Scripts/check-build-variant-consistency.sh" "$repo_root/Package.swift" "$release_artifacts/brewmdmd" production
"$repo_root/Scripts/check-build-variant-consistency.sh" "$repo_root/Package.swift" "$test_release_artifacts/brewmdmd" test
if /usr/bin/cmp -s "$release_artifacts/BrewMDMBuild.o" "$test_release_artifacts/BrewMDMBuild.o"; then
    echo 'test variant build changed no BrewMDMBuild artifact bytes' >&2
    exit 1
fi

# Each real product must carry the marker of the variant it was compiled for. The
# production check must refuse the real test product and accept the production
# one, and must fail closed when a product cannot be read.
product_variant_checker="$repo_root/Packaging/check-product-variant.sh"
for executable in brewmdmd brewmdm-containment brewmdm-user-agent brewmdm-install-lifecycle brewmdm-command-observer brewmdm-endpoint-apply brewmdm-script-runner brewmdm-root-helper brewmdm-cli BrewMDM
do
    "$product_variant_checker" production "$release_artifacts/$executable"
    "$product_variant_checker" test "$test_release_artifacts/$executable"
    if "$product_variant_checker" production "$test_release_artifacts/$executable" \
        2>"$temporary_root/test-product-negative.log"; then
        echo "production variant guard accepted the test product $executable" >&2
        exit 1
    fi
    /usr/bin/grep -Fx \
        "check-product-variant: $executable is a test product, not production" \
        "$temporary_root/test-product-negative.log" >/dev/null
done
if "$product_variant_checker" production "$temporary_root/missing-root-helper" \
    2>"$temporary_root/test-product-read-error.log"; then
    echo 'production variant guard accepted a scan failure' >&2
    exit 1
fi

protocol_dependency_graph="$temporary_root/protocol-dependency-graph.json"
BREWMDM_BUILD_VARIANT=test /usr/bin/swift package --package-path "$test_package_root" \
    --scratch-path "$test_build_root" \
    show-dependencies --format json > "$protocol_dependency_graph"
test "$(/usr/bin/plutil -extract dependencies.0.name raw -o - "$protocol_dependency_graph")" = BrewMDMProtocol
protocol_identity=$(/usr/bin/plutil -extract dependencies.0.identity raw -o - "$protocol_dependency_graph")
if [ "$protocol_identity" != "${protocol_checkout##*/}" ]; then
    echo 'resolved protocol identity does not match the configured mirror' >&2
    exit 1
fi
test_protocol_checkout=$(/usr/bin/plutil -extract dependencies.0.path raw -o - "$protocol_dependency_graph")
if [ "$(git -C "$test_protocol_checkout" rev-parse HEAD)" != "$protocol_revision" ]; then
    echo "protocol checkout revision does not match Package.resolved" >&2
    exit 1
fi
printf 'protocol mirror resolved identity=%s revision=%s\n' "$protocol_identity" "$protocol_revision"
containment_runtime_limits="$protocol_checkout/schema/homebrew-containment-runtime-limits.v1.json"
if [ ! -f "$containment_runtime_limits" ]; then
    echo "protocol runtime limits missing: $containment_runtime_limits" >&2
    exit 1
fi
endpoint_update_apply_limits="$protocol_checkout/schema/endpoint-update-apply-limits.v1.json"
if [ ! -f "$endpoint_update_apply_limits" ]; then
    echo "protocol endpoint-update apply limits missing: $endpoint_update_apply_limits" >&2
    exit 1
fi

# The opposite-variant release artifacts above were compiled as test. Deliberately asking
# the real packager for a production package constructs the shell/compiled mismatch
# from macos-agent#48 after proving the variant mutation changed bytes. The packager must refuse before its first codesign call;
# an ad-hoc identity makes reaching that call an immediate, distinguishable
# failure rather than a signing side effect.
request_production_package() {
    requested_artifacts=$1
    refusal_name=$2
    refusal_message=$3
    refusal_output="$temporary_root/$refusal_name-output"
    refusal_root="$temporary_root/$refusal_name-root"
    refusal_stdout="$temporary_root/$refusal_name.stdout"
    refusal_stderr="$temporary_root/$refusal_name.stderr"
    mkdir -p "$refusal_output" "$refusal_root"

    set +e
    BREWMDM_VERSION=0.0.0 \
    BREWMDM_BUILD_VARIANT=production \
    BREWMDM_SIGNING_IDENTITY=- \
    BREWMDM_APPLICATION_SIGNING_IDENTITY=- \
    BREWMDM_DAEMON_PROVISIONING_PROFILE="$temporary_root/unused.provisionprofile" \
    BREWMDM_NOTARY_KEY="$temporary_root/unused-notary-key" \
    BREWMDM_NOTARY_KEY_ID=unused \
    BREWMDM_NOTARY_ISSUER=unused \
    BREWMDM_RELEASE_ARTIFACTS="$requested_artifacts" \
    BREWMDM_PACKAGE_ROOT="$refusal_root" \
    BREWMDM_PACKAGE_OUTPUT="$refusal_output" \
    BREWMDM_SOURCE_REVISION=0000000 \
    BREWMDM_BUILD_TIMESTAMP=1970-01-01T00:00:00Z \
    BREWMDM_ENDPOINT_UPDATE_LIMITS="$protocol_checkout/schema/endpoint-update-limits.v1.json" \
    BREWMDM_CONTAINMENT_RUNTIME_LIMITS="$containment_runtime_limits" \
        "$repo_root/Packaging/build-package.sh" > "$refusal_stdout" 2> "$refusal_stderr"
    status=$?
    set -e

    if [ "$status" -ne 65 ]; then
        echo "$refusal_name did not fail closed before signing (exit $status)" >&2
        /bin/cat "$refusal_stderr" >&2
        exit 1
    fi
    if /usr/bin/grep -F 'Sign agent package payload' "$refusal_stdout" >/dev/null; then
        echo "$refusal_name reached signing" >&2
        exit 1
    fi
    /usr/bin/grep -Fx "$refusal_message" "$refusal_stderr" >/dev/null
}

request_production_package "$test_release_artifacts" compiled-variant-mismatch \
    'build-package: compiled product identifiers do not match requested variant'

# BrewMDMBuild.o proves only that one object. Production artifacts that hold a
# single test product must be refused too, by the packager before signing and for
# every product that staging puts in the package.
mixed_artifacts="$temporary_root/mixed-artifacts"
/bin/mkdir "$mixed_artifacts"
/bin/ln -s "$release_artifacts"/* "$mixed_artifacts/"
/bin/ln -sfn "$test_release_artifacts/brewmdm-root-helper" "$mixed_artifacts/brewmdm-root-helper"
request_production_package "$mixed_artifacts" mixed-root-helper \
    'check-product-variant: brewmdm-root-helper is a test product, not production'
/bin/ln -sfn "$release_artifacts/brewmdm-root-helper" "$mixed_artifacts/brewmdm-root-helper"

for executable in brewmdmd brewmdm-containment brewmdm-user-agent brewmdm-install-lifecycle brewmdm-command-observer brewmdm-endpoint-apply brewmdm-script-runner brewmdm-root-helper brewmdm-cli BrewMDM
do
    /bin/ln -sfn "$test_release_artifacts/$executable" "$mixed_artifacts/$executable"
    if BREWMDM_RELEASE_ARTIFACTS="$mixed_artifacts" \
        BREWMDM_PACKAGE_ROOT="$temporary_root/mixed-root-$executable" \
        BREWMDM_VERSION=0.0.0 \
        BREWMDM_BUILD_VARIANT=production \
        BREWMDM_PRODUCT_IDENTIFIER_PREFIX=app.brewmdm \
        BREWMDM_ENDPOINT_UPDATE_APPLY_LIMITS="$endpoint_update_apply_limits" \
        BREWMDM_CONTAINMENT_RUNTIME_LIMITS="$containment_runtime_limits" \
        "$repo_root/Packaging/stage-package-root.sh" 2>"$temporary_root/mixed-stage.stderr"; then
        echo "staging accepted the test product $executable in a production package" >&2
        exit 1
    fi
    /usr/bin/grep -Fx \
        "check-product-variant: $executable is a test product, not production" \
        "$temporary_root/mixed-stage.stderr" >/dev/null
    /bin/ln -sfn "$release_artifacts/$executable" "$mixed_artifacts/$executable"
done

BREWMDM_RELEASE_ARTIFACTS="$release_artifacts" \
BREWMDM_PACKAGE_ROOT="$package_root" \
BREWMDM_VERSION=0.0.0 \
BREWMDM_BUILD_VARIANT=production \
BREWMDM_PRODUCT_IDENTIFIER_PREFIX=app.brewmdm \
BREWMDM_ENDPOINT_UPDATE_APPLY_LIMITS="$endpoint_update_apply_limits" \
BREWMDM_CONTAINMENT_RUNTIME_LIMITS="$containment_runtime_limits" \
    "$repo_root/Packaging/stage-package-root.sh"

check_mode() {
    test "$(/usr/bin/stat -f '%Lp' "$1")" = "$2"
}

check_installer_script_mode() {
    script=$1
    mode=$(/usr/bin/stat -f '%Lp' "$script")
    if [ "$mode" != 755 ]; then
        echo "installer script must be executable: $script has mode $mode" >&2
        exit 1
    fi
}

check_installer_script_mode "$repo_root/Installer/preinstall"
check_installer_script_mode "$repo_root/Installer/postinstall"

preinstall_diagnostic='preinstall: /opt/homebrew missing or not a real Homebrew prefix; BrewMDM requires Homebrew.'
preinstall_test_script="$temporary_root/preinstall"
homebrew_prefix="$temporary_root/homebrew"
receipt_database="$temporary_root/package-receipts"
pkgutil_fake="$temporary_root/pkgutil"
sw_vers_fake="$temporary_root/sw_vers"
installer_state_root="$temporary_root/installer-state"
installed_app="$temporary_root/installed/BrewMDM.app"
installed_daemon="$temporary_root/installed/BrewMDMDaemon.app"
installed_containment="$temporary_root/installed/BrewMDMContainment.app"

/bin/sh -c 'printf "%s\n" \
    "#!/bin/sh" \
    "case \${BREWMDM_TEST_PKGUTIL_MODE:-database} in" \
    "    present) exit 0 ;;" \
    "    absent) exit 1 ;;" \
    "    error) exit 74 ;;" \
    "    database) exec /usr/bin/grep -Fx \"\$2\" \"\$BREWMDM_TEST_RECEIPT_DATABASE\" ;;" \
    "    *) exit 64 ;;" \
    "esac" > "$1"' ignored "$pkgutil_fake"
/bin/chmod 755 "$pkgutil_fake"
/bin/sh -c 'printf "%s\n" "#!/bin/sh" "printf '\''%s\\n'\'' 27.0" > "$1"' ignored "$sw_vers_fake"
/bin/chmod 755 "$sw_vers_fake"

prepare_preinstall_test_script() {
    incoming_variant=${1:-production}
    case "$incoming_variant" in
        test) incoming_identifier_prefix=uk.brewmdm ;;
        production) incoming_identifier_prefix=app.brewmdm ;;
        *) exit 1 ;;
    esac
    /usr/bin/sed \
        -e "s/__BREWMDM_BUILD_VARIANT__/$incoming_variant/g" \
        -e "s/__BREWMDM_PRODUCT_IDENTIFIER_PREFIX__/$incoming_identifier_prefix/g" \
        -e "s#/usr/sbin/pkgutil#$pkgutil_fake#g" \
        -e "s#/usr/bin/sw_vers#$sw_vers_fake#g" \
        -e "s#/private/var/db/brewmdm-installer#$installer_state_root#g" \
        -e "s#/Applications/BrewMDM.app#$installed_app#g" \
        -e "s#/Library/Application Support/BrewMDM/BrewMDMDaemon.app#$installed_daemon#g" \
        -e "s#/Library/Application Support/BrewMDM/BrewMDMContainment.app#$installed_containment#g" \
        -e "s#if \\[ ! -d /opt/homebrew \\] || \\[ -L /opt/homebrew \\]; then#if [ ! -d $homebrew_prefix ] || [ -L $homebrew_prefix ]; then#" \
        -e "s#if \\[ ! -f /opt/homebrew/bin/brew \\] || \\[ -L /opt/homebrew/bin/brew \\]; then#if [ ! -f $homebrew_prefix/bin/brew ] || [ -L $homebrew_prefix/bin/brew ]; then#" \
        -e 's#$(/usr/bin/id -u)#0#g' \
        "$repo_root/Installer/preinstall" > "$preinstall_test_script"
    /bin/chmod 755 "$preinstall_test_script"
}

expect_preinstall_homebrew_failure() {
    test_name=$1
    stderr_path="$temporary_root/preinstall-$test_name.stderr"

    set +e
    BREWMDM_TEST_PKGUTIL_MODE=absent \
    BREWMDM_TEST_RECEIPT_DATABASE="$receipt_database" \
        "$preinstall_test_script" ignored ignored / >/dev/null 2>"$stderr_path"
    status=$?
    set -e

    if [ "$status" -ne 65 ]; then
        echo "preinstall $test_name expected exit 65, got $status" >&2
        exit 1
    fi
    if ! /usr/bin/grep -F "$preinstall_diagnostic" "$stderr_path" >/dev/null; then
        echo "preinstall $test_name did not write the Homebrew diagnostic to stderr" >&2
        exit 1
    fi
}

expect_preinstall_cross_variant_receipt_failure() {
    incoming_variant=$1
    installed_variant=$2
    stderr_path="$temporary_root/preinstall-$incoming_variant-over-$installed_variant.stderr"

    case "$installed_variant" in
        test) installed_identifier_prefix=uk.brewmdm ;;
        production) installed_identifier_prefix=app.brewmdm ;;
        *) exit 1 ;;
    esac
    printf '%s\n' "$installed_identifier_prefix.agent.$installed_variant" > "$receipt_database"
    /bin/rm -rf -- "$installed_app" "$installed_daemon" "$installed_containment"
    prepare_preinstall_test_script "$incoming_variant"

    set +e
    BREWMDM_TEST_PKGUTIL_MODE=present \
    BREWMDM_TEST_RECEIPT_DATABASE="$receipt_database" \
        "$preinstall_test_script" ignored ignored / >/dev/null 2>"$stderr_path"
    status=$?
    set -e

    if [ "$status" -ne 65 ]; then
        echo "preinstall $incoming_variant over $installed_variant expected exit 65, got $status" >&2
        exit 1
    fi
    if ! /usr/bin/grep -F 'preinstall: refusing cross-variant install while the other BrewMDM package receipt exists; uninstall and re-enrol first.' "$stderr_path" >/dev/null; then
        echo "preinstall $incoming_variant over $installed_variant did not write the cross-variant receipt diagnostic to stderr" >&2
        exit 1
    fi
}

expect_preinstall_same_variant_receipt_to_pass_receipt_guard() {
    incoming_variant=$1
    stderr_path="$temporary_root/preinstall-$incoming_variant-over-$incoming_variant.stderr"

    case "$incoming_variant" in
        test) incoming_identifier_prefix=uk.brewmdm ;;
        production) incoming_identifier_prefix=app.brewmdm ;;
        *) exit 1 ;;
    esac
    printf '%s\n' "$incoming_identifier_prefix.agent.$incoming_variant" > "$receipt_database"
    /bin/rm -rf -- "$installed_app" "$installed_daemon" "$installed_containment" "$homebrew_prefix"
    prepare_preinstall_test_script "$incoming_variant"

    set +e
    BREWMDM_TEST_PKGUTIL_MODE=absent \
    BREWMDM_TEST_RECEIPT_DATABASE="$receipt_database" \
        "$preinstall_test_script" ignored ignored / >/dev/null 2>"$stderr_path"
    status=$?
    set -e

    if [ "$status" -ne 65 ]; then
        echo "preinstall $incoming_variant over $incoming_variant expected the later Homebrew guard to exit 65, got $status" >&2
        exit 1
    fi
    if ! /usr/bin/grep -F "$preinstall_diagnostic" "$stderr_path" >/dev/null; then
        echo "preinstall $incoming_variant over $incoming_variant did not reach the later Homebrew guard" >&2
        exit 1
    fi
    if /usr/bin/grep -F 'preinstall: refusing cross-variant install' "$stderr_path" >/dev/null; then
        echo "preinstall $incoming_variant over $incoming_variant was refused as cross-variant" >&2
        exit 1
    fi
}

/bin/rm -rf -- "$homebrew_prefix"
prepare_preinstall_test_script
expect_preinstall_homebrew_failure directory-missing

/bin/mkdir -p "$homebrew_prefix/bin"
prepare_preinstall_test_script
expect_preinstall_homebrew_failure brew-missing

/bin/ln -s /usr/bin/true "$homebrew_prefix/bin/brew"
prepare_preinstall_test_script
expect_preinstall_homebrew_failure brew-symlinked

expect_preinstall_cross_variant_receipt_failure production test
expect_preinstall_cross_variant_receipt_failure test production
expect_preinstall_same_variant_receipt_to_pass_receipt_guard production

prepare_preinstall_test_script production
set +e
BREWMDM_TEST_PKGUTIL_MODE=error \
BREWMDM_TEST_RECEIPT_DATABASE="$receipt_database" \
    "$preinstall_test_script" ignored ignored / >/dev/null \
    2> "$temporary_root/preinstall-pkgutil-error.stderr"
pkgutil_error_status=$?
set -e
if [ "$pkgutil_error_status" -ne 65 ] || \
    ! /usr/bin/grep -F \
        'preinstall: unable to inspect existing package receipts; refusing install.' \
        "$temporary_root/preinstall-pkgutil-error.stderr" >/dev/null
then
    echo 'preinstall accepted a pkgutil operational error as receipt absence' >&2
    production_gap_status=1
fi

: > "$receipt_database"
/bin/rm -rf -- "$installed_app" "$installed_daemon" "$installed_containment"
/bin/mkdir -p "$installed_app/Contents"
/usr/bin/plutil -create xml1 "$installed_app/Contents/Info.plist"
/usr/bin/plutil -insert BrewMDMBuildVariant -string test "$installed_app/Contents/Info.plist"
prepare_preinstall_test_script
set +e
BREWMDM_TEST_PKGUTIL_MODE=absent \
BREWMDM_TEST_RECEIPT_DATABASE="$receipt_database" \
    "$preinstall_test_script" ignored ignored / >/dev/null \
    2>"$temporary_root/preinstall-variant.stderr"
status=$?
set -e
test "$status" -eq 65
/usr/bin/grep -F 'preinstall: refusing to replace an installed BrewMDM build with a different variant; uninstall and re-enrol first.' \
    "$temporary_root/preinstall-variant.stderr" >/dev/null

for directory in \
    "$package_root/Applications/BrewMDM.app" \
    "$package_root/Applications/BrewMDM.app/Contents" \
    "$package_root/Applications/BrewMDM.app/Contents/MacOS" \
    "$package_root/Applications/BrewMDM.app/Contents/Resources" \
    "$package_root/Library/Application Support/BrewMDM/BrewMDMDaemon.app" \
    "$package_root/Library/Application Support/BrewMDM/BrewMDMDaemon.app/Contents" \
    "$package_root/Library/Application Support/BrewMDM/BrewMDMDaemon.app/Contents/MacOS" \
    "$package_root/Library/Application Support/BrewMDM/BrewMDMContainment.app" \
    "$package_root/Library/Application Support/BrewMDM/BrewMDMContainment.app/Contents" \
    "$package_root/Library/Application Support/BrewMDM/BrewMDMContainment.app/Contents/MacOS"
do
    check_mode "$directory" 755
done

check_code_identifier() {
    /usr/bin/codesign -d --verbose=4 "$1" 2>&1 | /usr/bin/grep -Fx "Identifier=$2" >/dev/null
}

sign_payload() {
    path=$1
    identifier=$2
    /usr/bin/codesign --force --sign - --identifier "$identifier" "$path"
    /usr/bin/codesign --verify --strict --verbose=4 "$path"
    check_code_identifier "$path" "$identifier"
}

check_payload_file() {
    /usr/sbin/pkgutil --payload-files "$component" | /usr/bin/grep -Fx "$1" >/dev/null
}

check_extracted_executable() {
    path="$expanded/Payload$1"
    test -f "$path"
    check_mode "$path" 755
    check_code_identifier "$path" "$2"
}

check_extracted_daemon_bundle() {
    bundle="$expanded/Payload/Library/Application Support/BrewMDM/BrewMDMDaemon.app"
    test -d "$bundle"
    /usr/bin/plutil -lint "$bundle/Contents/Info.plist" >/dev/null
    test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$bundle/Contents/Info.plist")" = brewmdmd
    test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$bundle/Contents/Info.plist")" = app.brewmdm.daemon
    test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$bundle/Contents/Info.plist")" = 0.0.0
    test "$(/usr/libexec/PlistBuddy -c 'Print :BrewMDMEndpointUpdateReleaseVersion' "$bundle/Contents/Info.plist")" = 0.0.0-production
    test "$(/usr/libexec/PlistBuddy -c 'Print :BrewMDMBuildVariant' "$bundle/Contents/Info.plist")" = production
    test ! -e "$bundle/Contents/embedded.provisionprofile"
	check_extracted_executable \
		/Library/Application\ Support/BrewMDM/BrewMDMDaemon.app/Contents/MacOS/brewmdmd \
		app.brewmdm.daemon
    test ! -e "$bundle/Contents/MacOS/brewmdm-containment"
}

check_extracted_containment_bundle() {
    bundle="$expanded/Payload/Library/Application Support/BrewMDM/BrewMDMContainment.app"
    test -d "$bundle"
    /usr/bin/plutil -lint "$bundle/Contents/Info.plist" >/dev/null
    test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$bundle/Contents/Info.plist")" = brewmdm-containment
    test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$bundle/Contents/Info.plist")" = app.brewmdm.containment
    test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$bundle/Contents/Info.plist")" = 0.0.0
    test "$(/usr/libexec/PlistBuddy -c 'Print :BrewMDMBuildVariant' "$bundle/Contents/Info.plist")" = production
    test ! -e "$bundle/Contents/embedded.provisionprofile"
    check_extracted_executable \
        /Library/Application\ Support/BrewMDM/BrewMDMContainment.app/Contents/MacOS/brewmdm-containment \
        app.brewmdm.containment
}

check_extracted_app_bundle() {
    bundle="$expanded/Payload/Applications/BrewMDM.app"
    test -d "$bundle"
    /usr/bin/plutil -lint "$bundle/Contents/Info.plist" >/dev/null
    test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$bundle/Contents/Info.plist")" = BrewMDM
    test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIconFile' "$bundle/Contents/Info.plist")" = BrewMDMApp
    test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$bundle/Contents/Info.plist")" = app.brewmdm.app
    test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundlePackageType' "$bundle/Contents/Info.plist")" = APPL
    test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$bundle/Contents/Info.plist")" = 0.0.0
    test "$(/usr/libexec/PlistBuddy -c 'Print :BrewMDMBuildVariant' "$bundle/Contents/Info.plist")" = production
    test "$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$bundle/Contents/Info.plist")" = 27.0
    test "$(/usr/libexec/PlistBuddy -c 'Print :LSUIElement' "$bundle/Contents/Info.plist")" = true
    test ! -e "$bundle/Contents/embedded.provisionprofile"
    test -d "$bundle/Contents/Resources"
    check_mode "$bundle/Contents/Resources" 755
    test -f "$bundle/Contents/Resources/BrewMDMApp.icns"
    check_mode "$bundle/Contents/Resources/BrewMDMApp.icns" 644
    python3 -I -B -S - "$bundle/Contents/Resources/BrewMDMApp.icns" <<'PY'
import struct
import sys

argb_chunks = {
    b"ic04": 16,
    b"ic05": 32,
}
png_chunks = {
    b"ic07": 128,
    b"ic08": 256,
    b"ic09": 512,
    b"ic10": 1024,
    b"ic11": 32,
    b"ic12": 64,
    b"ic13": 256,
    b"ic14": 512,
}
forbidden_chunks = {b"icp4", b"icp5", b"icp6"}

def decode_argb_packbits(payload, dim):
    if payload[:4] != b"ARGB":
        raise SystemExit("ARGB chunk missing ARGB header")
    stream = memoryview(payload)[4:]
    channel_len = dim * dim
    pos = 0
    channels = []
    for _ in range(4):
        buf = bytearray()
        while len(buf) < channel_len:
            if pos >= len(stream):
                raise SystemExit("truncated ARGB PackBits stream")
            ctrl = stream[pos]
            pos += 1
            if ctrl < 0x80:
                count = ctrl + 1
                if pos + count > len(stream):
                    raise SystemExit("truncated ARGB PackBits literal run")
                buf.extend(stream[pos : pos + count])
                pos += count
            else:
                count = (ctrl & 0x7F) + 3
                if pos >= len(stream):
                    raise SystemExit("truncated ARGB PackBits repeat run")
                buf.extend(bytes([stream[pos]]) * count)
                pos += 1
        if len(buf) != channel_len:
            raise SystemExit("ARGB PackBits channel overrun")
        channels.append(bytes(buf))
    if pos != len(stream):
        raise SystemExit("trailing bytes in ARGB PackBits payload")
    alpha, red, green, blue = channels
    if not any(alpha):
        raise SystemExit("ARGB chunk has zero alpha")
    opaque_rgb = {
        (red[i], green[i], blue[i])
        for i in range(channel_len)
        if alpha[i] > 0
    }
    if len(opaque_rgb) < 2:
        raise SystemExit("ARGB chunk is monochrome")

def validate_png(ostype, payload, expected_dim):
    if payload[:8] != b"\x89PNG\r\n\x1a\n" or len(payload) < 33:
        raise SystemExit(f"icns chunk {ostype!r} is not a PNG image")
    pos = 8
    saw_ihdr = False
    saw_iend = False
    while pos < len(payload):
        if pos + 12 > len(payload):
            raise SystemExit(f"icns chunk {ostype!r} has truncated PNG chunk")
        plen, ptype = struct.unpack_from(">I4s", payload, pos)
        total = 12 + plen
        if pos + total > len(payload):
            raise SystemExit(f"icns chunk {ostype!r} PNG chunk overruns payload")
        pdata = payload[pos + 8 : pos + 8 + plen]
        if ptype == b"IHDR":
            if plen != 13:
                raise SystemExit(f"icns chunk {ostype!r} invalid IHDR length")
            width, height = struct.unpack_from(">II", pdata, 0)
            if width != expected_dim or height != expected_dim:
                raise SystemExit(f"icns chunk {ostype!r} size {width}x{height} != {expected_dim}")
            saw_ihdr = True
        elif ptype == b"IEND":
            if plen != 0 or pos + total != len(payload):
                raise SystemExit(f"icns chunk {ostype!r} malformed IEND")
            saw_iend = True
        pos += total
    if not saw_ihdr or not saw_iend:
        raise SystemExit(f"icns chunk {ostype!r} missing IHDR or IEND")

with open(sys.argv[1], "rb") as handle:
    raw = handle.read()
if len(raw) < 8:
    raise SystemExit("icns file shorter than 8-byte header")
magic, total_len = struct.unpack_from(">4sI", raw, 0)
if magic != b"icns" or total_len != len(raw):
    raise SystemExit("invalid icns container header")
offset = 8
seen = set()
toc_entries = None
data_entries = []
while offset < len(raw):
    if offset + 8 > len(raw):
        raise SystemExit("truncated icns chunk header")
    ostype, chunk_len = struct.unpack_from(">4sI", raw, offset)
    if chunk_len <= 8 or offset + chunk_len > len(raw):
        raise SystemExit("invalid icns chunk length")
    if ostype in forbidden_chunks:
        raise SystemExit(f"forbidden legacy PNG chunk {ostype!r} in icns")
    if ostype in seen:
        raise SystemExit(f"duplicate icns chunk {ostype!r}")
    seen.add(ostype)
    payload = raw[offset + 8 : offset + chunk_len]
    if ostype == b"TOC ":
        if len(payload) % 8 != 0:
            raise SystemExit("invalid icns TOC length")
        toc_entries = [
            struct.unpack_from(">4sI", payload, i)
            for i in range(0, len(payload), 8)
        ]
    elif ostype in argb_chunks:
        decode_argb_packbits(payload, argb_chunks[ostype])
        data_entries.append((ostype, chunk_len))
    elif ostype in png_chunks:
        validate_png(ostype, payload, png_chunks[ostype])
        data_entries.append((ostype, chunk_len))
    else:
        raise SystemExit(f"unexpected icns chunk {ostype!r}")
    offset += chunk_len

expected_all = set(argb_chunks) | set(png_chunks) | {b"TOC "}
missing = expected_all - seen
if missing:
    raise SystemExit(f"icns missing required chunks: {sorted(missing)}")
if toc_entries != data_entries:
    raise SystemExit("icns TOC entries do not match data chunks")
PY
    if command -v iconutil >/dev/null 2>&1; then
        iconset_dir="$temporary_root/check.iconset"
        /bin/rm -rf -- "$iconset_dir"
        iconutil -c iconset -o "$iconset_dir" "$bundle/Contents/Resources/BrewMDMApp.icns"
        for icon_file in \
            icon_16x16.png \
            icon_16x16@2x.png \
            icon_32x32.png \
            icon_32x32@2x.png \
            icon_128x128.png \
            icon_128x128@2x.png \
            icon_256x256.png \
            icon_256x256@2x.png \
            icon_512x512.png \
            icon_512x512@2x.png
        do
            test -s "$iconset_dir/$icon_file"
        done
    fi
    check_extracted_executable /Applications/BrewMDM.app/Contents/MacOS/BrewMDM app.brewmdm.app
    entitlements="$temporary_root/app-entitlements.plist"
    /usr/bin/codesign -d --xml --entitlements "$entitlements" "$bundle"
    if /usr/libexec/PlistBuddy -c 'Print :keychain-access-groups' "$entitlements" >/dev/null 2>&1; then
        exit 1
    fi
}

check_extracted_plist() {
    path="$expanded/Payload$1"
    test -f "$path"
    check_mode "$path" 644
    /usr/bin/plutil -lint "$path" >/dev/null
}

check_extracted_daemon_plist() {
    path="$expanded/Payload/Library/LaunchDaemons/app.brewmdm.daemon.plist"
    check_extracted_plist /Library/LaunchDaemons/app.brewmdm.daemon.plist
    test "$(/usr/libexec/PlistBuddy -c 'Print :Program' "$path")" = \
        "/Library/Application Support/BrewMDM/BrewMDMDaemon.app/Contents/MacOS/brewmdmd"
}

check_extracted_apply_plist() {
    path="$expanded/Payload/Library/LaunchDaemons/app.brewmdm.apply.plist"
    check_extracted_plist /Library/LaunchDaemons/app.brewmdm.apply.plist
    test "$(/usr/bin/plutil -extract Label raw -o - "$path")" = app.brewmdm.apply
    test "$(/usr/bin/plutil -extract ProgramArguments.0 raw -o - "$path")" = \
        "/Library/Application Support/BrewMDM/brewmdm-endpoint-apply"
    test "$(/usr/bin/plutil -extract ProgramArguments raw -o - "$path" | /usr/bin/wc -l | /usr/bin/tr -d ' ')" = 1
    if /usr/bin/plutil -extract Program raw -o - "$path" >/dev/null 2>&1; then
        exit 1
    fi
    if /usr/bin/plutil -extract MachServices raw -o - "$path" >/dev/null 2>&1; then
        exit 1
    fi
    if /usr/bin/plutil -extract KeepAlive raw -o - "$path" >/dev/null 2>&1; then
        exit 1
    fi
    if /usr/bin/plutil -extract UserName raw -o - "$path" >/dev/null 2>&1; then
        exit 1
    fi
    if /usr/bin/plutil -extract GroupName raw -o - "$path" >/dev/null 2>&1; then
        exit 1
    fi
    test "$(/usr/bin/plutil -extract RunAtLoad raw -o - "$path")" = false
    test "$(/usr/bin/plutil -type StartInterval "$path")" = integer
    test "$(/usr/bin/plutil -extract StartInterval raw -o - "$path")" = \
        "$(/usr/bin/plutil -extract applyIntervalSeconds raw -o - "$endpoint_update_apply_limits")"
}

check_extracted_containment_plist() {
    path="$expanded/Payload/Library/LaunchDaemons/app.brewmdm.containment.plist"
    check_extracted_plist /Library/LaunchDaemons/app.brewmdm.containment.plist
    test "$(/usr/libexec/PlistBuddy -c 'Print :Program' "$path")" = \
        "/Library/Application Support/BrewMDM/BrewMDMContainment.app/Contents/MacOS/brewmdm-containment"
    test "$(/usr/bin/plutil -extract StartInterval raw -o - "$path")" = \
        "$(/usr/bin/plutil -extract scheduledReconciliationCadenceSeconds raw -o - "$containment_runtime_limits")"
    test "$(/usr/bin/plutil -extract UserName raw -o - "$path")" = brewmdm
    test "$(/usr/bin/plutil -extract GroupName raw -o - "$path")" = brewmdm
}

check_extracted_root_helper_plist() {
    path="$expanded/Payload/Library/LaunchDaemons/app.brewmdm.root-helper.plist"
    check_extracted_plist /Library/LaunchDaemons/app.brewmdm.root-helper.plist
    test "$(/usr/libexec/PlistBuddy -c 'Print :MachServices:app.brewmdm.root-helper' "$path")" = true
    test "$(/usr/libexec/PlistBuddy -c 'Print :MachServices:app.brewmdm.root-helper.device-identity' "$path")" = true
}

check_extracted_uninstaller() {
    path="$expanded/Payload/Library/Application Support/BrewMDM/brewmdm-uninstall"
    test -f "$path"
    check_mode "$path" 755
    /bin/sh -n "$path"
    /usr/bin/grep -Fx 'for suffix in scripts apply containment root-helper daemon' "$path" >/dev/null
    /usr/bin/grep -Fx "daemon_process_pattern='^/Library/Application Support/BrewMDM/BrewMDMDaemon\\.app/Contents/MacOS/brewmdmd([[:space:]]|$)'" "$path" >/dev/null
    /usr/bin/grep -Fx 'wait_for_daemon_exit() {' "$path" >/dev/null
    /usr/bin/grep -Fx '    daemon_uid=$(/usr/bin/id -u brewmdm 2>/dev/null) || daemon_uid=' "$path" >/dev/null
    /usr/bin/grep -Fx '            /usr/bin/pgrep -u "$daemon_uid" -f "$daemon_process_pattern" >/dev/null 2>&1' "$path" >/dev/null
    /usr/bin/grep -Fx '            /usr/bin/pgrep -f "$daemon_process_pattern" >/dev/null 2>&1' "$path" >/dev/null
    /usr/bin/grep -Fx '    launchd_target="system/$label"' "$path" >/dev/null
    /usr/bin/grep -Fx '        0) /bin/launchctl bootout "$launchd_target" ;;' "$path" >/dev/null
    /usr/bin/grep -Fx '        113) ;;' "$path" >/dev/null
    /usr/bin/grep -Fx '        wait_for_daemon_exit' "$path" >/dev/null
    /usr/bin/grep -Fx '    /bin/launchctl bootout "gui/$console_uid/$identifier_prefix.user-agent"' "$path" >/dev/null
    /usr/bin/grep -Fx '"$lifecycle" uninstall' "$path" >/dev/null
    /usr/bin/grep -Fx 'remove_and_prove_absent() {' "$path" >/dev/null
    /usr/bin/grep -Fx 'remove_daemon_bundle_and_prove_absent() {' "$path" >/dev/null
    /usr/bin/grep -Fx 'remove_app_bundle_and_prove_absent() {' "$path" >/dev/null
    /usr/bin/grep -Fx '    if [ -e "$asset" ] || [ -L "$asset" ]; then' "$path" >/dev/null
    /usr/bin/grep -Fx 'for suffix in root-helper daemon containment apply scripts' "$path" >/dev/null
    /usr/bin/grep -Fx '    remove_and_prove_absent "/Library/LaunchDaemons/$identifier_prefix.$suffix.plist"' "$path" >/dev/null
    /usr/bin/grep -Fx 'remove_and_prove_absent "/Library/LaunchAgents/$identifier_prefix.user-agent.plist"' "$path" >/dev/null
    /usr/bin/grep -Fx 'remove_and_prove_absent "/Library/PrivilegedHelperTools/$identifier_prefix.root-helper"' "$path" >/dev/null
    /usr/bin/grep -Fx 'remove_daemon_bundle_and_prove_absent' "$path" >/dev/null
    /usr/bin/grep -Fx 'remove_app_bundle_and_prove_absent' "$path" >/dev/null
    /usr/bin/grep -Fx 'remove_containment_bundle_and_prove_absent' "$path" >/dev/null
    /usr/bin/grep -Fx 'remove_and_prove_absent "/Library/Application Support/BrewMDM/brewmdm-user-agent"' "$path" >/dev/null
    /usr/bin/grep -Fx 'remove_and_prove_absent "/Library/Application Support/BrewMDM/brewmdm-install-lifecycle"' "$path" >/dev/null
    /usr/bin/grep -Fx 'remove_and_prove_absent "/usr/local/bin/brewmdm"' "$path" >/dev/null
    /usr/bin/grep -Fx 'remove_and_prove_absent "/Library/Application Support/BrewMDM/brewmdm-endpoint-apply"' "$path" >/dev/null
    /usr/bin/grep -Fx 'remove_and_prove_absent "/Library/Application Support/BrewMDM/brewmdm-script-runner"' "$path" >/dev/null
    /usr/bin/grep -Fx 'remove_scripts_bundle_and_prove_absent' "$path" >/dev/null
    /usr/bin/grep -Fx 'remove_and_prove_absent "/private/etc/brewmdm/policy-trust.v1.json"' "$path" >/dev/null
    /usr/bin/grep -Fx '        scripts|apply|containment) wait_for_writer_exit ;;' "$path" >/dev/null
    /usr/bin/grep -Fx 'remove_and_prove_absent "/private/var/db/brewmdm-installer/endpoint-update-apply-v1.pkg"' "$path" >/dev/null
    /usr/bin/grep -Fx 'remove_and_prove_absent "/private/var/db/brewmdm-installer/.endpoint-update-apply-v1.lock"' "$path" >/dev/null
    /usr/bin/grep -Fx 'remove_and_prove_absent "/private/var/db/brewmdm-installer/endpoint-update-apply-attempts-v1.json"' "$path" >/dev/null
    /usr/bin/grep -Fx 'remove_and_prove_absent "/private/var/db/brewmdm-installer/.endpoint-update-apply-attempts-v1.json.tmp"' "$path" >/dev/null
    /usr/bin/grep -Fx 'remove_and_prove_absent "/private/var/db/brewmdm/endpoint-update-apply-failure-v1.json"' "$path" >/dev/null
    /usr/bin/grep -Fx 'remove_and_prove_absent "/private/var/db/brewmdm/.endpoint-update-apply-failure-v1.lock"' "$path" >/dev/null
    /usr/bin/grep -Fx 'remove_and_prove_absent "/private/var/db/brewmdm/.endpoint-update-apply-failure-v1.json.tmp"' "$path" >/dev/null
    /usr/bin/grep -Fx 'remove_and_prove_absent "/private/var/db/brewmdm/endpoint-log-stream.v1.json"' "$path" >/dev/null
    /usr/bin/grep -Fx 'remove_and_prove_absent "/private/var/db/brewmdm/.endpoint-log-stream.v1.json.lock"' "$path" >/dev/null
    /usr/bin/grep -Fx 'remove_and_prove_absent "/private/var/db/brewmdm/.endpoint-log-stream.v1.json.tmp"' "$path" >/dev/null
    /usr/bin/grep -Fx 'remove_and_prove_absent "/Library/Application Support/BrewMDM/brewmdm-uninstall"' "$path" >/dev/null
}

sign_payload "$package_root/Library/Application Support/BrewMDM/BrewMDMContainment.app" app.brewmdm.containment
sign_payload "$package_root/Library/Application Support/BrewMDM/BrewMDMDaemon.app" app.brewmdm.daemon
sign_payload "$package_root/Applications/BrewMDM.app" app.brewmdm.app
sign_payload "$package_root/Library/Application Support/BrewMDM/brewmdm-user-agent" app.brewmdm.user-agent
sign_payload "$package_root/Library/Application Support/BrewMDM/brewmdm-install-lifecycle" app.brewmdm.install-lifecycle
sign_payload "$package_root/Library/Application Support/BrewMDM/brewmdm-command-observer" app.brewmdm.command-observer
sign_payload "$package_root/Library/Application Support/BrewMDM/brewmdm-endpoint-apply" app.brewmdm.endpoint-apply
sign_payload "$package_root/Library/Application Support/BrewMDM/brewmdm-script-runner" app.brewmdm.script-runner
sign_payload "$package_root/Library/PrivilegedHelperTools/app.brewmdm.root-helper" app.brewmdm.root-helper
sign_payload "$package_root/usr/local/bin/brewmdm" app.brewmdm.cli

/usr/bin/pkgbuild \
    --root "$package_root" \
    --component-plist "$component_plist" \
    --scripts "$package_scripts" \
    --identifier app.brewmdm.agent.production \
    --version 0.0.0-production \
    --install-location / \
    --ownership recommended \
    "$component"

/usr/bin/sed \
    -e 's/__BREWMDM_PACKAGE_IDENTIFIER__/app.brewmdm.agent.production/g' \
    -e 's/__BREWMDM_PACKAGE_VERSION__/0.0.0-production/g' \
    "$repo_root/Packaging/Distribution.xml" > "$temporary_root/Distribution.xml"
/usr/bin/productbuild --distribution "$temporary_root/Distribution.xml" \
    --package-path "$temporary_root" "$temporary_root/agent-product.pkg"
check_installer_product "$temporary_root/agent-product.pkg" "$temporary_root/agent-expanded" \
    app.brewmdm.agent.production 0.0.0-production

check_payload_file ./Library/Application\ Support/BrewMDM/BrewMDMDaemon.app/Contents/Info.plist
check_payload_file ./Library/Application\ Support/BrewMDM/BrewMDMDaemon.app/Contents/MacOS/brewmdmd
check_payload_file ./Library/Application\ Support/BrewMDM/BrewMDMContainment.app/Contents/Info.plist
check_payload_file ./Library/Application\ Support/BrewMDM/BrewMDMContainment.app/Contents/MacOS/brewmdm-containment
check_payload_file ./Applications/BrewMDM.app/Contents/Info.plist
check_payload_file ./Applications/BrewMDM.app/Contents/MacOS/BrewMDM
check_payload_file ./Applications/BrewMDM.app/Contents/Resources/BrewMDMApp.icns
check_payload_file ./Library/Application\ Support/BrewMDM/brewmdm-user-agent
check_payload_file ./Library/Application\ Support/BrewMDM/brewmdm-install-lifecycle
check_payload_file ./Library/Application\ Support/BrewMDM/brewmdm-command-observer
check_payload_file ./Library/Application\ Support/BrewMDM/brew-command-launcher
check_payload_file ./Library/Application\ Support/BrewMDM/brew-command-tombstone
check_payload_file ./Library/Application\ Support/BrewMDM/brewmdm-endpoint-apply
check_payload_file ./Library/Application\ Support/BrewMDM/brewmdm-script-runner
check_payload_file ./Library/Application\ Support/BrewMDM/brewmdm-uninstall
check_payload_file ./Library/PrivilegedHelperTools/app.brewmdm.root-helper
check_payload_file ./usr/local/bin/brewmdm
check_payload_file ./Library/LaunchDaemons/app.brewmdm.daemon.plist
check_payload_file ./Library/LaunchDaemons/app.brewmdm.apply.plist
check_payload_file ./Library/LaunchDaemons/app.brewmdm.scripts.plist
check_payload_file ./Library/LaunchDaemons/app.brewmdm.containment.plist
check_payload_file ./Library/LaunchDaemons/app.brewmdm.root-helper.plist
check_payload_file ./Library/LaunchAgents/app.brewmdm.user-agent.plist

/usr/sbin/pkgutil --expand-full "$component" "$expanded"
package_info="$expanded/PackageInfo"
bom="$expanded/Bom"
check_root_bom_file() {
    path=$1
    mode=$2
    expected=$(/usr/bin/printf '%s\t0/0\t%s' "$path" "$mode")
    test "$(/usr/bin/lsbom -p f/m "$bom" | /usr/bin/grep -Fx "$expected")" = "$expected"
}
check_root_bom_file './Applications/BrewMDM.app/Contents/Resources/BrewMDMApp.icns' 100644
check_root_bom_file './Library/Application Support/BrewMDM/brewmdm-endpoint-apply' 100755
check_root_bom_file './Library/Application Support/BrewMDM/brewmdm-script-runner' 100755
check_root_bom_file './Library/Application Support/BrewMDM/brewmdm-command-observer' 100755
check_root_bom_file './Library/Application Support/BrewMDM/brew-command-launcher' 100755
check_root_bom_file './Library/Application Support/BrewMDM/brew-command-tombstone' 100755
check_root_bom_file './Library/LaunchDaemons/app.brewmdm.apply.plist' 100644
check_root_bom_file './Library/LaunchDaemons/app.brewmdm.scripts.plist' 100644
test "$(/usr/bin/xmllint --xpath 'count(/pkg-info/bundle-version/*)' "$package_info")" = 0
test "$(/usr/bin/xmllint --xpath 'count(/pkg-info/relocate/*)' "$package_info")" = 0
test "$(/usr/bin/xmllint --xpath 'count(/pkg-info/upgrade-bundle/bundle)' "$package_info")" = 3
for bundle_identifier in app.brewmdm.daemon app.brewmdm.containment app.brewmdm.app
do
    test "$(/usr/bin/xmllint --xpath "count(/pkg-info/upgrade-bundle/bundle[@id='$bundle_identifier'])" "$package_info")" = 1
done
test "$(/usr/bin/xmllint --xpath 'count(/pkg-info/strict-identifier/bundle)' "$package_info")" = 3
for bundle_identifier in app.brewmdm.daemon app.brewmdm.containment app.brewmdm.app
do
    test "$(/usr/bin/xmllint --xpath "count(/pkg-info/strict-identifier/bundle[@id='$bundle_identifier'])" "$package_info")" = 1
done
test -f "$expanded/Scripts/preinstall"
test -f "$expanded/Scripts/postinstall"
check_mode "$expanded/Scripts/preinstall" 755
check_mode "$expanded/Scripts/postinstall" 755
/bin/sh -n "$expanded/Scripts/preinstall" "$expanded/Scripts/postinstall"
test "$(/usr/bin/sed -n 's/^build_variant="\([^"]*\)"$/\1/p' "$expanded/Scripts/preinstall")" = production
if /usr/bin/grep -F '__BREWMDM_BUILD_VARIANT__' "$expanded/Scripts/preinstall" >/dev/null; then
    exit 1
fi
for suffix in containment daemon root-helper
do
    /usr/bin/grep -F "restart_system_service \"\$identifier_prefix.$suffix\"" "$expanded/Scripts/postinstall" >/dev/null
done
postinstall_package="$expanded/Scripts/postinstall"
/usr/bin/grep -Fx '    for suffix in root-helper daemon containment apply scripts' "$postinstall_package" >/dev/null
/usr/bin/grep -Fx 'ensure_system_service "$identifier_prefix.apply"' "$postinstall_package" >/dev/null
if /usr/bin/grep -F 'restart_system_service "$identifier_prefix.apply"' "$postinstall_package" >/dev/null; then
    exit 1
fi
if /usr/bin/grep -F '/bin/launchctl bootout' "$expanded/Scripts/preinstall" >/dev/null; then
    exit 1
fi
/usr/bin/grep -F "trap 'recover_fixed_services || true' EXIT HUP INT TERM" "$expanded/Scripts/postinstall" >/dev/null
packaged_trap_line=$(/usr/bin/grep -nF \
    "trap 'recover_fixed_services || true' EXIT HUP INT TERM" \
    "$postinstall_package" | /usr/bin/cut -d: -f1)
packaged_lifecycle_line=$(/usr/bin/grep -nFx '"$lifecycle" install' "$postinstall_package" | /usr/bin/cut -d: -f1)
test "$packaged_trap_line" -lt "$packaged_lifecycle_line"
/usr/bin/grep -F '/bin/launchctl bootstrap "gui/$console_uid" "/Library/LaunchAgents/$identifier_prefix.user-agent.plist"' \
    "$expanded/Scripts/postinstall" >/dev/null
check_extracted_daemon_bundle
check_extracted_containment_bundle
check_extracted_app_bundle
check_extracted_executable /Library/Application\ Support/BrewMDM/brewmdm-user-agent app.brewmdm.user-agent
check_extracted_executable /Library/Application\ Support/BrewMDM/brewmdm-install-lifecycle app.brewmdm.install-lifecycle
check_extracted_executable /Library/Application\ Support/BrewMDM/brewmdm-command-observer app.brewmdm.command-observer
check_extracted_executable /Library/Application\ Support/BrewMDM/brewmdm-endpoint-apply app.brewmdm.endpoint-apply
check_extracted_executable /Library/Application\ Support/BrewMDM/brewmdm-script-runner app.brewmdm.script-runner
check_extracted_executable /Library/PrivilegedHelperTools/app.brewmdm.root-helper app.brewmdm.root-helper
check_extracted_executable /usr/local/bin/brewmdm app.brewmdm.cli
check_extracted_uninstaller
check_extracted_daemon_plist
check_extracted_apply_plist
check_extracted_plist /Library/LaunchDaemons/app.brewmdm.scripts.plist
check_scripts_plist "$expanded/Payload/Library/LaunchDaemons/app.brewmdm.scripts.plist" app.brewmdm
check_extracted_containment_plist
check_extracted_root_helper_plist
check_extracted_plist /Library/LaunchAgents/app.brewmdm.user-agent.plist

assert_no_tree_literal uk.brewmdm "$expanded/Payload" "$expanded/Scripts"
assert_no_tree_literal __BREWMDM_PRODUCT_IDENTIFIER_PREFIX__ \
    "$expanded/Payload" "$expanded/Scripts"

if [ "$production_gap_status" -ne 0 ]; then
    echo 'package skeleton reached the expected production-gap boundary' >&2
    exit "$production_gap_status"
fi

echo 'package skeleton passed'
