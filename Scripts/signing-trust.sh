#!/bin/sh
# Says why a Developer ID identity cannot be used on this runner, without any
# secret. Two modes, both called from release-package.yml:
#
#   signing-trust.sh preflight G2_PEM
#       Before the gate and before OpenBao is read. Exits 1 on a runner that
#       cannot chain a G2-issued identity whatever the job imports.
#   signing-trust.sh report G2_PEM KEYCHAIN APPLICATION_SHA1 INSTALLER_SHA1
#       After the import. Prints the facts and one verdict. Always exits 0: the
#       find-identity assertions in the workflow decide, never this report.
#
# Why a runner can import two keys, two certificates and the G2 intermediate and
# still have no valid identity: a process started by a LaunchDaemon, under
# whatever account, is in the root security session and the System launchd
# domain. Security.framework then takes its keychain search list from the SYSTEM
# preference domain (StorageManager::defaultPreferenceDomain), so the
# "list-keychains -d user" call in the workflow changes a list nothing reads.
# find-identity itself runs in process: it searches identities with
# SecIdentitySearchCreateWithPolicy over the keychain it is given and the
# session's search list (SecurityTool/macOS/identity_find.m, Security-61901.80.25),
# so the system trustd is not credited here for the 0 valid identities. What is
# established is that an intermediate that lives only in the job's own keychain
# is not in the root session's search list, which does hold
# /Library/Keychains/System.keychain. A runner in a logged-in session has none of
# this.
#
# Output is counts, dates, yes/no answers, CSSMERR names and versions. It never
# prints a certificate subject, a serial, a path, key data or an environment.
set -eu

usage() {
    echo 'usage: signing-trust.sh preflight G2_PEM | report G2_PEM KEYCHAIN APPLICATION_SHA1 INSTALLER_SHA1' >&2
    exit 64
}

openssl_bin=/usr/bin/openssl
system_keychain=/Library/Keychains/System.keychain
root_keychain=/System/Library/Keychains/SystemRootCertificates.keychain
# Apple Root CA, public, the anchor of the Developer ID chain.
apple_root_sha256=B0B1730ECBC7FF4505142C49F1295E6EDA6BCAED7E2C68C5BE91B5A11001F024

# Every Security call is bounded. macOS ships no timeout(1); an alarm set before
# exec survives it.
bounded() {
    /usr/bin/perl -e 'alarm shift @ARGV; exec @ARGV or exit 127' 20 "$@"
}

# Whether the certificate with this SHA-256 is in the named keychain, or with no
# keychain, in the search list this process really uses. A lookup that could not
# run is unknown, never no: the preflight must not refuse a host over it. Exit 44
# is errSecItemNotFound, an empty result.
certificate_held() {
    fingerprint=$1
    shift
    held_status=0
    held=$(bounded security find-certificate -a -Z "$@" 2>/dev/null) || held_status=$?
    case "$held_status" in
        0|44) ;;
        *) echo unknown; return ;;
    esac
    if printf '%s\n' "$held" | grep -Fx "SHA-256 hash: $fingerprint" >/dev/null; then
        echo yes
    else
        echo no
    fi
}

# System and LoginWindow are the two managers Security.framework treats as the
# system context.
launchd_manager() {
    manager=$(bounded launchctl managername 2>/dev/null | head -1 | tr -cd 'A-Za-z') || manager=
    echo "${manager:-unknown}"
}

in_system_context() {
    case "$1" in
        System|LoginWindow) return 0 ;;
        *) return 1 ;;
    esac
}

pinned_g2_fingerprint() {
    "$openssl_bin" x509 -in "$1" -noout -fingerprint -sha256 | sed 's/.*=//; s/://g'
}

test "$#" -ge 2 || usage
mode=$1
g2_pem=$2
test -f "$g2_pem" || usage
g2_sha256=$(pinned_g2_fingerprint "$g2_pem")
test -n "$g2_sha256"
manager=$(launchd_manager)
g2_in_system=$(certificate_held "$g2_sha256" "$system_keychain")

