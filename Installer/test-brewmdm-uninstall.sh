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
if [ "${1:-}" = account-readback ]; then identifier_prefix=uk.brewmdm; fi
state="$temporary_root/services"
events="$temporary_root/events"
lifecycle="$temporary_root/library/brewmdm-install-lifecycle"
manifest="$repo_root/Installer/uninstall-owned-set.v1.tsv"
pathmap="$temporary_root/pathmap.sed"
receipts="$temporary_root/receipts"
fake_pkgutil="$temporary_root/fake-pkgutil"
install_state_file="$temporary_root/db/brewmdm-installer/install-state.v1"
tab=$(printf '\t')
export BREWMDM_TEST_RECEIPTS="$receipts"
prelude="$temporary_root/prelude.sh"
late_writer_signal="$temporary_root/daemon-booted"
late_writer_artifact="$temporary_root/db/brewmdm/endpoint-log-status.v1"

printf '%s\n' \
  "system/$identifier_prefix.scripts" \
  "system/$identifier_prefix.apply" \
  "system/$identifier_prefix.containment" \
  "system/$identifier_prefix.root-helper" \
  "system/$identifier_prefix.daemon" \
  "gui/501/$identifier_prefix.user-agent" > "$state"

reset_services() {
  printf '%s\n' \
    "system/$identifier_prefix.scripts" \
    "system/$identifier_prefix.apply" \
    "system/$identifier_prefix.containment" \
    "system/$identifier_prefix.root-helper" \
    "system/$identifier_prefix.daemon" \
    "gui/501/$identifier_prefix.user-agent" > "$state"
}

# The tools the uninstaller calls are shell functions placed at the top of the
# transformed script, which saves a process per call. Each keeps the contract
# of the real tool the script depends on.
cat > "$prelude" <<'EOF'
state_has() {
  while IFS= read -r state_line; do
    [ "$state_line" = "$1" ] && return 0
  done < "${BREWMDM_TEST_SERVICE_STATE:?}"
  return 1
}

fake_launchctl() {
  launchctl_command=$1
  shift
  case "$launchctl_command" in
    print)
      target=$1
      if [ "${BREWMDM_TEST_PRINT_FAILURE:-}" = "$target" ]; then
        return "${BREWMDM_TEST_PRINT_STATUS:-70}"
      fi
      state_has "$target" || return 113
      ;;
    bootout)
      target=$1
      printf 'bootout %s\n' "$target" >> "$BREWMDM_TEST_EVENTS"
      if [ "${BREWMDM_TEST_BOOTOUT_FAILURE:-}" = "$target" ]; then return 71; fi
      # launchd answers before the job has gone.
      if [ "${BREWMDM_TEST_BOOTOUT_STICKY:-}" = "$target" ]; then return 0; fi
      while IFS= read -r state_line; do
        [ "$state_line" = "$target" ] || printf '%s\n' "$state_line"
      done < "$BREWMDM_TEST_SERVICE_STATE" > "$BREWMDM_TEST_SERVICE_STATE.next"
      /bin/mv "$BREWMDM_TEST_SERVICE_STATE.next" "$BREWMDM_TEST_SERVICE_STATE"
      if [ "$target" = "system/app.brewmdm.daemon" ] && [ -n "${BREWMDM_TEST_LATE_WRITER_SIGNAL:-}" ]; then
        : > "$BREWMDM_TEST_LATE_WRITER_SIGNAL"
      fi
      ;;
    *) return 64 ;;
  esac
}

fake_id() {
  if [ "$#" -eq 1 ] && [ "$1" = -u ]; then
    printf '0\n'
    return 0
  fi
  if [ "$#" -eq 2 ] && [ "$1" = -u ] && [ "$2" = brewmdm ]; then
    if [ "${BREWMDM_TEST_DAEMON_LOOKUP_FAILED:-0}" = 1 ]; then
      return 1
    fi
    printf '502\n'
    return 0
  fi
  return 99
}

fake_pgrep() {
  pgrep_user=
  if [ "$#" -ge 2 ] && [ "$1" = -u ]; then
    case "$2" in
      brewmdm)
        [ "${BREWMDM_TEST_DAEMON_LOOKUP_FAILED:-0}" = 0 ] || return 2
        pgrep_user=502
        ;;
      502) pgrep_user=502 ;;
      *) return 99 ;;
    esac
    shift 2
  fi
  [ "$#" -eq 2 ] || return 99
  [ "$1" = -f ] || return 99
  [ "$2" = "${BREWMDM_TEST_EXPECTED_PGREP_PATTERN:?}" ] || return 99
  if [ -n "${BREWMDM_TEST_PGREP_STATUS:-}" ]; then
    return "$BREWMDM_TEST_PGREP_STATUS"
  fi
  [ -e "${BREWMDM_TEST_LATE_WRITER_SIGNAL:?}" ] || return 1
  late_writer_pid=${BREWMDM_TEST_LATE_WRITER_PID:-}
  [ -n "$late_writer_pid" ] || return 1
  late_writer_user=${BREWMDM_TEST_LATE_WRITER_USER:-502}
  if [ -n "$pgrep_user" ] && [ "$late_writer_user" != "$pgrep_user" ]; then
    return 1
  fi
  kill -0 "$late_writer_pid" >/dev/null 2>&1
}

fake_sleep() {
  if [ "${BREWMDM_TEST_FAST_SLEEP:-}" = 1 ]; then return 0; fi
  /bin/sleep "$@"
}

logged_rm() {
  # The rm on Linux has no -x, so the events and the removal leave it out.
  stays_on_volume=0
  if [ "$1" = -rfx ]; then stays_on_volume=1; shift; set -- -rf "$@"; fi
  printf 'rm %s\n' "$*" >> "$BREWMDM_TEST_EVENTS"
  # A mount point itself cannot go. Without -x the files on it do.
  if [ -n "${BREWMDM_TEST_MOUNT:-}" ] && [ "${3:-}" = "${BREWMDM_TEST_MOUNT%%/runs/*}" ]; then
    if [ "$stays_on_volume" = 0 ]; then /bin/rm -rf -- "$BREWMDM_TEST_MOUNT/file"; fi
    find "$3" ! -path "$BREWMDM_TEST_MOUNT" ! -path "$BREWMDM_TEST_MOUNT/*" -delete 2>/dev/null || true
    return 1
  fi
  /bin/rm "$@"
}
logged_rmdir() { printf 'rmdir %s\n' "$*" >> "$BREWMDM_TEST_EVENTS"; /bin/rmdir "$@"; }
EOF

# A package receipt database: pkg-info exits 1 for an unknown identifier, as
# the real tool does, and a test can force any other status.
cat > "$fake_pkgutil" <<'EOF'
#!/bin/sh
set -eu
events=${BREWMDM_TEST_EVENTS:?}
receipts=${BREWMDM_TEST_RECEIPTS:?}
case "$1" in
  --pkg-info)
    printf 'pkgutil --pkg-info %s\n' "$2" >> "$events"
    if [ -n "${BREWMDM_TEST_PKGUTIL_INFO_STATUS:-}" ]; then exit "$BREWMDM_TEST_PKGUTIL_INFO_STATUS"; fi
    if [ "${BREWMDM_TEST_PKGUTIL_FORGET_MODE:-}" = readback-error ] &&
      grep -Fx "pkgutil --forget $2" "$events" >/dev/null; then
      exit 2
    fi
    grep -Fx "$2" "$receipts" >/dev/null || exit 1
    ;;
  --forget)
    printf 'pkgutil --forget %s\n' "$2" >> "$events"
    grep -Fx "$2" "$receipts" >/dev/null || exit 1
    if [ "${BREWMDM_TEST_PKGUTIL_FORGET_MODE:-}" = stays-present ]; then exit 0; fi
    grep -Fxv "$2" "$receipts" > "$receipts.next" || true
    mv "$receipts.next" "$receipts"
    ;;
  *) exit 64 ;;
esac
EOF
chmod 700 "$fake_pkgutil"

