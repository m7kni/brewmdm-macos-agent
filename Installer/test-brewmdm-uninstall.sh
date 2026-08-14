#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
temporary_root=$(mktemp -d "${TMPDIR:-/tmp}/brewmdm-uninstall-test.XXXXXX")
case "$temporary_root" in
  "${TMPDIR:-/tmp}"/brewmdm-uninstall-test.*) ;;
  *) echo 'unexpected temporary path' >&2; exit 1 ;;
esac
trap 'rm -rf -- "$temporary_root"' EXIT HUP INT TERM
identifier_prefix=app.brewmdm
state="$temporary_root/services"
events="$temporary_root/events"
lifecycle="$temporary_root/lifecycle"
fake_launchctl="$temporary_root/launchctl"
fake_rm="$temporary_root/rm"

printf '%s\n' \
  "system/$identifier_prefix.apply" \
  "system/$identifier_prefix.containment" \
  "system/$identifier_prefix.root-helper" \
  "system/$identifier_prefix.daemon" \
  "gui/501/$identifier_prefix.user-agent" > "$state"

reset_services() {
  printf '%s\n' \
    "system/$identifier_prefix.apply" \
    "system/$identifier_prefix.containment" \
    "system/$identifier_prefix.root-helper" \
    "system/$identifier_prefix.daemon" \
    "gui/501/$identifier_prefix.user-agent" > "$state"
}

cat > "$fake_launchctl" <<'EOF'
#!/bin/sh
set -eu
state=${BREWMDM_TEST_SERVICE_STATE:?}
events=${BREWMDM_TEST_EVENTS:?}
command=$1
shift
case "$command" in
  print)
    grep -Fx "$1" "$state" >/dev/null
    ;;
  bootout)
    target=$1
    printf 'bootout %s\n' "$target" >> "$events"
    if [ "${BREWMDM_TEST_BOOTOUT_FAILURE:-}" = "$target" ]; then exit 71; fi
    grep -Fxv "$target" "$state" > "$state.next" || true
    mv "$state.next" "$state"
    ;;
  *) exit 64 ;;
esac
EOF
chmod 700 "$fake_launchctl"

cat > "$fake_rm" <<'EOF'
#!/bin/sh
set -eu
printf 'rm %s\n' "$*" >> "${BREWMDM_TEST_EVENTS:?}"
exec /bin/rm "$@"
EOF
chmod 700 "$fake_rm"

transform_uninstaller() {
  output=$1
  sed \
    -e "s|/bin/launchctl|$fake_launchctl|g" \
    -e "s|/bin/rm|$fake_rm|g" \
    -e "s|/usr/bin/id -u|printf 0|g" \
    -e "s|/usr/bin/stat -f '%u' /dev/console|printf 501|g" \
    -e "s|/Library/Application Support/BrewMDM/brewmdm-install-lifecycle|$lifecycle|g" \
    -e "s|__BREWMDM_PRODUCT_IDENTIFIER_PREFIX__|$identifier_prefix|g" \
    -e "s|/Library/Application Support/BrewMDM|$temporary_root/library|g" \
    -e "s|/Library/LaunchDaemons|$temporary_root/launchdaemons|g" \
    -e "s|/Library/LaunchAgents|$temporary_root/launchagents|g" \
    -e "s|/Library/PrivilegedHelperTools|$temporary_root/helpers|g" \
    -e "s|/Applications|$temporary_root/applications|g" \
    -e "s|/usr/local/bin|$temporary_root/bin|g" \
    -e "s|/private/var/db|$temporary_root/db|g" \
    "$repo_root/Installer/brewmdm-uninstall" > "$output"
  chmod 700 "$output"
}

make_assets() {
  /bin/mkdir -p "$temporary_root/library" "$temporary_root/launchdaemons" \
    "$temporary_root/launchagents" "$temporary_root/helpers" \
    "$temporary_root/applications/BrewMDM.app" "$temporary_root/bin" \
    "$temporary_root/db/brewmdm-installer" "$temporary_root/db/brewmdm"
  for suffix in root-helper daemon containment apply; do
    : > "$temporary_root/launchdaemons/$identifier_prefix.$suffix.plist"
  done
  : > "$temporary_root/launchagents/$identifier_prefix.user-agent.plist"
  : > "$temporary_root/helpers/$identifier_prefix.root-helper"
  : > "$temporary_root/applications/BrewMDM.app/marker"
  : > "$temporary_root/library/brewmdm-uninstall"
  : > "$temporary_root/library/brewmdm-user-agent"
  : > "$temporary_root/library/brewmdm-endpoint-apply"
  : > "$temporary_root/library/BrewMDMDaemon.app"
  : > "$temporary_root/library/BrewMDMContainment.app"
  : > "$temporary_root/bin/brewmdm"
  : > "$temporary_root/db/brewmdm-installer/endpoint-update-apply-v1.pkg"
  : > "$temporary_root/db/brewmdm-installer/.endpoint-update-apply-v1.lock"
  : > "$temporary_root/db/brewmdm-installer/endpoint-update-apply-attempts-v1.json"
  : > "$temporary_root/db/brewmdm-installer/.endpoint-update-apply-attempts-v1.json.tmp"
  : > "$temporary_root/db/brewmdm/endpoint-update-apply-failure-v1.json"
  : > "$temporary_root/db/brewmdm/.endpoint-update-apply-failure-v1.lock"
  : > "$temporary_root/db/brewmdm/.endpoint-update-apply-failure-v1.json.tmp"
}

