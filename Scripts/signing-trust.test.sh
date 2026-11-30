#!/bin/sh
# Runs Scripts/signing-trust.sh against stub Apple tools, on macOS and Linux. The
# certificates are made here, so nothing in this test is a real identity.
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
script="$repo_root/Scripts/signing-trust.sh"
root=$(mktemp -d "${TMPDIR:-/tmp}/brewmdm-signing-trust.XXXXXX")
trap 'rm -rf -- "$root"' EXIT HUP INT TERM
bin="$root/bin"
mkdir "$bin"

fail() {
    echo "signing-trust test failed: $1" >&2
    if [ -f "$root/out" ]; then cat "$root/out" >&2; fi
    exit 1
}

openssl=/usr/bin/openssl
# A throwaway CA standing in for G2, and a leaf it issued.
cat >"$root/openssl.cnf" <<'EOF'
[req]
distinguished_name = dn
prompt = no
[dn]
CN = signing-trust-test-ca
EOF
"$openssl" req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$root/openssl.cnf" \
    -keyout "$root/ca.key" -out "$root/g2.pem" 2>/dev/null
"$openssl" req -new -newkey rsa:2048 -nodes -config "$root/openssl.cnf" -subj '/CN=SENTINEL PERSON NAME' \
    -keyout "$root/leaf.key" -out "$root/leaf.csr" 2>/dev/null
"$openssl" x509 -req -in "$root/leaf.csr" -CA "$root/g2.pem" -CAkey "$root/ca.key" -set_serial 7 \
    -days 365 -out "$root/leaf.pem" 2>/dev/null
digest() { "$openssl" x509 -in "$1" -noout -fingerprint "-$2" | sed 's/.*=//; s/://g'; }
g2_sha256=$(digest "$root/g2.pem" sha256)
leaf_sha1=$(digest "$root/leaf.pem" sha1)
leaf_sha256=$(digest "$root/leaf.pem" sha256)
other_sha1=00112233445566778899AABBCCDDEEFF00112233
keychain="$root/release.keychain-db"