# One path map serves the uninstaller and the manifest, so a manifest row and
# the uninstaller line for it land on the same fake path.
cat > "$pathmap" <<EOF
s|__BREWMDM_PRODUCT_IDENTIFIER_PREFIX__|$identifier_prefix|g
s|/Library/Application Support/BrewMDM|$temporary_root/library|g
s|/Library/LaunchDaemons|$temporary_root/launchdaemons|g
s|/Library/LaunchAgents|$temporary_root/launchagents|g
s|/Library/PrivilegedHelperTools|$temporary_root/helpers|g
s|/Applications|$temporary_root/applications|g
s|/usr/local/bin|$temporary_root/bin|g
s|/private/var/db|$temporary_root/db|g
s|/private/etc|$temporary_root/etc|g
s|^/opt/|$temporary_root/opt/|g
EOF

map_path() {
  printf '%s\n' "$1" | sed -f "$pathmap"
}

transform_uninstaller() {
  output=$1
  sed \
    -e "s|/bin/launchctl|fake_launchctl|g" \
    -e "s|/usr/bin/pgrep|fake_pgrep|g" \
    -e "s|/bin/sleep|fake_sleep|g" \
    -e "s|/bin/rmdir|logged_rmdir|g" \
    -e "s|/bin/rm|logged_rm|g" \
    -e "s|/usr/sbin/pkgutil|$fake_pkgutil|g" \
    -e "s|/usr/bin/id|fake_id|g" \
    -e "s|/usr/bin/stat -f '%u' /dev/console|printf 501|g" \
    -f "$pathmap" \
    "$repo_root/Installer/brewmdm-uninstall" > "$output.body"
  { printf '#!/bin/sh\n'; cat "$prelude"; tail -n +2 "$output.body"; } > "$output"
  chmod 700 "$output"
}

make_directories() {
  /bin/mkdir -p "$temporary_root/library" "$temporary_root/launchdaemons" \
    "$temporary_root/launchagents" "$temporary_root/helpers" \
    "$temporary_root/applications" "$temporary_root/bin" \
    "$temporary_root/etc" "$temporary_root/opt" \
    "$temporary_root/db/brewmdm-installer" "$temporary_root/db/brewmdm"
  xargs -0 /bin/mkdir -p < "$temporary_root/parents0"
}

# The manifest is the one description of the owned set. Rows come out as
# "path<TAB>kind<TAB>origin<TAB>remover".
manifest_rows() {
  grep -v -e '^#' -e '^$' "$manifest"
}

# Each row once more with its path mapped, so no case forks sed per row:
# "path<TAB>kind<TAB>origin<TAB>remover<TAB>mapped path".
manifest_rows > "$temporary_root/rows-original"
sed -f "$pathmap" "$temporary_root/rows-original" | cut -f 1 > "$temporary_root/rows-mapped"
paste "$temporary_root/rows-original" "$temporary_root/rows-mapped" > "$temporary_root/rows"

paths_for() {
  # paths_for <remover> [kind]: absolute manifest paths, one per line
  awk -F '\t' -v remover="$1" -v kind="${2:-}" \
    '$4 == remover && (kind == "" || $2 == kind) { print $1 }' "$temporary_root/rows"
}

mapped_for() {
  # mapped_for <remover> [kind]: the same rows as fake paths
  awk -F '\t' -v remover="$1" -v kind="${2:-}" \
    '$4 == remover && (kind == "" || $2 == kind) { print $5 }' "$temporary_root/rows"
}

# Only filesystem rows have parent directories; receipt IDs are not paths.
sed -n 's|/[^/]*$||p' "$temporary_root/rows-mapped" | LC_ALL=C sort -u | tr '\n' '\0' > "$temporary_root/parents0"

write_lifecycle_standin() {
  printf '#!/bin/sh\nprintf "lifecycle uninstall\\n" >> "%s"\n/bin/rm -f -- "%s" "%s"\nexit "${BREWMDM_TEST_LIFECYCLE_STATUS:-0}"\n' \
    "$events" "$late_writer_artifact" "$install_state_file" > "$1"
  chmod 700 "$1"
}

# plant_row <manifest path> <mapped path> <kind> <protected|owned>
plant_row() {
  mapped=$2
  case "$3" in
    directory|directory-if-empty|bundle)
      /bin/mkdir -p "$mapped"
      if [ "$3" != directory-if-empty ]; then
        if [ "$4" = protected ]; then printf 'protected:%s\n' "$1" > "$mapped/marker"; else : > "$mapped/marker"; fi
      fi
      ;;
    prefix-glob)
      : > "${mapped%\*}planted-by-the-harness"
      ;;
    receipt)
      printf '%s\n' "$mapped" >> "$receipts"
      ;;
    file)
      if [ "$mapped" = "$lifecycle" ]; then
        write_lifecycle_standin "$mapped"
      elif [ "$4" = protected ]; then
        printf 'protected:%s\n' "$1" > "$mapped"
      else
        : > "$mapped"
      fi
      ;;
    *) echo "unknown manifest kind $3" >&2; return 1 ;;
  esac
}

# The fake install is built from every manifest row the shell must remove, plus
# the install-state record the lifecycle owns.
make_assets() {
  make_directories
  : > "$receipts"
  awk -F '\t' '$4 == "shell" { print $1 "\t" $5 "\t" $2 }' "$temporary_root/rows" > "$temporary_root/plant-owned"
  while IFS="$tab" read -r planted_path planted_mapped planted_kind; do
    plant_row "$planted_path" "$planted_mapped" "$planted_kind" owned
  done < "$temporary_root/plant-owned"
  : > "$install_state_file"
}

# Everything the uninstaller must leave alone, with content to compare.
plant_protected() {
  awk -F '\t' '$4 == "kept" || $4 == "never" { print $1 "\t" $5 "\t" $2 }' "$temporary_root/rows" > "$temporary_root/plant-protected"
  while IFS="$tab" read -r planted_path planted_mapped planted_kind; do
    plant_row "$planted_path" "$planted_mapped" "$planted_kind" protected
  done < "$temporary_root/plant-protected"
  # The other variant's receipt is not this package's to forget.
  printf '%s\n' "uk.brewmdm.agent.test" >> "$receipts"
}

assert_protected_intact() {
  while IFS="$tab" read -r planted_path mapped planted_kind; do
    case "$planted_kind" in
      directory) target="$mapped/marker" ;;
      *) target=$mapped ;;
    esac
    [ "$(cat "$target" 2>/dev/null)" = "protected:$planted_path" ] || { echo "protected path changed: $planted_path" >&2; return 1; }
  done < "$temporary_root/plant-protected"
  grep -Fx 'uk.brewmdm.agent.test' "$receipts" >/dev/null || { echo 'the other variant receipt was forgotten' >&2; return 1; }
  ! grep -Fx 'pkgutil --forget uk.brewmdm.agent.test' "$events" >/dev/null || return 1
}

