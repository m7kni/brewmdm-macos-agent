#!/bin/sh
set -eu

# Under `set -e`, a bare failing `test`/command exits silently with no
# diagnostic at all -- CI then shows only "Process completed with exit
# code 1" (see Scripts/resolve-protocol-root.sh's header). Name the exact
# command and line that failed before the shell unwinds.
set -o errtrace
trap 'case $- in *e*) echo "test-service-bootstrap: FAILED at line $LINENO: $BASH_COMMAND (exit $?)" >&2;; esac' ERR

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
temporary_root=$(mktemp -d "${TMPDIR:-/tmp}/brewmdm-service-bootstrap.XXXXXX")
trap 'rm -rf -- "$temporary_root"' EXIT HUP INT TERM
identifier_prefix=app.brewmdm

fake_launchctl="$temporary_root/launchctl"
state="$temporary_root/state"
fail_once="$temporary_root/fail-once"
printf '%s\n' "$identifier_prefix.root-helper" "$identifier_prefix.daemon" "$identifier_prefix.user-agent" > "$state"
printf '%s\n' "$identifier_prefix.containment" > "$fail_once"

# The teardown wait sleeps between polls. Replace it so the timeout branch below
# costs nothing; the branch under test is the bounded retry, not the delay.
no_op_sleep="$temporary_root/sleep"
printf '#!/bin/sh\nexit 0\n' > "$no_op_sleep"
chmod 700 "$no_op_sleep"

# The script runner restarts its own job. The stand-in starts it, or refuses as
# the real one does while a script runs.
script_runner="$temporary_root/script-runner"
script_runner_calls="$temporary_root/script-runner-calls"
cat > "$script_runner" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$script_runner_calls"
if [ "\${BREWMDM_TEST_SCRIPT_RUNNER_STATUS:-0}" -ne 0 ]; then exit "\$BREWMDM_TEST_SCRIPT_RUNNER_STATUS"; fi
exec "$fake_launchctl" bootstrap system "/Library/LaunchDaemons/$identifier_prefix.scripts.plist"
EOF
chmod 700 "$script_runner"

# The postinstall asks the local directory whether the service user exists. A
# marker file stands for the record: present unless a test removes it.
fake_dscl="$temporary_root/dscl"
account_marker="$temporary_root/service-account"
: > "$account_marker"
printf '#!/bin/sh\ntest -e "%s"\n' "$account_marker" > "$fake_dscl"
chmod 700 "$fake_dscl"

sed \
    -e "s|/bin/launchctl|$fake_launchctl|g" \
    -e "s|/usr/bin/dscl|$fake_dscl|g" \
    -e "s|/bin/sleep|$no_op_sleep|g" \
    -e "s|/usr/bin/id -u|printf 0|g" \
    -e "s|/usr/bin/stat -f '%u' /dev/console|printf 501|g" \
    -e "s|/Library/Application Support/BrewMDM/brewmdm-install-lifecycle|$temporary_root/lifecycle|g" \
    -e "s|/Library/Application Support/BrewMDM/brewmdm-script-runner|$script_runner|g" \
    -e "s|__BREWMDM_PRODUCT_IDENTIFIER_PREFIX__|$identifier_prefix|g" \
    "$repo_root/Installer/postinstall" > "$temporary_root/postinstall"
chmod 700 "$temporary_root/postinstall"
printf '#!/bin/sh\nexit 0\n' > "$temporary_root/lifecycle"
chmod 700 "$temporary_root/lifecycle"