run_uninstaller() {
  script=$1
  lifecycle_status=$2
  printf '#!/bin/sh\nprintf "lifecycle uninstall\\n" >> "%s"\nexit %s\n' "$events" "$lifecycle_status" > "$lifecycle"
  chmod 700 "$lifecycle"
  BREWMDM_TEST_SERVICE_STATE="$state" BREWMDM_TEST_EVENTS="$events" "$script"
}

assert_ordered_success() {
  script=$1
  : > "$events"
  reset_services
  make_assets
  run_uninstaller "$script" 0
  expected="bootout system/$identifier_prefix.apply
bootout system/$identifier_prefix.containment
bootout system/$identifier_prefix.root-helper
bootout system/$identifier_prefix.daemon
bootout gui/501/$identifier_prefix.user-agent
lifecycle uninstall"
  actual=$(sed -n '1,6p' "$events")
  [ "$actual" = "$expected" ] || return 1
  test ! -e "$temporary_root/launchdaemons/$identifier_prefix.apply.plist"
  test ! -e "$temporary_root/launchagents/$identifier_prefix.user-agent.plist"
  test ! -e "$temporary_root/helpers/$identifier_prefix.root-helper"
  test ! -e "$temporary_root/library/brewmdm-uninstall"
  test ! -e "$temporary_root/applications/BrewMDM.app"
}

assert_lifecycle_failure_stops_removal() {
  script=$1
  : > "$events"
  reset_services
  make_assets
  set +e
  run_uninstaller "$script" 42
  status=$?
  set -e
  [ "$status" -eq 42 ] || return 1
  grep -Fx 'lifecycle uninstall' "$events" >/dev/null || return 1
  ! grep -q '^rm ' "$events" || return 1
  test -e "$temporary_root/launchdaemons/$identifier_prefix.apply.plist"
  test -e "$temporary_root/helpers/$identifier_prefix.root-helper"
}

uninstaller="$temporary_root/brewmdm-uninstall"
transform_uninstaller "$uninstaller"

# Deliberate mutant: swallowing lifecycle failure would destroy files after a
# failed teardown. The catching case must reject it before current production
# is accepted.
mutant="$temporary_root/brewmdm-uninstall-lifecycle-mutant"
sed 's#"$lifecycle" uninstall#"$lifecycle" uninstall || true#' "$uninstaller" > "$mutant"
chmod 700 "$mutant"
if assert_lifecycle_failure_stops_removal "$mutant"; then
  echo 'uninstaller lifecycle-failure mutant unexpectedly passed' >&2
  exit 1
fi
echo 'red: uninstaller lifecycle-failure mutant was rejected'

assert_lifecycle_failure_stops_removal "$uninstaller"
assert_ordered_success "$uninstaller"
echo 'green: full transformed uninstaller preserves failure and removes derived assets in order'

# A bootout failure must stop before lifecycle and removals, preserving its
# native non-zero status instead of continuing into destructive cleanup.
: > "$events"
reset_services
make_assets
set +e
BREWMDM_TEST_SERVICE_STATE="$state" BREWMDM_TEST_EVENTS="$events" \
  BREWMDM_TEST_BOOTOUT_FAILURE="system/$identifier_prefix.containment" "$uninstaller"
bootout_status=$?
set -e
[ "$bootout_status" -eq 71 ] || { echo "bootout failure exited $bootout_status" >&2; exit 1; }
! grep -q '^lifecycle ' "$events" || { echo 'lifecycle ran after bootout failure' >&2; exit 1; }
! grep -q '^rm ' "$events" || { echo 'removal ran after bootout failure' >&2; exit 1; }
test -e "$temporary_root/launchdaemons/$identifier_prefix.containment.plist"

echo 'uninstaller full lifecycle harness passed'