run_uninstaller() {
  script=$1
  lifecycle_status=$2
  BREWMDM_TEST_LIFECYCLE_STATUS="$lifecycle_status" \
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
  expected="bootout system/$identifier_prefix.scripts
bootout system/$identifier_prefix.apply
bootout system/$identifier_prefix.containment
bootout system/$identifier_prefix.root-helper
bootout system/$identifier_prefix.daemon
bootout gui/501/$identifier_prefix.user-agent
lifecycle uninstall"
  actual=$(sed -n '1,7p' "$events")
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

# The Swift fixture supplies the lifecycle's actual failure line. No binding,
# device key or staged capability is present. The lifecycle owns readback:
# neither success nor a persistent failure may replay the entire operation.
if [ "${1:-}" = account-readback ]; then
  printf '%s\n' "$2" > "$temporary_root/diagnostic"
  cat > "$temporary_root/lifecycle-fixture" <<'EOF'
#!/bin/sh
set -eu
[ "$1" = uninstall ] || exit 64
root=${BREWMDM_TEST_EVENTS%/*}
printf 'lifecycle uninstall\n' >> "$BREWMDM_TEST_EVENTS"
[ "$(grep -Fxc 'lifecycle uninstall' "$BREWMDM_TEST_EVENTS")" -eq 1 ] || exit 71
[ -f "$root/db/brewmdm-installer/install-state.v1" ] || exit 69
for record in user group; do
  if [ -f "$root/$record" ]; then
    rm "$root/$record"
  fi
done
if [ -f "$root/refuse" ]; then cat "$root/refuse" >&2; exit 70; fi
rm "$root/db/brewmdm-installer/install-state.v1"
EOF
  for scenario in fresh partial unrelated persistent; do
    : > "$events"
    make_assets
    plant_protected
    printf '%s\n' uk.brewmdm.agent.test app.brewmdm.agent.production > "$receipts"
    printf 'unrelated\n' > "$temporary_root/library/unrelated"
    cp "$temporary_root/lifecycle-fixture" "$lifecycle"
    chmod 700 "$lifecycle"
    case "$scenario" in
      fresh) : > "$temporary_root/user"; : > "$temporary_root/group" ;;
      partial) : > "$temporary_root/group" ;;
      unrelated) sed 's/service-account-removal/device-identity-key-removal/' "$temporary_root/diagnostic" > "$temporary_root/refuse"; expected=1 ;;
      persistent) cp "$temporary_root/diagnostic" "$temporary_root/refuse"; expected=1 ;;
    esac
    result=0
    run_uninstaller "$uninstaller" 0 || result=$?
    if [ -f "$temporary_root/refuse" ]; then
      [ "$result" = 70 ]
      [ -x "$lifecycle" ] && [ -f "$install_state_file" ] || exit 1
      grep -Fx 'uk.brewmdm.agent.test' "$receipts" >/dev/null
      if grep -q '^rm ' "$events"; then exit 1; fi
      [ "$(grep -Fxc 'lifecycle uninstall' "$events")" = "$expected" ]
      continue
    fi
    [ "$result" = 0 ] || exit "$result"
    [ ! -s "$state" ]
    [ ! -e "$temporary_root/user" ]
    [ ! -e "$temporary_root/group" ]
    [ ! -e "$install_state_file" ]
    [ ! -e "$lifecycle" ]
    [ ! -e "$temporary_root/library/brewmdm-uninstall" ]
    [ "$(cat "$receipts")" = app.brewmdm.agent.production ]
    [ "$(cat "$temporary_root/library/unrelated")" = unrelated ]
    while IFS="$tab" read -r path mapped kind; do
      if [ "$kind" = directory ]; then mapped="$mapped/marker"; fi
      [ "$(cat "$mapped")" = "protected:$path" ]
    done < "$temporary_root/plant-protected"
  done
  exit 0
fi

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

# A user can mount a volume inside the script runner's directory. The uninstall
# must leave the volume alone, remove everything else and then fail.
: > "$events"
reset_services
make_assets
mounted="$temporary_root/db/brewmdm-scripts/runs/one/tmp/volume"
/bin/mkdir -p "$mounted" "$temporary_root/db/brewmdm-scripts/records"
printf 'kept\n' > "$mounted/file"
: > "$temporary_root/db/brewmdm-scripts/records/history.v1.json"
set +e
BREWMDM_TEST_MOUNT="$mounted" run_uninstaller "$uninstaller" 0 2> "$temporary_root/mount-report"
mount_status=$?
set -e
unset BREWMDM_TEST_MOUNT
[ "$mount_status" -eq 74 ] || { echo "an uninstall with a mounted volume exited $mount_status" >&2; exit 1; }
[ "$(cat "$mounted/file" 2>/dev/null)" = kept ] || { echo 'the uninstall emptied a mounted volume' >&2; exit 1; }
[ ! -e "$temporary_root/db/brewmdm-scripts/records/history.v1.json" ] || { echo 'the script records were left behind' >&2; exit 1; }
mapped_for shell file > "$temporary_root/mount-files"
while IFS= read -r mapped; do
  [ ! -e "$mapped" ] || { echo "a mounted volume stopped the removal of $mapped" >&2; exit 1; }
done < "$temporary_root/mount-files"
[ ! -s "$receipts" ] || { echo 'a mounted volume kept the package receipt' >&2; exit 1; }
grep -F 'brewmdm-scripts; unmount any volume in it' "$temporary_root/mount-report" >/dev/null
/bin/rm -rf -- "$temporary_root/db/brewmdm-scripts"

# A script job that launchd cannot end within the wait still has a root script
# running, so nothing may be removed under it.
: > "$events"
reset_services
make_assets
set +e
BREWMDM_TEST_BOOTOUT_STICKY="system/$identifier_prefix.scripts" BREWMDM_TEST_FAST_SLEEP=1 \
  run_uninstaller "$uninstaller" 0
sticky_scripts_status=$?
set -e
unset BREWMDM_TEST_BOOTOUT_STICKY BREWMDM_TEST_FAST_SLEEP
[ "$sticky_scripts_status" -eq 75 ] || { echo "a script job that never ended exited $sticky_scripts_status" >&2; exit 1; }
[ "$(cat "$events")" = "bootout system/$identifier_prefix.scripts" ] || { echo 'the uninstall went on while a script still ran' >&2; exit 1; }

# A successful bootout can leave an update or a package operation winding down.
for writer in apply containment; do
  : > "$events"
  reset_services
  make_assets
  set +e
  BREWMDM_TEST_BOOTOUT_STICKY="system/$identifier_prefix.$writer" BREWMDM_TEST_FAST_SLEEP=1 \
    run_uninstaller "$uninstaller" 0
  writer_status=$?
  set -e
  unset BREWMDM_TEST_BOOTOUT_STICKY BREWMDM_TEST_FAST_SLEEP
  [ "$writer_status" -eq 75 ] || { echo "a live $writer job exited $writer_status" >&2; exit 1; }
  [ "$(tail -n 1 "$events")" = "bootout system/$identifier_prefix.$writer" ] || {
    echo "uninstall continued while $writer was running" >&2
    exit 1
  }
  test -e "$temporary_root/launchdaemons/$identifier_prefix.$writer.plist"
done

# A script that the runner started would end itself by stopping the runner.
: > "$events"
reset_services
make_assets
set +e
BREWMDM_SCRIPT_RUN=01890f2e-0000-7000-8000-000000000001 run_uninstaller "$uninstaller" 0 2> "$temporary_root/script-refusal"
script_refusal_status=$?
set -e
unset BREWMDM_SCRIPT_RUN
[ "$script_refusal_status" -eq 75 ] || { echo "an uninstall from a BrewMDM script exited $script_refusal_status" >&2; exit 1; }
[ ! -s "$events" ] || { echo 'an uninstall from a BrewMDM script reached teardown' >&2; exit 1; }
grep -F 'a BrewMDM script cannot remove the agent that runs it' "$temporary_root/script-refusal" >/dev/null

# pgrep distinguishes absence (1) from invocation/internal errors (2/3). An
# internal error must fail before cleanup rather than proving quiescence.
for lookup_failed in 0 1; do
  : > "$events"
  reset_services
  make_assets
  set +e
  BREWMDM_TEST_DAEMON_LOOKUP_FAILED="$lookup_failed" BREWMDM_TEST_PGREP_STATUS=3 run_uninstaller "$uninstaller" 0
  pgrep_failure_status=$?
  set -e
  unset BREWMDM_TEST_DAEMON_LOOKUP_FAILED BREWMDM_TEST_PGREP_STATUS
  [ "$pgrep_failure_status" -eq 75 ] || { echo "pgrep failure exited $pgrep_failure_status" >&2; exit 1; }
  ! grep -q '^lifecycle ' "$events" || { echo 'lifecycle ran after pgrep failure' >&2; exit 1; }
  ! grep -q '^rm ' "$events" || { echo 'removal ran after pgrep failure' >&2; exit 1; }
done

# A writer that never exits reaches the fixed 30-second logical budget. The
# harness skips real sleeping while preserving every poll and the exit path.
assert_writer_blocks_cleanup() {
  : > "$events"
  reset_services
  make_assets
  : > "$late_writer_signal"
  late_writer_pid=$$
  set +e
  BREWMDM_TEST_DAEMON_LOOKUP_FAILED="$2" BREWMDM_TEST_FAST_SLEEP=1 run_uninstaller "$1" 0
  quiescence_timeout_status=$?
  set -e
  unset BREWMDM_TEST_DAEMON_LOOKUP_FAILED BREWMDM_TEST_FAST_SLEEP late_writer_pid
  [ "$quiescence_timeout_status" -eq 75 ] || return 1
  ! grep -q '^lifecycle ' "$events" || return 1
  ! grep -q '^rm ' "$events" || return 1
}
assert_writer_blocks_cleanup "$uninstaller" 0 || { echo 'live daemon did not block cleanup' >&2; exit 1; }

# Replay the premature success on a directory error with a live daemon.
lookup_mutant="$temporary_root/brewmdm-uninstall-lookup-mutant"
sed 's/|| daemon_uid=$/|| return 0/' "$uninstaller" > "$lookup_mutant"
chmod 700 "$lookup_mutant"
cmp -s "$lookup_mutant" "$uninstaller" && { echo 'lookup mutant changed nothing' >&2; exit 1; }
if assert_writer_blocks_cleanup "$lookup_mutant" 1; then
  echo 'lookup mutant unexpectedly passed' >&2
  exit 1
fi
if [ "$quiescence_timeout_status" -ne 0 ] || ! grep -Fx 'lifecycle uninstall' "$events" >/dev/null; then
  echo 'lookup mutant did not reproduce premature cleanup' >&2
  exit 1
fi
echo 'red: lookup failure allowed lifecycle cleanup while the daemon was still running'
assert_writer_blocks_cleanup "$uninstaller" 1 || { echo 'lookup failure allowed cleanup with a live daemon' >&2; exit 1; }
echo 'green: a live daemon still blocks cleanup after an account lookup failure'

# A non-brewmdm local process matching daemon_process_pattern must not stall
# wait_for_daemon_exit. An unscoped pgrep mutant must stall until exit 75.
assert_non_brewmdm_process_does_not_stall_wait() {
  script=$1
  : > "$events"
  reset_services
  make_assets
  : > "$late_writer_signal"
  late_writer_pid=$$
  set +e
  BREWMDM_TEST_FAST_SLEEP=1 BREWMDM_TEST_LATE_WRITER_USER=501 run_uninstaller "$script" 0
  non_brewmdm_status=$?
  set -e
  unset late_writer_pid
  [ "$non_brewmdm_status" -eq 0 ] || return 1
  grep -Fx 'lifecycle uninstall' "$events" >/dev/null || return 1
}

unscoped_pgrep_mutant="$temporary_root/brewmdm-uninstall-unscoped-pgrep-mutant"
sed 's|fake_pgrep -u "$daemon_uid" -f|fake_pgrep -f|' "$uninstaller" > "$unscoped_pgrep_mutant"
chmod 700 "$unscoped_pgrep_mutant"
cmp -s "$unscoped_pgrep_mutant" "$uninstaller" && { echo 'unscoped-pgrep mutant changed nothing' >&2; exit 1; }
if assert_non_brewmdm_process_does_not_stall_wait "$unscoped_pgrep_mutant"; then
  echo 'unscoped-pgrep mutant unexpectedly passed' >&2
  exit 1
fi
echo 'red: unscoped-pgrep mutant stalled on non-brewmdm process and was rejected'
assert_non_brewmdm_process_does_not_stall_wait "$uninstaller" || { echo 'non-brewmdm process stalled wait_for_daemon_exit' >&2; exit 1; }
echo 'green: non-brewmdm process matching daemon_process_pattern does not stall uninstall'

# With no account and no remaining daemon, the final cleanup must succeed.
# Asking pgrep for the missing user would return 2 and prevent convergence.
assert_missing_brewmdm_user_does_not_fail_wait() {
  script=$1
  : > "$events"
  reset_services
  make_assets
  set +e
  BREWMDM_TEST_DAEMON_LOOKUP_FAILED=1 run_uninstaller "$script" 0
  missing_user_status=$?
  set -e
  [ "$missing_user_status" -eq 0 ] || return 1
  grep -Fx 'lifecycle uninstall' "$events" >/dev/null || return 1
}

missing_user_guard_mutant="$temporary_root/brewmdm-uninstall-missing-user-guard-mutant"
sed 's|fake_pgrep -f |fake_pgrep -u brewmdm -f |' "$uninstaller" > "$missing_user_guard_mutant"
chmod 700 "$missing_user_guard_mutant"
cmp -s "$missing_user_guard_mutant" "$uninstaller" && { echo 'missing-user-guard mutant changed nothing' >&2; exit 1; }
if assert_missing_brewmdm_user_does_not_fail_wait "$missing_user_guard_mutant"; then
  echo 'missing-user-guard mutant unexpectedly passed' >&2
  exit 1
fi
echo 'red: missing-user-guard mutant failed on absent brewmdm user and was rejected'
assert_missing_brewmdm_user_does_not_fail_wait "$uninstaller" || { echo 'absent brewmdm user caused wait_for_daemon_exit failure' >&2; exit 1; }
echo 'green: no remaining daemon or service account allows cleanup'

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
# must not touch anything it does not own. The fake install, the expected
# removals and the protected paths all come from Installer/uninstall-owned-set.v1.tsv.
sentinel_name=unrelated-keep

reset_interrupted_case() {
  : > "$events"
  : > "$receipts"
  : > "$temporary_root/plant-protected"
  rm -f -- "$late_writer_signal" "$late_writer_artifact"
  rm -rf -- "${temporary_root:?}/library" "${temporary_root:?}/launchdaemons" \
    "${temporary_root:?}/launchagents" "${temporary_root:?}/helpers" \
    "${temporary_root:?}/applications" "${temporary_root:?}/bin" \
    "${temporary_root:?}/etc" "${temporary_root:?}/opt" "${temporary_root:?}/db"
  make_directories
  if [ "${plant_sentinels:-1}" = 1 ]; then
    : > "$temporary_root/library/$sentinel_name"
    : > "$temporary_root/db/brewmdm-installer/$sentinel_name"
  fi
}

assert_nothing_owned_remains() {
  [ ! -s "$state" ] || { echo 'a service is still loaded' >&2; return 1; }
  for owned_kind in file bundle; do
    mapped_for shell "$owned_kind" > "$temporary_root/owned"
    while IFS= read -r owned; do
      mapped=$owned
      if [ -e "$mapped" ] || [ -L "$mapped" ]; then
        echo "owned path remains: $owned" >&2
        return 1
      fi
    done < "$temporary_root/owned"
  done
  mapped_for shell prefix-glob > "$temporary_root/owned"
  while IFS= read -r owned; do
    mapped=$owned
    if [ -e "${mapped%\*}planted-by-the-harness" ]; then
      echo "owned path remains: $owned" >&2
      return 1
    fi
  done < "$temporary_root/owned"
  mapped_for shell receipt > "$temporary_root/owned"
  while IFS= read -r owned; do
    mapped=$owned
    if grep -Fx "$mapped" "$receipts" >/dev/null; then
      echo "package receipt remains: $owned" >&2
      return 1
    fi
  done < "$temporary_root/owned"
  # Anything left that is neither a sentinel nor a kept or never row is unowned.
  : > "$temporary_root/allowed"
  while IFS="$tab" read -r protected_path mapped protected_kind; do
    case "$protected_kind" in
      directory) printf '%s\n' "$mapped/marker" >> "$temporary_root/allowed" ;;
      *) printf '%s\n' "$mapped" >> "$temporary_root/allowed" ;;
    esac
  done < "$temporary_root/plant-protected"
  roots=
  for root in library launchdaemons launchagents helpers applications bin etc opt db; do
    [ -d "$temporary_root/$root" ] && roots="$roots $temporary_root/$root"
  done
  # shellcheck disable=SC2086
  leftovers=$(find $roots -mindepth 1 ! -type d ! -name "$sentinel_name" | grep -vxF -f "$temporary_root/allowed" || true)
  [ -z "$leftovers" ] || { echo "unowned leftovers: $leftovers" >&2; return 1; }
  if [ "${plant_sentinels:-1}" = 1 ]; then
    test -e "$temporary_root/library/$sentinel_name" || return 1
    test -e "$temporary_root/db/brewmdm-installer/$sentinel_name" || return 1
  fi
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

# The order an interruption can cut into: launchd plists first so nothing loads
# again at boot, then payload and state, the receipt, the lifecycle, the
# installer directory, the uninstaller itself and last the Application Support
# directory, which holds the uninstaller until then.
assert_removal_order() {
  installer_directory=$(map_path /private/var/db/brewmdm-installer)
  library_directory=$(map_path '/Library/Application Support/BrewMDM')
  awk -v dd="$temporary_root/launchdaemons/" -v la="$temporary_root/launchagents/" \
    -v lc="$lifecycle" -v un="$temporary_root/library/brewmdm-uninstall" \
    -v inst="$installer_directory" -v lib="$library_directory" '
    /^bootout / { lastbootout = NR }
    /^lifecycle uninstall/ { lifecycle_line = NR }
    /^pkgutil --forget / { forget = NR }
    /^rmdir / { if ($NF == inst) rmdir_inst = NR; if ($NF == lib) rmdir_lib = NR }
    /^rm / {
      target = $NF
      if (!firstrm) firstrm = NR
      if (index(target, dd) == 1 || index(target, la) == 1) { lastplist = NR }
      else {
        if (!firstother) firstother = NR
        if (target == lc) lc_line = NR
        else if (target == un) un_line = NR
        else maxstate = NR
      }
    }
    END {
      if (!lastbootout || !lifecycle_line || !firstrm || !lastplist || !firstother || !maxstate || !forget || !lc_line || !rmdir_inst || !un_line || !rmdir_lib) exit 1
      if (!(lastbootout < lifecycle_line && lifecycle_line < firstrm)) exit 1
      if (!(lastplist < firstother)) exit 1
      if (!(maxstate < forget && forget < lc_line && lc_line < rmdir_inst && rmdir_inst < un_line && un_line < rmdir_lib)) exit 1
    }' "$events" || { echo 'removal order is wrong' >&2; return 1; }
}

# M1: a full run removes exactly the manifest's shell rows, forgets exactly its
# receipt, prunes exactly its directories, and leaves every kept and never row
# byte for byte as it was.
assert_full_run_matches_manifest() {
  script=$1
  reset_interrupted_case
  make_assets
  plant_protected
  reset_services
  set +e
  run_uninstaller "$script" 0
  full_status=$?
  set -e
  [ "$full_status" -eq 0 ] || { echo "full run exited $full_status" >&2; return 1; }
  sed -n -e 's/^rm -rf -- //p' -e 's/^rm -f -- //p' "$events" | LC_ALL=C sort -u > "$temporary_root/actual-rm"
  {
    mapped_for shell file
    mapped_for shell bundle
    mapped_for shell prefix-glob | while IFS= read -r mapped; do printf '%s\n' "${mapped%\*}planted-by-the-harness"; done
  } | LC_ALL=C sort -u > "$temporary_root/expected-rm"
  diff "$temporary_root/expected-rm" "$temporary_root/actual-rm" >&2 || { echo 'removed paths differ from the manifest shell rows' >&2; return 1; }
  sed -n 's/^rmdir -- //p' "$events" | LC_ALL=C sort -u > "$temporary_root/actual-rmdir"
  mapped_for shell directory-if-empty | LC_ALL=C sort -u > "$temporary_root/expected-rmdir"
  diff "$temporary_root/expected-rmdir" "$temporary_root/actual-rmdir" >&2 || { echo 'pruned directories differ from the manifest' >&2; return 1; }
  grep '^pkgutil --forget ' "$events" | LC_ALL=C sort > "$temporary_root/actual-forget"
  mapped_for shell receipt | while IFS= read -r mapped; do printf 'pkgutil --forget %s\n' "$mapped"; done | LC_ALL=C sort > "$temporary_root/expected-forget"
  diff "$temporary_root/expected-forget" "$temporary_root/actual-forget" >&2 || { echo 'forgotten receipts differ from the manifest' >&2; return 1; }
  assert_protected_intact || return 1
  assert_nothing_owned_remains || return 1
  assert_removal_order || return 1
}

# D6: with nothing else in them, the package directories go; with anything else
# in them (the sentinels in every other case) they stay.
assert_empty_directories_are_pruned() {
  script=$1
  plant_sentinels=0
  reset_interrupted_case
  make_assets
  reset_services
  set +e
  run_uninstaller "$script" 0
  prune_status=$?
  set -e
  [ "$prune_status" -eq 0 ] || { unset plant_sentinels; return 1; }
  mapped_for shell directory-if-empty > "$temporary_root/owned"
  prune_result=0
  while IFS= read -r owned; do
    mapped=$owned
    if [ -e "$mapped" ]; then echo "empty directory remains: $owned" >&2; prune_result=1; fi
  done < "$temporary_root/owned"
  unset plant_sentinels
  return "$prune_result"
}

# A killed run: the daemons are already booted out and part of the payload is
# gone, but the remainder, including a lock and a temporary file, is not.
assert_half_removed_state_converges() {
  script=$1
  reset_interrupted_case
  make_assets
  rm -f -- "$temporary_root"/launchdaemons/*.plist "$temporary_root/helpers/$identifier_prefix.root-helper" \
    "$temporary_root/library/BrewMDMDaemon.app/marker" "$temporary_root/bin/brewmdm" \
    "$temporary_root/db/brewmdm-installer/endpoint-update-apply-v1.pkg" \
    "$temporary_root/db/brewmdm/endpoint-update-apply-failure-v1.json"
  rm -rf -- "$temporary_root/library/BrewMDMDaemon.app"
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

# M2: everything else is gone and only one owned row remains, for every row.
# With the lifecycle gone and no install state, the run must skip the lifecycle.
assert_lone_row_converges() {
  script=$1
  awk -F '\t' '$4 == "shell" { print $1 "\t" $5 "\t" $2 }' "$temporary_root/rows" > "$temporary_root/lone-rows"
  while IFS="$tab" read -r lone_path lone_mapped lone_kind; do
    # A mutant check narrows this to the one row it deleted.
    case "$lone_mapped" in *"${lone_filter:-}"*) ;; *) continue ;; esac
    reset_interrupted_case
    : > "$state"
    plant_row "$lone_path" "$lone_mapped" "$lone_kind" owned || return 1
    assert_converges "$script" || { echo "a lone row did not converge: $lone_path" >&2; return 1; }
  done < "$temporary_root/lone-rows"
}

# M2: every prefix of the order the uninstaller removes things in is a state a
# killed run can leave. The order is read from a full run's own event log.
assert_every_prefix_converges() {
  script=$1
  reset_interrupted_case
  make_assets
  reset_services
  set +e
  run_uninstaller "$script" 0
  order_status=$?
  set -e
  [ "$order_status" -eq 0 ] || return 1
  sed -n -e 's/^rm -rf -- /R /p' -e 's/^rm -f -- /R /p' -e 's/^pkgutil --forget /F /p' "$events" > "$temporary_root/removal-order"
  total=$(wc -l < "$temporary_root/removal-order" | tr -d ' ')
  prefix_length=0
  while [ "$prefix_length" -le "$total" ]; do
    reset_interrupted_case
    make_assets
    : > "$state"
    head -n "$prefix_length" "$temporary_root/removal-order" > "$temporary_root/removal-prefix"
    while IFS= read -r item; do
      case "$item" in
        'R '*) rm -rf -- "${item#R }" ;;
        'F '*) grep -Fxv "${item#F }" "$receipts" > "$receipts.next" || true; mv "$receipts.next" "$receipts" ;;
      esac
    done < "$temporary_root/removal-prefix"
    # The lifecycle runs before anything is removed, so once it is gone the
    # install state it removes is gone too.
    if [ ! -e "$lifecycle" ]; then rm -f -- "$install_state_file"; fi
    assert_converges "$script" || { echo "a run cut after $prefix_length removals did not converge" >&2; return 1; }
    prefix_length=$((prefix_length + 1))
  done
}

# Lifecycle finished earlier, so its install state is gone while it is still
# on disk. The stand-in succeeds here as the lifecycle will once it treats a
# finished uninstall as complete (design slice 3).
assert_lifecycle_finished_rerun_converges() {
  script=$1
  reset_interrupted_case
  make_assets
  : > "$state"
  rm -f -- "$install_state_file"
  assert_converges "$script"
}

assert_lifecycle_absent_rerun_converges() {
  script=$1
  reset_interrupted_case
  make_assets
  : > "$state"
  rm -f -- "$install_state_file" "$lifecycle"
  assert_converges "$script"
}

# Ownership cannot be restored without the lifecycle while its install state
# exists, so nothing may be removed.
assert_missing_lifecycle_with_state_refuses() {
  script=$1
  reset_interrupted_case
  make_assets
  : > "$state"
  rm -f -- "$lifecycle"
  set +e
  run_uninstaller "$script" 0
  missing_status=$?
  set -e
  [ "$missing_status" -eq 69 ] || return 1
  ! grep -q '^rm ' "$events" || return 1
  test -e "$temporary_root/launchdaemons/$identifier_prefix.apply.plist"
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

# An unexpected receipt status must stop the run before the lifecycle and the
# uninstaller are removed, so it can be finished by running it again.
assert_unexpected_receipt_status_stops() {
  script=$1
  reset_interrupted_case
  make_assets
  : > "$state"
  set +e
  BREWMDM_TEST_PKGUTIL_INFO_STATUS=2 run_uninstaller "$script" 0
  receipt_status=$?
  set -e
  [ "$receipt_status" -eq 70 ] || return 1
  ! grep -q '^pkgutil --forget' "$events" || return 1
  test -e "$lifecycle" || return 1
  test -e "$temporary_root/library/brewmdm-uninstall"
}

# A successful --forget is not evidence of absence. A still-present receipt
# and a failed readback must both preserve the remaining uninstall tools.
assert_forget_requires_absence() {
  script=$1
  own_receipt="$identifier_prefix.agent.production"
  for forget_mode in stays-present readback-error; do
    reset_interrupted_case
    make_assets
    plant_protected
    : > "$state"
    receipt_status=0
    BREWMDM_TEST_PKGUTIL_FORGET_MODE="$forget_mode" run_uninstaller "$script" 0 || receipt_status=$?
    [ "$receipt_status" -eq 70 ] || {
      echo "receipt readback ($forget_mode): expected exit 70, got $receipt_status" >&2
      return 1
    }
    grep -Fx "pkgutil --forget $own_receipt" "$events" >/dev/null || return 1
    [ -x "$lifecycle" ] && [ -f "$temporary_root/library/brewmdm-uninstall" ] || return 1
    assert_protected_intact || return 1
  done
}

# The test variant forgets its own receipt and never the production one.
assert_variant_receipt_is_own() {
  # The same script with the test variant's prefix, as staging would substitute it.
  variant_script="$temporary_root/brewmdm-uninstall-test-variant"
  sed 's|^identifier_prefix="app.brewmdm"$|identifier_prefix="uk.brewmdm"|' "$1" > "$variant_script"
  chmod 700 "$variant_script"
  cmp -s "$variant_script" "$1" && return 1
  reset_interrupted_case
  : > "$state"
  printf '%s\n' uk.brewmdm.agent.test app.brewmdm.agent.production > "$receipts"
  set +e
  run_uninstaller "$variant_script" 0
  variant_status=$?
  set -e
  [ "$variant_status" -eq 0 ] || return 1
  grep -Fx 'app.brewmdm.agent.production' "$receipts" >/dev/null || return 1
  ! grep -Fx 'uk.brewmdm.agent.test' "$receipts" >/dev/null || return 1
  ! grep -Fx 'pkgutil --forget app.brewmdm.agent.production' "$events" >/dev/null || return 1
}

# A malformed staged variant must be rejected before the shell or lifecycle
# touches the shared payload or services, not just before receipt cleanup.
assert_unknown_variant_refuses_before_teardown() {
  unknown_script="$temporary_root/brewmdm-uninstall-unknown-variant"
  sed 's|^identifier_prefix="app.brewmdm"$|identifier_prefix="unknown.variant"|' "$1" > "$unknown_script"
  chmod 700 "$unknown_script"
  cmp -s "$unknown_script" "$1" && return 1
  reset_interrupted_case
  make_assets
  plant_protected
  reset_services
  unknown_status=0
  run_uninstaller "$unknown_script" 0 || unknown_status=$?
  [ "$unknown_status" -eq 64 ] || return 1
  [ ! -s "$events" ] || { echo 'unknown variant reached teardown' >&2; return 1; }
  [ -f "$install_state_file" ] && [ -d "$temporary_root/applications/BrewMDM.app" ] || return 1
  grep -Fx 'app.brewmdm.agent.production' "$receipts" >/dev/null || return 1
  assert_protected_intact
}

# M3: the uninstaller text must not reach enrolment or configuration profiles.
# One line in the shared directory is the package's own to remove: the trust pin
# file (its manifest row says shell). Only that exact line is allowed.
assert_uninstaller_text_clean() {
  ! grep -vFx -- 'remove_and_prove_absent "/private/etc/brewmdm/policy-trust.v1.json"' "$1" | grep -iE -e '/usr/bin/profiles' -e '(^|[[:space:];|&(])profiles([[:space:]]|$)' \
    -e 'mdmclient' -e '/etc/brewmdm' -e 'brewmdm-bootstrap' -e 'ConfigurationProfiles' \
    -e 'Managed Preferences' -e 'enrollment' -e 'enrolment' >/dev/null
}

# M4: every fixed file name a store or the lifecycle declares has a manifest
# row, and every store row still names a literal in Sources. The names are
# collected once and compared as sets.
m4_collect() {
  sources=$1
  {
    grep -rhoE '(static )?let [A-Za-z]*Name[A-Za-z]*( *: *String)? *= *"[^"\\]+"' "$sources" || true
    grep -rhoE 'let [A-Za-z]*Prefix *= *"\.[^"\\]+"' "$sources" || true
    grep -rhoE 'at: "Library/Application Support/BrewMDM/[^"\\]+"' "$sources" || true
    grep -rhoE '(path|filename): (String = )?"[^"\\]+"' "$sources" || true
    grep -rhoE '\.regular\("[^"\\]+"' "$sources" || true
  } | sed -e 's/.*"\([^"]*\)"$/\1/' -e 's|.*/||' \
    | grep -E -e '\.v[0-9]' -e '-v[0-9]' -e '\.json$' -e '\.pkg$' -e '\.lock$' -e '\.tmp$' \
    | grep -v '[(]' | sed 's/\.$/.*/' | LC_ALL=C sort -u > "$temporary_root/m4-declared"
  grep -rhoE '"[^"\\]+"' "$sources" | sed -e 's/^"//' -e 's/"$//' -e 's|.*/||' | LC_ALL=C sort -u > "$temporary_root/m4-literals"
}

check_manifest_against_sources() {
  awk -F '\t' '!/^#/ && NF { n = split($1, parts, "/"); print parts[n] }' "$1" | LC_ALL=C sort -u > "$temporary_root/m4-names"
  m4_status=0
  missing=$(LC_ALL=C comm -23 "$temporary_root/m4-declared" "$temporary_root/m4-names")
  if [ -n "$missing" ]; then
    printf 'no manifest row for a declared name: %s\n' $missing >&2
    m4_status=1
  fi
  awk -F '\t' '!/^#/ && NF && $3 == "store" { n = split($1, parts, "/"); print parts[n] }' "$1" > "$temporary_root/m4-store"
  # A temporary name derived at run time has its lock sibling declared.
  awk 'NR == FNR { literal[$0] = 1; next }
    {
      name = $0; sub(/\*$/, "", name)
      bare = name; sub(/\.lock$/, "", bare); sub(/\.tmp$/, "", bare)
      sibling = name; sub(/\.tmp$/, ".lock", sibling)
      if (!(name in literal) && !(bare in literal) && !(sibling in literal)) {
        print "a store row names no literal in Sources: " $0 > "/dev/stderr"
        bad = 1
      }
    }
    END { exit bad }' "$temporary_root/m4-literals" "$temporary_root/m4-store" || m4_status=1
  return "$m4_status"
}

# The interrupted matrix, narrowed to the rows whose fake path contains $2.
assert_lone_row_converges_for() {
  lone_filter=$2
  lone_result=0
  assert_lone_row_converges "$1" || lone_result=1
  lone_filter=
  return "$lone_result"
}

# D6: a directory the uninstaller prunes may hold something unowned (the
# sentinels). A full run must leave every sentinel in place.
assert_directory_sentinels_survive() {
  script=$1
  reset_interrupted_case
  make_assets
  reset_services
  set +e
  run_uninstaller "$script" 0
  sentinel_status=$?
  set -e
  [ "$sentinel_status" -eq 0 ] || return 1
  test -e "$temporary_root/library/$sentinel_name" || { echo 'a pruned directory lost its sentinel (library)' >&2; return 1; }
  test -e "$temporary_root/db/brewmdm-installer/$sentinel_name" || { echo 'a pruned directory lost its sentinel (installer)' >&2; return 1; }
}

# A mutant is rejected only when a defined checker runs and returns a plain
# failure. Exit 126 or 127 means the checker never ran (not executable, not
# found), and any status above 125 is the shell, not the checker: a harness
# error, never a rejection. The checker's output is kept for that report.
assert_mutant_rejected() {
  mutant_name=$1
  mutant_script=$2
  shift 2
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "harness error: checker $1 for mutant $mutant_name is not defined" >&2
    exit 1
  fi
  mutant_status=0
  "$@" "$mutant_script" >"$temporary_root/mutant-checker.out" 2>&1 || mutant_status=$?
  case "$mutant_status" in
    0)
      echo "uninstaller mutant unexpectedly passed: $mutant_name" >&2
      exit 1
      ;;
    126|127|12[89]|1[3-9][0-9]|2[0-9][0-9])
      echo "harness error: checker for mutant $mutant_name exited $mutant_status, so it did not run to a verdict" >&2
      tail -n 5 "$temporary_root/mutant-checker.out" >&2
      exit 1
      ;;
  esac
}