# The stubs read their behaviour from files in $root/state, because the workflow
# runs the report with an empty environment.
mkdir "$root/state"
cat >"$bin/security" <<EOF
#!/bin/sh
state="$root/state"
root="$root"
keychain="$keychain"
g2="$g2_sha256"
leaf1="$leaf_sha1"
leaf256="$leaf_sha256"
EOF
cat >>"$bin/security" <<'EOF'
has() { test -e "$state/$1"; }
command=$1
shift
case "$command" in
    find-certificate)
        has find-certificate-broken && exit 1
        # exec: the alarm must hit sleep itself, or the substitution waits for it.
        has find-certificate-hang && exec sleep 45
        # errSecItemNotFound: an empty result, which is an answer, not a failure.
        has find-certificate-empty && exit 44
        with_pem=no
        target=effective
        for argument do
            case "$argument" in
                -p) with_pem=yes ;;
                -*) ;;
                /Library/Keychains/System.keychain) target=system ;;
                *SystemRootCertificates.keychain) target=roots ;;
                *) target=signing ;;
            esac
        done
        # The System keychain always holds some other certificate, so a check that
        # matches any certificate, rather than the pinned one, is told yes wrongly.
        case "$target" in
            system|effective) printf 'SHA-256 hash: %s\nSHA-1 hash: %s\n' 0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF 98 ;;
        esac
        g2_here=no
        case "$target" in
            signing) g2_here=yes ;;
            system|effective) has g2-in-system && g2_here=yes ;;
        esac
        if [ "$g2_here" = yes ]; then
            printf 'SHA-256 hash: %s\nSHA-1 hash: %s\n' "$g2" 99
            [ "$with_pem" = yes ] && cat "$root/g2.pem"
        fi
        if [ "$target" = signing ] && ! has leaf-missing; then
            printf 'SHA-256 hash: %s\nSHA-1 hash: %s\n' "$leaf256" "$leaf1"
            [ "$with_pem" = yes ] && cat "$root/leaf.pem"
        fi
        exit 0
        ;;
    list-keychains)
        if [ "$#" -eq 0 ]; then
            echo '    "/Library/Keychains/System.keychain"'
            has effective-has-signing && echo "    \"$keychain\""
        else
            echo "    \"$keychain\""
        fi
        exit 0
        ;;
    find-identity)
        if [ "$1" = -v ]; then
            if has valid; then
                echo "  1) $leaf1 \"SENTINEL PERSON NAME\""
                echo '     1 valid identities found'
            else
                echo '     0 valid identities found'
            fi
        else
            echo 'Policy: Code Signing'
            echo '  Matching identities'
            has no-key || echo "  1) $leaf1 \"SENTINEL PERSON NAME\" (CSSMERR_TP_NOT_TRUSTED)"
            if has no-key; then echo '     0 identities found'; else echo '     1 identities found'; fi
            echo '  Valid identities only'
            if has valid; then echo '     1 valid identities found'; else echo '     0 valid identities found'; fi
        fi
        exit 0
        ;;
    verify-cert)
        certificates=0
        online=no
        for argument do
            [ "$argument" = -c ] && certificates=$((certificates + 1))
            [ "$argument" = -R ] && online=yes
        done
        if [ "$online" = yes ] && has revoked; then
            echo 'Cert Verify Result: CSSMERR_TP_CERT_REVOKED' >&2
            exit 1
        fi
        if [ "$certificates" -eq 1 ] && ! has chain-alone-ok; then
            echo 'Cert Verify Result: CSSMERR_TP_NOT_TRUSTED' >&2
            exit 1
        fi
        if [ "$certificates" -eq 2 ] && has chain-broken; then
            echo 'Cert Verify Result: CSSMERR_TP_INVALID_ANCHOR_CERT' >&2
            exit 1
        fi
        echo '...certificate verification successful.'
        exit 0
        ;;
esac
exit 2
EOF
cat >"$bin/launchctl" <<EOF
#!/bin/sh
state="$root/state"
EOF
cat >>"$bin/launchctl" <<'EOF'
case "$1" in
    managername) if test -e "$state/manager"; then cat "$state/manager"; else exit 1; fi ;;
    print) exit 113 ;;
esac
EOF
cat >"$bin/sw_vers" <<'EOF'
#!/bin/sh
echo 27.0
EOF
cat >"$bin/date" <<EOF
#!/bin/sh
if [ "\$*" = '-u +%s' ] && [ -e "$root/state/epoch" ]; then
    cat "$root/state/epoch"
    exit 0
