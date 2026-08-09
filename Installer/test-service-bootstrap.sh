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

sed \
    -e "s|/bin/launchctl|$fake_launchctl|g" \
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
        label=${1##*/}
        grep -Fx "$label" "$state" >/dev/null
        ;;
    bootout)
        label=${1##*/}
        grep -Fxv "$label" "$state" > "$state.next" || true
        mv "$state.next" "$state"
        ;;
    bootstrap)
        plist=$2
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

echo 'service bootstrap compensation passed'