# Deliberate mutant: an uninstaller that forgets one lock must be rejected by
# the lone-row case, so that case is shown to fail before production passes.
lock_mutant="$temporary_root/brewmdm-uninstall-lock-mutant"
sed '/endpoint-update-apply-failure-v1\.lock/d' "$uninstaller" > "$lock_mutant"
chmod 700 "$lock_mutant"
assert_lone_lock_row_converges() {
  assert_lone_row_converges_for "$1" endpoint-update-apply-failure-v1.lock
}
assert_mutant_rejected forgotten-lock-lone-row "$lock_mutant" assert_lone_lock_row_converges
assert_mutant_rejected forgotten-lock-half-removed "$lock_mutant" assert_half_removed_state_converges
echo 'red: uninstaller forgotten-lock mutant was rejected'

assert_half_removed_state_converges "$uninstaller" || { echo 'half-removed state did not converge' >&2; exit 1; }
assert_one_payload_file_absent_converges "$uninstaller" || { echo 'one absent payload file did not converge' >&2; exit 1; }
assert_rerun_after_completion_converges "$uninstaller" || { echo 'a re-run after completion did not converge' >&2; exit 1; }
echo 'green: interrupted uninstall states converge to nothing owned'

# One deleted row per mutant. Each must fail the full-run comparison (M1), and
# one row per directory must also fail the interrupted matrix (M2).
mutant_index=0
make_row_mutant() {
  mutant_index=$((mutant_index + 1))
  row_mutant="$temporary_root/brewmdm-uninstall-row-mutant-$mutant_index"
  grep -vFx -- "$1" "$uninstaller" > "$row_mutant"
  chmod 700 "$row_mutant"
  cmp -s "$row_mutant" "$uninstaller" && { echo "row mutant removed nothing: $1" >&2; exit 1; }
  return 0
}
grep -E '^(remove_and_prove_absent "|remove_[a-z]+_bundle_and_prove_absent$|prune_empty_directory ")' "$uninstaller" > "$temporary_root/row-lines"
for loop_line in '    remove_and_prove_absent "'"$temporary_root"'/launchdaemons/$identifier_prefix.$suffix.plist"'; do
  echo "$loop_line" >> "$temporary_root/row-lines"