fi
exec /bin/date "\$@"
EOF
chmod +x "$bin"/*

# given FLAG... : a clean state with these flags, in the system session.
given() {
    rm -rf -- "$root/state"
    mkdir "$root/state"
    echo System >"$root/state/manager"
    for flag do : >"$root/state/$flag"; done
}

run() {
    status=0
    env -i PATH="$bin:/usr/bin:/bin" HOME="$root" RUNNER_TEMP="$root" "$script" "$@" >"$root/out" 2>&1 || status=$?
}
preflight() { run preflight "$root/g2.pem"; }
report() { run report "$root/g2.pem" "$keychain" "$leaf_sha1" "$other_sha1"; }
says() { grep -F -- "$1" "$root/out" >/dev/null || fail "missing: $1"; }

# The failing run: system session, G2 only in the job's keychain.
given
preflight
test "$status" -eq 1 || fail 'preflight accepted a host that cannot chain'
says 'cause=g2-intermediate-not-in-system-keychain launchd_manager=System'
echo LoginWindow >"$root/state/manager"
preflight
test "$status" -eq 1 || fail 'preflight accepted the loginwindow session'
# The same host with G2 installed, and a logged-in VM without it, both go on.
given g2-in-system
preflight
test "$status" -eq 0 || fail 'preflight refused a host with G2 in the System keychain'
for session in Aqua Background; do
    given
    echo "$session" >"$root/state/manager"
    preflight
    test "$status" -eq 0 || fail "preflight refused a $session session"
done
# It refuses on what it knows, never on what it could not read.
given
rm "$root/state/manager"
preflight
test "$status" -eq 0 || fail 'preflight refused an unknown session'
given find-certificate-broken
preflight
test "$status" -eq 0 || fail 'preflight refused on a lookup that did not run'
says 'g2_in_system_keychain=unknown'
# An empty result (exit 44) is a real no, so the host is refused; a lookup that
# hangs is bounded at 20 s by the script (no override exists, so the case takes
# that long) and then counts as unknown, so the host is not refused.
given find-certificate-empty
preflight
test "$status" -eq 1 || fail 'preflight did not refuse on an empty System keychain lookup (exit 44)'
says 'g2_in_system_keychain=no'
given find-certificate-hang
started=$(date +%s)
preflight
elapsed=$(($(date +%s) - started))
test "$elapsed" -lt 40 || fail "a hanging lookup was not bounded (took ${elapsed}s)"
test "$status" -eq 0 || fail 'preflight refused on a lookup that hung'
says 'g2_in_system_keychain=unknown'

# The report names the cause, one at a time, and always exits 0.
verdict() {
    expected=$1
    shift
    given "$@"
    [ -z "${verdict_epoch:-}" ] || printf '%s\n' "$verdict_epoch" >"$root/state/epoch"
    [ -z "${verdict_manager:-}" ] || printf '%s\n' "$verdict_manager" >"$root/state/manager"
    report
    test "$status" -eq 0 || fail "report exited $status for $expected"
    grep -E "verdict: $expected\$" "$root/out" >/dev/null || fail "expected verdict $expected"
    test "$(grep -c 'verdict:' "$root/out")" -eq 1 || fail "more than one verdict for $expected"
    # Nothing identifying, no key data, no path and no leftover scratch.
    if grep -E "SENTINEL|BEGIN|$root|[0-9A-F]{40}" "$root/out" >/dev/null; then
        fail "report leaked for $expected"
    fi
    if ls -d "$root"/signing-trust.* >/dev/null 2>&1; then fail "scratch left for $expected"; fi
}
verdict_epoch=
verdict_manager=
verdict g2-unreachable-in-system-session
says 'launchd_manager=System'
says 'effective_count=1 effective_has_signing_keychain=no user_domain_has_signing_keychain=yes'
says 'g2_signing_keychain=yes g2_system_keychain=no g2_effective_list=no'
says 'matching=1 valid=0 codes=CSSMERR_TP_NOT_TRUSTED'
says 'which=application present=yes'
says 'clock=within issued_by_pinned_g2=yes chain_as_found=CSSMERR_TP_NOT_TRUSTED chain_with_g2=ok revocation_online=ok'
says 'which=installer present=no'
verdict_manager=Aqua
verdict g2-unreachable-in-user-session
verdict_manager=
verdict valid valid g2-in-system chain-alone-ok
verdict certificate-not-in-keychain leaf-missing
verdict certificate-revoked revoked chain-alone-ok
verdict chain-fails-even-with-g2 chain-broken
verdict no-private-key-for-certificate no-key chain-alone-ok
verdict identity-filtered-for-another-reason chain-alone-ok
verdict_epoch=946684800
verdict certificate-not-yet-valid-or-clock-behind
verdict_epoch=4102444800
verdict certificate-expired-or-clock-ahead
verdict_epoch=

run report "$root/g2.pem"
test "$status" -eq 64 || fail 'report accepted missing arguments'
run other "$root/g2.pem"
test "$status" -eq 64 || fail 'an unknown mode was accepted'

echo 'signing-trust tests passed'
