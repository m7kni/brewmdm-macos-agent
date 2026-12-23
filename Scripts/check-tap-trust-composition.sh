#!/bin/sh
set -eu

# Check that both production entry points name the current enrolment for tap trust.
# Without that call every managed tap is untrusted, and nothing reports it.
# Usage: check-tap-trust-composition.sh <daemon> <containment executor>
fail() {
    echo "tap trust composition policy failed: $1" >&2
    exit 1
}

test "$#" -eq 2 || fail 'expected two entry points'
# The daemon names it as soon as a start has read the binding.
awk '/^ *let authority = try binding\.policyBootstrapAuthority\(\)$/ { bound = NR }
     /^ *ManagedTapTrustEnrolment\.use\(authority\)$/ && bound && NR == bound + 1 { calls++ }
     END { exit calls != 1 }' "$1" || fail 'daemon does not name its enrolment'

# The executor names it where it validates the identity, which every policy decision needs.
awk '/^    private static func validatedIdentity\(\)/ { identity = 1 }
     /^    }$/ { identity = 0 }
     identity && /^ *ManagedTapTrustEnrolment\.use\(try binding\.policyBootstrapAuthority\(\)\)$/ { named = NR }
     identity && /^ *return ContainmentIdentity\(/ && named && NR == named + 1 { calls++ }
     END { exit calls != 1 }' "$2" || fail 'containment executor does not name its enrolment'

echo 'tap trust composition policy passed'