done
row_count=$(wc -l < "$temporary_root/row-lines" | tr -d ' ')
# One uninstaller line per file or bundle row, except that the five launchd
# plists share a loop, plus one line per directory pruned.
shell_file_rows=$({ paths_for shell file; paths_for shell bundle; } | wc -l | tr -d ' ')
shell_directory_rows=$(paths_for shell directory-if-empty | wc -l | tr -d ' ')
expected_row_lines=$((shell_file_rows - 5 + 1 + shell_directory_rows))
[ "$row_count" -eq "$expected_row_lines" ] || { echo "the uninstaller has $row_count removal lines, the manifest implies $expected_row_lines" >&2; exit 1; }
while IFS= read -r row_line; do
  make_row_mutant "$row_line"
  assert_mutant_rejected "$row_line" "$row_mutant" assert_full_run_matches_manifest
done < "$temporary_root/row-lines"
echo "red: $row_count single-row mutants were rejected by the manifest comparison"

# The receipt, the pattern match and the empty-directory rule have no single
# line; each gets its own mutant.
sed '/pkgutil --forget/d' "$uninstaller" > "$temporary_root/mutant-no-forget"
sed 's|receipt_variant=production|receipt_variant=test|' "$uninstaller" > "$temporary_root/mutant-wrong-receipt"
sed '/^for stale_snapshot in/,/^done$/d' "$uninstaller" > "$temporary_root/mutant-no-glob"
sed 's|logged_rmdir -- "$directory"|logged_rm -rf -- "$directory"|' "$uninstaller" > "$temporary_root/mutant-rm-rf-directory"
sed 's|lifecycle=/usr/bin/true|exit 69|' "$uninstaller" > "$temporary_root/mutant-lifecycle-required"
sed 's|^        exit 69$|        :|' "$uninstaller" > "$temporary_root/mutant-missing-lifecycle-ignored"
sed 's|\*) exit 70 ;;|*) ;;|' "$uninstaller" > "$temporary_root/mutant-receipt-status-ignored"
for mutant_file in no-forget wrong-receipt no-glob rm-rf-directory lifecycle-required missing-lifecycle-ignored receipt-status-ignored; do
  cmp -s "$temporary_root/mutant-$mutant_file" "$uninstaller" && { echo "mutant $mutant_file changed nothing" >&2; exit 1; }
  chmod 700 "$temporary_root/mutant-$mutant_file"