cat > "$fake_launchctl" <<'EOF'
#!/bin/sh
set -eu
state=${BREWMDM_TEST_LAUNCHD_STATE:?}
fail_once=${BREWMDM_TEST_LAUNCHD_FAIL_ONCE:?}
identifier_prefix=${BREWMDM_TEST_IDENTIFIER_PREFIX:?}
command=$1
shift
case "$command" in
    print)
        target=$1
        case "$target" in
            system/$identifier_prefix.root-helper|system/$identifier_prefix.daemon|system/$identifier_prefix.containment|system/$identifier_prefix.apply|system/$identifier_prefix.scripts|gui/501/$identifier_prefix.user-agent) ;;
            *) exit 64 ;;
        esac
        label=${target##*/}
        grep -Fx "$label" "$state" >/dev/null
        ;;
    bootout)
        target=$1
        case "$target" in
            system/$identifier_prefix.root-helper|system/$identifier_prefix.daemon|system/$identifier_prefix.containment|system/$identifier_prefix.apply|system/$identifier_prefix.scripts|gui/501/$identifier_prefix.user-agent) ;;
            *) exit 64 ;;
        esac
        label=${target##*/}
        # A sticky label models launchd's real behaviour when teardown does not
        # complete: bootout still reports success while the job stays present.
        if [ -n "${BREWMDM_TEST_LAUNCHD_STICKY:-}" ] \
            && grep -Fx "$label" "$BREWMDM_TEST_LAUNCHD_STICKY" >/dev/null 2>&1
        then
            exit 0
        fi
        grep -Fxv "$label" "$state" > "$state.next" || true
        mv "$state.next" "$state"
        ;;
    bootstrap)
        domain=$1
        plist=$2
        case "$plist" in
            /Library/LaunchDaemons/$identifier_prefix.root-helper.plist|/Library/LaunchDaemons/$identifier_prefix.daemon.plist|/Library/LaunchDaemons/$identifier_prefix.containment.plist|/Library/LaunchDaemons/$identifier_prefix.apply.plist|/Library/LaunchDaemons/$identifier_prefix.scripts.plist)
                [ "$domain" = system ] || exit 64
                ;;
            /Library/LaunchAgents/$identifier_prefix.user-agent.plist)
                [ "$domain" = gui/501 ] || exit 64
                ;;
            *) exit 64 ;;
        esac
        label=${plist##*/}
        label=${label%.plist}
        if grep -Fx "$label" "$fail_once" >/dev/null; then
            : > "$fail_once"
            exit 1
        fi
        if ! grep -Fx "$label" "$state" >/dev/null; then
            printf '%s\n' "$label" >> "$state"
        fi
        ;;
    *) exit 64 ;;
esac
EOF
chmod 700 "$fake_launchctl"

run_postinstall_with_lifecycle_status() {
    script=$1
    lifecycle_status=$2
    printf '#!/bin/sh\nexit %s\n' "$lifecycle_status" > "$temporary_root/lifecycle"
    chmod 700 "$temporary_root/lifecycle"
    BREWMDM_TEST_LAUNCHD_STATE="$state" BREWMDM_TEST_LAUNCHD_FAIL_ONCE="$fail_once" \
        BREWMDM_TEST_IDENTIFIER_PREFIX="$identifier_prefix" \
        "$script" ignored ignored /
}

set +e
run_postinstall_with_lifecycle_status "$temporary_root/postinstall" 0
bootstrap_status=$?
set -e
if [ "$bootstrap_status" -eq 0 ]; then
    echo 'postinstall unexpectedly hid injected bootstrap failure' >&2
    exit 1
fi
for suffix in root-helper daemon containment apply scripts user-agent
do
    label="$identifier_prefix.$suffix"
    grep -Fx "$label" "$state" >/dev/null
done

# A normal upgrade with the GUI job already loaded must replace it rather than
# failing bootstrap with "service already loaded".
: > "$fail_once"
run_postinstall_with_lifecycle_status "$temporary_root/postinstall" 0
grep -Fx "$identifier_prefix.user-agent" "$state" >/dev/null

# The script job is restarted by the runner and by nothing else. A runner that is
# busy with a script refuses, and the update still succeeds with its job in place.
[ "$(cat "$script_runner_calls")" = reload ] || { echo 'postinstall did not ask the runner once to reload' >&2; exit 1; }
for runner_status in 75 70; do
    : > "$script_runner_calls"
    export BREWMDM_TEST_SCRIPT_RUNNER_STATUS="$runner_status"
    run_postinstall_with_lifecycle_status "$temporary_root/postinstall" 0 2> "$temporary_root/reload.stderr"
    unset BREWMDM_TEST_SCRIPT_RUNNER_STATUS
    [ "$(cat "$script_runner_calls")" = reload ]
    grep -F "the script job was not restarted (exit $runner_status)" "$temporary_root/reload.stderr" >/dev/null
    grep -Fx "$identifier_prefix.scripts" "$state" >/dev/null
done

# A reload that stopped the job and could not start it again must not leave it out.
# The update tries once more, and says so when that fails too.
for bootstrap_works in no yes; do
    grep -Fxv "$identifier_prefix.scripts" "$state" > "$state.next"
    mv "$state.next" "$state"
    if [ "$bootstrap_works" = no ]; then printf '%s\n' "$identifier_prefix.scripts" > "$fail_once"; fi
    export BREWMDM_TEST_SCRIPT_RUNNER_STATUS=70
    run_postinstall_with_lifecycle_status "$temporary_root/postinstall" 0 2> "$temporary_root/reload.stderr"
    unset BREWMDM_TEST_SCRIPT_RUNNER_STATUS
    if [ "$bootstrap_works" = no ]; then
        grep -F 'the script job is not loaded' "$temporary_root/reload.stderr" >/dev/null
    else
        grep -Fx "$identifier_prefix.scripts" "$state" >/dev/null
    fi