case "$mode" in
    preflight)
        test "$#" -eq 2 || usage
        echo "signing-trust preflight: launchd_manager=$manager g2_in_system_keychain=$g2_in_system"
        if in_system_context "$manager" && [ "$g2_in_system" = no ]; then
            echo "::error::signing host cannot chain the pinned identities: cause=g2-intermediate-not-in-system-keychain launchd_manager=$manager. This runner is in the system security session, which reads only the System keychain for intermediates. Install the public Packaging/apple-developer-id-g2-ca.pem there (AGENT-NOTES.md, signing host). No signing material was read."
            exit 1
        fi
        exit 0
        ;;
    report) test "$#" -eq 5 || usage ;;
    *) usage ;;
esac

signing_keychain=$3
application_sha1=$4
installer_sha1=$5
# Nothing below may end the script: a fact that cannot be read is printed as
# unknown, and the verdict falls back to the facts that could be.
set +e

umask 077
scratch=$(mktemp -d "${RUNNER_TEMP:-/tmp}/signing-trust.XXXXXX") || exit 0
trap 'rm -rf -- "$scratch"' EXIT HUP INT TERM

search_list_holds_signing() {
    if bounded security list-keychains "$@" 2>/dev/null | grep -F "\"$signing_keychain\"" >/dev/null; then
        echo yes
    else
        echo no
    fi
}

# The certificate with this SHA-1, as DER. find-certificate -p adds only hash
# lines and PEM when -Z is set, so nothing but the certificate is written.
extract_certificate() {
    bounded security find-certificate -a -Z -p "$signing_keychain" 2>/dev/null \
        | /usr/bin/awk -v want="SHA-1 hash: $1" '
            /^SHA-1 hash: / { found = ($0 == want); next }
            found && /^-----BEGIN CERTIFICATE-----$/ { copying = 1 }
            copying { print }
            copying && /^-----END CERTIFICATE-----$/ { exit }
        ' >"$scratch/leaf.pem"
    test -s "$scratch/leaf.pem" \
        && "$openssl_bin" x509 -in "$scratch/leaf.pem" -outform DER -out "$2" 2>/dev/null
}

# ok, the CSSMERR name, or the exit status when there is neither.
verify_chain() {
    verify_output=$(bounded security verify-cert "$@" 2>&1)
    verify_status=$?
    if [ "$verify_status" -eq 0 ]; then
        echo ok
        return
    fi
    verify_code=$(printf '%s\n' "$verify_output" | grep -o 'CSSMERR_[A-Z_0-9]*' | head -1)
    echo "${verify_code:-exit-$verify_status}"
}

field() {
    "$openssl_bin" x509 -inform DER -in "$1" -noout "$2" 2>/dev/null | sed 's/^[A-Za-z]*=//' | head -1
}

# before, within or after the certificate's validity at the runner's own clock.
validity() {
    /usr/bin/perl -MTime::Local -e '
        my %m; @m{qw(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)} = (0..11);
        sub epoch {
            $_[0] =~ /^(\w{3})\s+(\d+)\s+(\d+):(\d+):(\d+)\s+(\d{4})\s+GMT$/ or exit 1;
            return timegm($5, $4, $3, $2, $m{$1}, $6);
        }
        my ($now, $from, $to) = ($ARGV[0], epoch($ARGV[1]), epoch($ARGV[2]));
        print $now < $from ? "before" : $now > $to ? "after" : "within";
    ' "$(date -u +%s)" "$1" "$2" 2>/dev/null || echo unknown
}

effective_holds_signing=$(search_list_holds_signing)
user_holds_signing=$(search_list_holds_signing -d user)
effective_count=$(bounded security list-keychains 2>/dev/null | grep -c '"')
g2_in_signing=$(certificate_held "$g2_sha256" "$signing_keychain")
g2_in_effective=$(certificate_held "$g2_sha256")
root_present=$(certificate_held "$apple_root_sha256" "$root_keychain")
user_domain=no
if bounded launchctl print "user/$(id -u)" >/dev/null 2>&1; then user_domain=yes; fi
g2_der=$scratch/g2.der
"$openssl_bin" x509 -in "$g2_pem" -outform DER -out "$g2_der" 2>/dev/null