done
assert_mutant_rejected no-forget "$temporary_root/mutant-no-forget" assert_full_run_matches_manifest
assert_mutant_rejected wrong-receipt "$temporary_root/mutant-wrong-receipt" assert_full_run_matches_manifest
assert_mutant_rejected no-glob "$temporary_root/mutant-no-glob" assert_full_run_matches_manifest
assert_mutant_rejected rm-rf-directory-sentinel "$temporary_root/mutant-rm-rf-directory" assert_directory_sentinels_survive
assert_mutant_rejected lifecycle-required "$temporary_root/mutant-lifecycle-required" assert_lifecycle_absent_rerun_converges
assert_mutant_rejected missing-lifecycle-ignored "$temporary_root/mutant-missing-lifecycle-ignored" assert_missing_lifecycle_with_state_refuses
assert_mutant_rejected receipt-status-ignored "$temporary_root/mutant-receipt-status-ignored" assert_unexpected_receipt_status_stops
sed 's|receipt_variant=test|receipt_variant=production|' "$uninstaller" > "$temporary_root/mutant-wrong-test-receipt"
chmod 700 "$temporary_root/mutant-wrong-test-receipt"
assert_mutant_rejected wrong-test-receipt "$temporary_root/mutant-wrong-test-receipt" assert_variant_receipt_is_own
echo 'red: receipt, glob, directory and lifecycle mutants were rejected'

