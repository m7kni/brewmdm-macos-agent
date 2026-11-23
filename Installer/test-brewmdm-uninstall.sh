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
fake_pgrep="$temporary_root/pgrep"
fake_sleep="$temporary_root/sleep"
fake_rm="$temporary_root/rm"
late_writer_signal="$temporary_root/daemon-booted"
late_writer_artifact="$temporary_root/db/brewmdm/endpoint-log-status.v1"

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
    target=$1
    if [ "${BREWMDM_TEST_PRINT_FAILURE:-}" = "$target" ]; then
      exit "${BREWMDM_TEST_PRINT_STATUS:-70}"
    fi
    grep -Fx "$target" "$state" >/dev/null || exit 113
    ;;
  bootout)
    target=$1
    printf 'bootout %s\n' "$target" >> "$events"
    if [ "${BREWMDM_TEST_BOOTOUT_FAILURE:-}" = "$target" ]; then exit 71; fi
    grep -Fxv "$target" "$state" > "$state.next" || true
    mv "$state.next" "$state"
    if [ "$target" = "system/app.brewmdm.daemon" ] && [ -n "${BREWMDM_TEST_LATE_WRITER_SIGNAL:-}" ]; then
      : > "$BREWMDM_TEST_LATE_WRITER_SIGNAL"
    fi
    ;;
  *) exit 64 ;;
esac
EOF
chmod 700 "$fake_launchctl"

cat > "$fake_pgrep" <<'EOF'
#!/bin/sh
set -eu
test "$1" = -f
test "$2" = "${BREWMDM_TEST_EXPECTED_PGREP_PATTERN:?}"
if [ -n "${BREWMDM_TEST_PGREP_STATUS:-}" ]; then
  exit "$BREWMDM_TEST_PGREP_STATUS"
fi
test -e "${BREWMDM_TEST_LATE_WRITER_SIGNAL:?}"
late_writer_pid=${BREWMDM_TEST_LATE_WRITER_PID:-}
test -n "$late_writer_pid"
/bin/kill -0 "$late_writer_pid" >/dev/null 2>&1
EOF
chmod 700 "$fake_pgrep"

cat > "$fake_sleep" <<'EOF'
#!/bin/sh
set -eu
if [ "${BREWMDM_TEST_FAST_SLEEP:-}" = 1 ]; then exit 0; fi
exec /bin/sleep "$@"
EOF
chmod 700 "$fake_sleep"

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
    -e "s|/usr/bin/pgrep|$fake_pgrep|g" \
    -e "s|/bin/sleep|$fake_sleep|g" \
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

make_directories() {
  /bin/mkdir -p "$temporary_root/library" "$temporary_root/launchdaemons" \
    "$temporary_root/launchagents" "$temporary_root/helpers" \
    "$temporary_root/applications" "$temporary_root/bin" \
    "$temporary_root/db/brewmdm-installer" "$temporary_root/db/brewmdm"
}