done

# A job that never finishes tearing down must fail with the distinct code rather
# than racing into a bootstrap and getting launchd's "Bootstrap failed: 5:
# Input/output error" -- which is what failed a real upgrade on 2026-08-10 after
# the payload had already been shoved (#45). Every fixed system job must still be
# left loaded by the compensating trap.
: > "$fail_once"
sticky="$temporary_root/sticky"
printf '%s\n' "$identifier_prefix.daemon" > "$sticky"
set +e
BREWMDM_TEST_LAUNCHD_STATE="$state" BREWMDM_TEST_LAUNCHD_FAIL_ONCE="$fail_once" \
    BREWMDM_TEST_LAUNCHD_STICKY="$sticky" \
    BREWMDM_TEST_IDENTIFIER_PREFIX="$identifier_prefix" \
    "$temporary_root/postinstall" ignored ignored /
stuck_status=$?
set -e
if [ "$stuck_status" -ne 75 ]; then
    echo "postinstall exited $stuck_status for a job that never tore down; expected 75" >&2
    exit 1
fi
for suffix in root-helper daemon containment apply scripts
do
    label="$identifier_prefix.$suffix"
    grep -Fx "$label" "$state" >/dev/null
done

# A root LaunchDaemon must never be bootstrapped into a GUI domain. Prove the
# fake rejects the same domain mistake that production launchd would reject,
# instead of reducing both targets to their final label.
wrong_domain_postinstall="$temporary_root/postinstall-wrong-domain"
sed 's|bootstrap system |bootstrap gui/501 |g' \
    "$temporary_root/postinstall" > "$wrong_domain_postinstall"
chmod 700 "$wrong_domain_postinstall"
: > "$fail_once"
set +e
BREWMDM_TEST_LAUNCHD_STATE="$state" BREWMDM_TEST_LAUNCHD_FAIL_ONCE="$fail_once" \
    BREWMDM_TEST_IDENTIFIER_PREFIX="$identifier_prefix" \
    "$wrong_domain_postinstall" ignored ignored /
wrong_domain_status=$?
set -e
if [ "$wrong_domain_status" -eq 0 ]; then
    echo 'launchctl fake accepted a root LaunchDaemon in a GUI domain' >&2
    exit 1
fi

# The EXIT trap must restore every variant-derived service while preserving the
# failure from the lifecycle executable. This is deliberately exercised once
# against a no-compensation mutant so the assertion cannot pass only because
# the original harness never injected a lifecycle failure.
assert_lifecycle_failure_compensates() {
    script=$1
    : > "$state"
    set +e
    run_postinstall_with_lifecycle_status "$script" 42
    lifecycle_status=$?
    set -e
    [ "$lifecycle_status" -eq 42 ] || return 1
    for suffix in root-helper daemon containment apply scripts user-agent
    do
        grep -Fx "$identifier_prefix.$suffix" "$state" >/dev/null || return 1
    done
}

no_compensation_postinstall="$temporary_root/postinstall-no-compensation"
sed "s#trap 'recover_fixed_services || true' EXIT HUP INT TERM#trap - EXIT HUP INT TERM#" \
    "$temporary_root/postinstall" > "$no_compensation_postinstall"
chmod 700 "$no_compensation_postinstall"
if assert_lifecycle_failure_compensates "$no_compensation_postinstall"; then
    echo 'postinstall lifecycle-compensation mutant unexpectedly passed' >&2
    exit 1
fi
echo 'red: lifecycle-compensation mutant was rejected'

assert_lifecycle_failure_compensates "$temporary_root/postinstall"
echo 'green: lifecycle failure preserves status and restores variant services'

# A lifecycle that fails before the service account exists must not leave any
# fixed job registered against the missing user. Services of an install whose
# account is still present stay restored, as asserted above.
printf '%s\n' "$identifier_prefix.root-helper" "$identifier_prefix.daemon" \
    "$identifier_prefix.containment" "$identifier_prefix.apply" "$identifier_prefix.scripts" "$identifier_prefix.user-agent" > "$state"
rm -f "$account_marker"
set +e
run_postinstall_with_lifecycle_status "$temporary_root/postinstall" 42
absent_account_status=$?
set -e
: > "$account_marker"
if [ "$absent_account_status" -ne 42 ]; then
    echo "postinstall exited $absent_account_status instead of the lifecycle status 42" >&2
    exit 1
fi
if [ -s "$state" ]; then
    echo 'postinstall left jobs registered after the service account was never created:' >&2
    cat "$state" >&2
    exit 1
fi
echo 'green: failed lifecycle with no service account leaves no job registered'

echo 'service bootstrap compensation passed'