# The interrupted matrix, narrowed to the row $directory_row of the current mutant.
assert_lone_directory_row_converges() {
  assert_lone_row_converges_for "$1" "$directory_row"
}

# One row per directory must also fail the interrupted matrix. Each line is the
# uninstaller text to delete and the fake path of the row it removed.
while IFS="$tab" read -r directory_pattern directory_row; do
  grep -vF -- "$directory_pattern" "$uninstaller" > "$temporary_root/mutant-directory"
  cmp -s "$temporary_root/mutant-directory" "$uninstaller" && { echo "directory mutant changed nothing: $directory_pattern" >&2; exit 1; }
  chmod 700 "$temporary_root/mutant-directory"
  assert_mutant_rejected "$directory_pattern" "$temporary_root/mutant-directory" assert_lone_directory_row_converges
done <<EOF
launchdaemons/$tab$temporary_root/launchdaemons/$identifier_prefix.root-helper
helpers/\$identifier_prefix.root-helper$tab$temporary_root/helpers/
library/brewmdm-user-agent$tab$temporary_root/library/brewmdm-user-agent
brewmdm-installer/.endpoint-update-apply-attempts-v1.lock$tab$temporary_root/db/brewmdm-installer/.endpoint-update-apply-attempts-v1.lock
brewmdm-installer/.install-state.v1.lock$tab$temporary_root/db/brewmdm-installer/.install-state.v1.lock
db/brewmdm/.endpoint-log-stream.v1.json.tmp$tab$temporary_root/db/brewmdm/.endpoint-log-stream.v1.json.tmp
library/brew-command-path-shim-state.v1$tab$temporary_root/library/brew-command-path-shim-state.v1
bin/brewmdm$tab$temporary_root/bin/brewmdm
EOF
echo 'red: one deleted row per directory was rejected by the interrupted matrix'