make_assets() {
  make_directories
  /bin/mkdir -p "$temporary_root/applications/BrewMDM.app"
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
  printf '#!/bin/sh\nprintf "lifecycle uninstall\\n" >> "%s"\n/bin/rm -f -- "%s"\nexit %s\n' \
    "$events" "$late_writer_artifact" "$lifecycle_status" > "$lifecycle"
  chmod 700 "$lifecycle"
  BREWMDM_TEST_SERVICE_STATE="$state" BREWMDM_TEST_EVENTS="$events" \
    BREWMDM_TEST_LATE_WRITER_PID="${late_writer_pid:-}" \
    BREWMDM_TEST_LATE_WRITER_SIGNAL="$late_writer_signal" \
    BREWMDM_TEST_EXPECTED_PGREP_PATTERN="^$temporary_root/library/BrewMDMDaemon\\.app/Contents/MacOS/brewmdmd([[:space:]]|$)" \
    "$script"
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

# The daemon may still hold a status-store write after launchd accepts bootout.
# Its late write must finish before lifecycle cleanup, or it recreates endpoint
# state that the uninstaller has just proved absent.
assert_late_writer_is_quiesced_before_lifecycle_cleanup() {
  script=$1
  : > "$events"
  reset_services
  make_assets
  rm -f -- "$late_writer_signal" "$late_writer_artifact"
  (
    while [ ! -e "$late_writer_signal" ]; do /bin/sleep 0.01; done
    /bin/sleep 5
    : > "$late_writer_artifact"
  ) &
  late_writer_pid=$!
  set +e
  run_uninstaller "$script" 0
  uninstaller_status=$?
  set -e
  if [ "$uninstaller_status" -ne 0 ]; then
    /bin/kill "$late_writer_pid" >/dev/null 2>&1 || true
    wait "$late_writer_pid" >/dev/null 2>&1 || true
    unset late_writer_pid
    return "$uninstaller_status"
  fi
  wait "$late_writer_pid"
  unset late_writer_pid
  test ! -e "$late_writer_artifact"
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
assert_late_writer_is_quiesced_before_lifecycle_cleanup "$uninstaller"
echo 'green: full transformed uninstaller preserves failure and removes derived assets in order'

# launchctl inspection errors other than the observed missing-service status
# must not become evidence that a KeepAlive service is absent.
: > "$events"
reset_services
make_assets
set +e
BREWMDM_TEST_PRINT_FAILURE="system/$identifier_prefix.containment" \
  BREWMDM_TEST_PRINT_STATUS=70 run_uninstaller "$uninstaller" 0
print_failure_status=$?
set -e
unset BREWMDM_TEST_PRINT_FAILURE BREWMDM_TEST_PRINT_STATUS
[ "$print_failure_status" -eq 70 ] || { echo "print failure exited $print_failure_status" >&2; exit 1; }
! grep -q '^lifecycle ' "$events" || { echo 'lifecycle ran after print failure' >&2; exit 1; }
! grep -q '^rm ' "$events" || { echo 'removal ran after print failure' >&2; exit 1; }

# pgrep distinguishes absence (1) from invocation/internal errors (2/3). An
# internal error must fail before cleanup rather than proving quiescence.
: > "$events"
reset_services
make_assets
set +e
BREWMDM_TEST_PGREP_STATUS=3 run_uninstaller "$uninstaller" 0
pgrep_failure_status=$?
set -e
unset BREWMDM_TEST_PGREP_STATUS
[ "$pgrep_failure_status" -eq 75 ] || { echo "pgrep failure exited $pgrep_failure_status" >&2; exit 1; }
! grep -q '^lifecycle ' "$events" || { echo 'lifecycle ran after pgrep failure' >&2; exit 1; }
! grep -q '^rm ' "$events" || { echo 'removal ran after pgrep failure' >&2; exit 1; }

# A writer that never exits reaches the fixed 30-second logical budget. The
# harness skips real sleeping while preserving every poll and the exit path.
: > "$events"
reset_services
make_assets
: > "$late_writer_signal"
late_writer_pid=$$
set +e
BREWMDM_TEST_FAST_SLEEP=1 run_uninstaller "$uninstaller" 0
quiescence_timeout_status=$?
set -e
unset BREWMDM_TEST_FAST_SLEEP
unset late_writer_pid
[ "$quiescence_timeout_status" -eq 75 ] || { echo "quiescence timeout exited $quiescence_timeout_status" >&2; exit 1; }
! grep -q '^lifecycle ' "$events" || { echo 'lifecycle ran after quiescence timeout' >&2; exit 1; }
! grep -q '^rm ' "$events" || { echo 'removal ran after quiescence timeout' >&2; exit 1; }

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

# Interrupted state. An uninstall can be killed or fail part way, so a re-run
# must converge from any half-removed state: it removes what remains, treats
# what is already gone as done, exits 0, and leaves no owned path behind. It
# must not touch anything it does not own.
sentinel_name=unrelated-keep
owned_paths() {
  for suffix in root-helper daemon containment apply; do
    printf '%s\n' "$temporary_root/launchdaemons/$identifier_prefix.$suffix.plist"
  done
  printf '%s\n' \
    "$temporary_root/launchagents/$identifier_prefix.user-agent.plist" \
    "$temporary_root/helpers/$identifier_prefix.root-helper" \
    "$temporary_root/library/BrewMDMDaemon.app" \
    "$temporary_root/library/BrewMDMContainment.app" \
    "$temporary_root/applications/BrewMDM.app" \
    "$temporary_root/library/brewmdm-user-agent" \
    "$temporary_root/library/brewmdm-endpoint-apply" \
    "$temporary_root/library/brewmdm-uninstall" \
    "$temporary_root/bin/brewmdm" \
    "$temporary_root/db/brewmdm-installer/endpoint-update-apply-v1.pkg" \
    "$temporary_root/db/brewmdm-installer/.endpoint-update-apply-v1.lock" \
    "$temporary_root/db/brewmdm-installer/endpoint-update-apply-attempts-v1.json" \
    "$temporary_root/db/brewmdm-installer/.endpoint-update-apply-attempts-v1.json.tmp" \
    "$temporary_root/db/brewmdm/endpoint-update-apply-failure-v1.json" \
    "$temporary_root/db/brewmdm/.endpoint-update-apply-failure-v1.lock" \
    "$temporary_root/db/brewmdm/.endpoint-update-apply-failure-v1.json.tmp" \
    "$temporary_root/db/brewmdm/endpoint-log-stream.v1.json" \
    "$temporary_root/db/brewmdm/.endpoint-log-stream.v1.json.lock" \
    "$temporary_root/db/brewmdm/.endpoint-log-stream.v1.json.tmp"
}

reset_interrupted_case() {
  : > "$events"
  rm -f -- "$late_writer_signal" "$late_writer_artifact"
  rm -rf -- "${temporary_root:?}/library" "${temporary_root:?}/launchdaemons" \
    "${temporary_root:?}/launchagents" "${temporary_root:?}/helpers" \
    "${temporary_root:?}/applications" "${temporary_root:?}/bin" "${temporary_root:?}/db"
  make_directories
  : > "$temporary_root/library/$sentinel_name"
  : > "$temporary_root/db/brewmdm-installer/$sentinel_name"
}

assert_nothing_owned_remains() {
  [ ! -s "$state" ] || { echo 'a service is still loaded' >&2; return 1; }
  owned_paths > "$temporary_root/owned"
  while IFS= read -r owned; do
    if [ -e "$owned" ] || [ -L "$owned" ]; then
      echo "owned path remains: $owned" >&2
      return 1
    fi
  done < "$temporary_root/owned"
  leftovers=$(find "$temporary_root/library" "$temporary_root/launchdaemons" \
    "$temporary_root/launchagents" "$temporary_root/helpers" \
    "$temporary_root/applications" "$temporary_root/bin" \
    "$temporary_root/db" -mindepth 1 ! -type d ! -name "$sentinel_name")
  [ -z "$leftovers" ] || { echo "unowned leftovers: $leftovers" >&2; return 1; }
  test -e "$temporary_root/library/$sentinel_name" || return 1
  test -e "$temporary_root/db/brewmdm-installer/$sentinel_name" || return 1
}

# Runs the uninstaller against whatever state the caller left on disk and
# requires exit 0 with nothing owned remaining.
assert_converges() {
  script=$1
  set +e
  run_uninstaller "$script" 0
  converge_status=$?
  set -e
  [ "$converge_status" -eq 0 ] || { echo "uninstall exited $converge_status" >&2; return 1; }
  assert_nothing_owned_remains
}

# A killed run: the daemons are already booted out and part of the payload is
# gone, but the remainder, including a lock and a temporary file, is not.
assert_half_removed_state_converges() {
  script=$1
  reset_interrupted_case
  make_assets
  : > "$temporary_root/db/brewmdm/endpoint-log-stream.v1.json"
  : > "$temporary_root/db/brewmdm/.endpoint-log-stream.v1.json.lock"
  rm -f -- "$temporary_root"/launchdaemons/*.plist "$temporary_root/helpers/$identifier_prefix.root-helper" \
    "$temporary_root/library/BrewMDMDaemon.app" "$temporary_root/bin/brewmdm" \
    "$temporary_root/db/brewmdm-installer/endpoint-update-apply-v1.pkg" \
    "$temporary_root/db/brewmdm/endpoint-update-apply-failure-v1.json"
  printf '%s\n' "gui/501/$identifier_prefix.user-agent" > "$state"
  assert_converges "$script"
}

# The payload file the daemons would have used is already absent.
assert_one_payload_file_absent_converges() {
  script=$1
  reset_interrupted_case
  make_assets
  reset_services
  rm -f -- "$temporary_root/library/brewmdm-endpoint-apply"
  assert_converges "$script"
}

# Everything else is gone and only a lock remains.
assert_lone_lock_converges() {
  script=$1
  for lock in \
    "$temporary_root/db/brewmdm/.endpoint-update-apply-failure-v1.lock" \
    "$temporary_root/db/brewmdm/.endpoint-log-stream.v1.json.lock" \
    "$temporary_root/db/brewmdm-installer/.endpoint-update-apply-v1.lock"
  do
    reset_interrupted_case
    : > "$state"
    : > "$lock"
    assert_converges "$script" || return 1
  done
}

# A completed run followed by another: nothing is loaded, nothing is left, and
# the second run neither fails nor boots anything out.
assert_rerun_after_completion_converges() {
  script=$1
  reset_interrupted_case
  make_assets
  reset_services
  assert_converges "$script" || return 1
  : > "$events"
  assert_converges "$script" || return 1
  ! grep -q '^bootout ' "$events" || return 1
}

# Deliberate mutant: an uninstaller that forgets one lock must be rejected by
# the lone-lock case, so that case is shown to fail before production passes.
lock_mutant="$temporary_root/brewmdm-uninstall-lock-mutant"
sed '/endpoint-update-apply-failure-v1\.lock/d' "$uninstaller" > "$lock_mutant"
chmod 700 "$lock_mutant"
if assert_lone_lock_converges "$lock_mutant" 2>/dev/null; then
  echo 'uninstaller forgotten-lock mutant unexpectedly passed' >&2
  exit 1
fi
if assert_half_removed_state_converges "$lock_mutant" 2>/dev/null; then
  echo 'uninstaller forgotten-lock mutant passed the half-removed case' >&2
  exit 1
fi
echo 'red: uninstaller forgotten-lock mutant was rejected'

assert_half_removed_state_converges "$uninstaller" || { echo 'half-removed state did not converge' >&2; exit 1; }
assert_one_payload_file_absent_converges "$uninstaller" || { echo 'one absent payload file did not converge' >&2; exit 1; }
assert_lone_lock_converges "$uninstaller" || { echo 'a lone lock did not converge' >&2; exit 1; }
assert_rerun_after_completion_converges "$uninstaller" || { echo 'a re-run after completion did not converge' >&2; exit 1; }
echo 'green: interrupted uninstall states converge to nothing owned'

echo 'uninstaller full lifecycle harness passed'
