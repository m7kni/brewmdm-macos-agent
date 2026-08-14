#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
temporary_root=$(mktemp -d "${TMPDIR:-/tmp}/brewmdm-service-bootstrap.XXXXXX")
trap 'rm -rf -- "$temporary_root"' EXIT HUP INT TERM

fake_launchctl="$temporary_root/launchctl"
state="$temporary_root/state"
fail_once="$temporary_root/fail-once"
printf '%s\n' uk.brewmdm.root-helper uk.brewmdm.daemon uk.brewmdm.user-agent > "$state"
printf '%s\n' uk.brewmdm.containment > "$fail_once"

# The teardown wait sleeps between polls. Replace it so the timeout branch below
# costs nothing; the branch under test is the bounded retry, not the delay.
no_op_sleep="$temporary_root/sleep"
printf '#!/bin/sh\nexit 0\n' > "$no_op_sleep"
chmod 700 "$no_op_sleep"

sed \
    -e "s|/bin/launchctl|$fake_launchctl|g" \
    -e "s|/bin/sleep|$no_op_sleep|g" \
    -e "s|/usr/bin/id -u|printf 0|g" \
    -e "s|/usr/bin/stat -f '%u' /dev/console|printf 501|g" \
    -e "s|/Library/Application Support/BrewMDM/brewmdm-install-lifecycle|$temporary_root/lifecycle|g" \
    "$repo_root/Installer/postinstall" > "$temporary_root/postinstall"
chmod 700 "$temporary_root/postinstall"
printf '#!/bin/sh\nexit 0\n' > "$temporary_root/lifecycle"
chmod 700 "$temporary_root/lifecycle"

cat > "$fake_launchctl" <<'EOF'
#!/bin/sh
set -eu
state=${BREWMDM_TEST_LAUNCHD_STATE:?}
fail_once=${BREWMDM_TEST_LAUNCHD_FAIL_ONCE:?}
command=$1
shift
case "$command" in
    print)
        target=$1
        case "$target" in
            system/uk.brewmdm.root-helper|system/uk.brewmdm.daemon|system/uk.brewmdm.containment|system/uk.brewmdm.apply|gui/501/uk.brewmdm.user-agent) ;;
            *) exit 64 ;;
        esac
        label=${target##*/}
        grep -Fx "$label" "$state" >/dev/null
        ;;
    bootout)
        target=$1
        case "$target" in
            system/uk.brewmdm.root-helper|system/uk.brewmdm.daemon|system/uk.brewmdm.containment|system/uk.brewmdm.apply|gui/501/uk.brewmdm.user-agent) ;;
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
            /Library/LaunchDaemons/uk.brewmdm.root-helper.plist|/Library/LaunchDaemons/uk.brewmdm.daemon.plist|/Library/LaunchDaemons/uk.brewmdm.containment.plist|/Library/LaunchDaemons/uk.brewmdm.apply.plist)
                [ "$domain" = system ] || exit 64
                ;;
            /Library/LaunchAgents/uk.brewmdm.user-agent.plist)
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

if BREWMDM_TEST_LAUNCHD_STATE="$state" BREWMDM_TEST_LAUNCHD_FAIL_ONCE="$fail_once" \
    "$temporary_root/postinstall" ignored ignored /; then
    echo 'postinstall unexpectedly hid injected bootstrap failure' >&2
    exit 1
fi
for label in uk.brewmdm.root-helper uk.brewmdm.daemon uk.brewmdm.containment uk.brewmdm.apply uk.brewmdm.user-agent
do
    grep -Fx "$label" "$state" >/dev/null
done

# A normal upgrade with the GUI job already loaded must replace it rather than
# failing bootstrap with "service already loaded".
: > "$fail_once"
BREWMDM_TEST_LAUNCHD_STATE="$state" BREWMDM_TEST_LAUNCHD_FAIL_ONCE="$fail_once" \
    "$temporary_root/postinstall" ignored ignored /
grep -Fx uk.brewmdm.user-agent "$state" >/dev/null

# A job that never finishes tearing down must fail with the distinct code rather
# than racing into a bootstrap and getting launchd's "Bootstrap failed: 5:
# Input/output error" -- which is what failed a real upgrade on 2026-08-10 after
# the payload had already been shoved (#45). Every fixed system job must still be
# left loaded by the compensating trap.
: > "$fail_once"
sticky="$temporary_root/sticky"
printf '%s\n' uk.brewmdm.daemon > "$sticky"
set +e
BREWMDM_TEST_LAUNCHD_STATE="$state" BREWMDM_TEST_LAUNCHD_FAIL_ONCE="$fail_once" \
    BREWMDM_TEST_LAUNCHD_STICKY="$sticky" \
    "$temporary_root/postinstall" ignored ignored /
stuck_status=$?
set -e
if [ "$stuck_status" -ne 75 ]; then
    echo "postinstall exited $stuck_status for a job that never tore down; expected 75" >&2
    exit 1
fi
for label in uk.brewmdm.root-helper uk.brewmdm.daemon uk.brewmdm.containment uk.brewmdm.apply
do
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
    "$wrong_domain_postinstall" ignored ignored /
wrong_domain_status=$?
set -e
if [ "$wrong_domain_status" -eq 0 ]; then
    echo 'launchctl fake accepted a root LaunchDaemon in a GUI domain' >&2
    exit 1
fi

echo 'service bootstrap compensation passed'