# Full-run, interrupted-matrix and lifecycle cases on the real uninstaller.
assert_full_run_matches_manifest "$uninstaller" || { echo 'the full run does not match the manifest' >&2; exit 1; }
assert_directory_sentinels_survive "$uninstaller" || { echo 'a pruned directory lost an unowned file' >&2; exit 1; }
assert_empty_directories_are_pruned "$uninstaller" || { echo 'empty package directories were not pruned' >&2; exit 1; }
assert_lone_row_converges "$uninstaller" || { echo 'a lone row did not converge' >&2; exit 1; }
assert_every_prefix_converges "$uninstaller" || { echo 'a cut run did not converge' >&2; exit 1; }
assert_lifecycle_finished_rerun_converges "$uninstaller" || { echo 'a re-run after the lifecycle finished did not converge' >&2; exit 1; }
assert_lifecycle_absent_rerun_converges "$uninstaller" || { echo 'a re-run with the lifecycle gone did not converge' >&2; exit 1; }
assert_missing_lifecycle_with_state_refuses "$uninstaller" || { echo 'a missing lifecycle with install state did not refuse' >&2; exit 1; }
assert_unexpected_receipt_status_stops "$uninstaller" || { echo 'an unexpected receipt status did not stop the run' >&2; exit 1; }
assert_forget_requires_absence "$uninstaller" || { echo 'forget did not prove receipt absence' >&2; exit 1; }
assert_variant_receipt_is_own "$uninstaller" || { echo 'the variant receipt rule is wrong' >&2; exit 1; }
assert_unknown_variant_refuses_before_teardown "$uninstaller" || { echo 'an unknown variant did not fail closed' >&2; exit 1; }
echo 'green: the owned set, order, receipt, directories and interrupted states match the manifest'

# M3: kept and never rows survive (the full run planted and compared them), the
# uninstaller text stays clear of enrolment and profile tooling, and a mutant
# that reaches any of them is rejected.
assert_uninstaller_text_clean "$repo_root/Installer/brewmdm-uninstall" || { echo 'the uninstaller text reaches enrolment or profile tooling' >&2; exit 1; }
for text_mutant in 'profiles remove -all' '# mdmclient' 'x=/private/etc/brewmdm' 'x=brewmdm-bootstrap' 'x=ConfigurationProfiles' 'x="Managed Preferences"' 'x=enrollment' \
  'remove_and_prove_absent "/private/etc/brewmdm"' 'remove_and_prove_absent "/private/etc/brewmdm/enrollment.v1.json"' \
  'remove_and_prove_absent "/private/etc/brewmdm/policy-trust.v1.json" # and more'; do
  { cat "$repo_root/Installer/brewmdm-uninstall"; printf '%s\n' "$text_mutant"; } > "$temporary_root/mutant-text"
  if assert_uninstaller_text_clean "$temporary_root/mutant-text"; then
    echo "text mutant unexpectedly passed: $text_mutant" >&2
    exit 1
  fi
done
manifest_rows | awk -F '\t' '$4 == "kept" || $4 == "never" { print $1 }' > "$temporary_root/protected-paths"
while IFS= read -r protected; do
  mapped=$(map_path "$protected")
  { cat "$uninstaller"; printf 'rm -rf -- "%s"\n' "$mapped"; } > "$temporary_root/mutant-protected"
  chmod 700 "$temporary_root/mutant-protected"
  assert_mutant_rejected "$protected" "$temporary_root/mutant-protected" assert_full_run_matches_manifest
done < "$temporary_root/protected-paths"
echo 'green: kept and never rows survive; red: removing any of them was rejected'

# M4: the manifest and Sources agree, and a missing row or a stale row is rejected.
m4_collect "$repo_root/Sources"
check_manifest_against_sources "$manifest" || { echo 'the manifest and Sources disagree' >&2; exit 1; }
declared_count=$(wc -l < "$temporary_root/m4-declared" | tr -d ' ')
[ "$declared_count" -ge 40 ] || { echo "the source scan found only $declared_count declared names" >&2; exit 1; }
while IFS= read -r declared_name; do
  case "$declared_name" in
    *'*') grep -vF -- "$declared_name" "$manifest" > "$temporary_root/mutant-manifest" ;;
    *) awk -F '\t' -v name="$declared_name" '/^#/ || !NF { print; next } { n = split($1, parts, "/"); if (parts[n] != name) print }' "$manifest" > "$temporary_root/mutant-manifest" ;;
  esac
  if check_manifest_against_sources "$temporary_root/mutant-manifest" 2>/dev/null; then
    echo "a manifest without a row for a declared name unexpectedly passed: $declared_name" >&2
    exit 1
  fi
done < "$temporary_root/m4-declared"
{ cat "$manifest"; printf '%s\tfile\tstore\thome\n' '/private/var/db/brewmdm/stale-row-without-a-writer.v1'; } > "$temporary_root/mutant-manifest"
if check_manifest_against_sources "$temporary_root/mutant-manifest" 2>/dev/null; then
  echo 'a stale manifest row unexpectedly passed' >&2
  exit 1
fi
echo 'green: every declared store name has a manifest row; red: a missing and a stale row were rejected'

echo 'uninstaller full lifecycle harness passed'