echo "signing-trust host: macos=$(sw_vers -productVersion 2>/dev/null) build=$(sw_vers -buildVersion 2>/dev/null) clock_utc=$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
echo "signing-trust session: launchd_manager=$manager user_domain=$user_domain"
echo "signing-trust search-list: effective_count=$effective_count effective_has_signing_keychain=$effective_holds_signing user_domain_has_signing_keychain=$user_holds_signing"
echo "signing-trust anchors: apple_root=$root_present g2_signing_keychain=$g2_in_signing g2_system_keychain=$g2_in_system g2_effective_list=$g2_in_effective"

identities=$(bounded security find-identity -p codesigning "$signing_keychain" 2>/dev/null)
matching=$(printf '%s\n' "$identities" | sed -n 's/^ *\([0-9][0-9]*\) identities found$/\1/p' | head -1)
valid=$(printf '%s\n' "$identities" | sed -n 's/^ *\([0-9][0-9]*\) valid identities found$/\1/p' | head -1)
codes=$(printf '%s\n' "$identities" | grep -o 'CSSMERR_[A-Z_0-9]*' | sort -u | tr '\n' ',' | sed 's/,$//')
echo "signing-trust identities: policy=codesigning matching=${matching:-unknown} valid=${valid:-unknown} codes=${codes:-none}"

# $1 label, $2 SHA-1, $3 policy. Sets the leaf_* facts for the verdict.
describe_certificate() {
    leaf_der=$scratch/$1.der
    leaf_present=no
    leaf_validity=unknown
    leaf_alone=unknown
    leaf_with_g2=unknown
    leaf_revocation=unknown
    if ! extract_certificate "$2" "$leaf_der"; then
        echo "signing-trust certificate: which=$1 present=no"
        return
    fi
    leaf_present=yes
    not_before=$(field "$leaf_der" -startdate)
    not_after=$(field "$leaf_der" -enddate)
    leaf_validity=$(validity "$not_before" "$not_after")
    issued_by_g2=no
    if [ "$(field "$leaf_der" -issuer_hash)" = "$("$openssl_bin" x509 -in "$g2_pem" -noout -subject_hash 2>/dev/null)" ]; then
        issued_by_g2=yes
    fi
    # -L: no network, which is how find-identity evaluates.
    leaf_alone=$(verify_chain -c "$leaf_der" -p "$3" -L)
    leaf_with_g2=$(verify_chain -c "$leaf_der" -c "$g2_der" -p "$3" -L)
    leaf_revocation=$(verify_chain -c "$leaf_der" -c "$g2_der" -p "$3" -R ocsp -R require)
    echo "signing-trust certificate: which=$1 present=yes not_before='$not_before' not_after='$not_after' clock=$leaf_validity issued_by_pinned_g2=$issued_by_g2 chain_as_found=$leaf_alone chain_with_g2=$leaf_with_g2 revocation_online=$leaf_revocation"
}

describe_certificate installer "$installer_sha1" basic
describe_certificate application "$application_sha1" codeSign

if bounded security find-identity -v -p codesigning "$signing_keychain" 2>/dev/null \
    | grep -F "$application_sha1" >/dev/null; then
    echo 'signing-trust verdict: valid'
    exit 0
fi
if [ "$leaf_present" = no ]; then
    verdict=certificate-not-in-keychain
elif [ "$leaf_validity" = before ]; then
    verdict=certificate-not-yet-valid-or-clock-behind
elif [ "$leaf_validity" = after ]; then
    verdict=certificate-expired-or-clock-ahead
elif [ "$leaf_revocation" = CSSMERR_TP_CERT_REVOKED ]; then
    verdict=certificate-revoked
elif [ "$leaf_with_g2" != ok ]; then
    verdict=chain-fails-even-with-g2
elif [ "$leaf_alone" != ok ]; then
    if in_system_context "$manager"; then
        verdict=g2-unreachable-in-system-session
    else
        verdict=g2-unreachable-in-user-session
    fi
elif [ "${matching:-0}" = 0 ]; then
    verdict=no-private-key-for-certificate
else
    verdict=identity-filtered-for-another-reason
fi
echo "::error::signing-trust verdict: $verdict"
exit 0
