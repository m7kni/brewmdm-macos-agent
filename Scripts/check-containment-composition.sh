#!/bin/sh
set -eu

fail() {
    echo 'containment composition policy failed' >&2
    exit 1
}

test "$#" -eq 1 || fail
source_file=$1
test -f "$source_file" || fail
test "$(grep -Fxc '        let scheduledPolicyProvider = FreshContainmentPolicyProvider(' "$source_file")" -eq 1 || fail
test "$(grep -Fxc '                policyProvider: scheduledPolicyProvider,' "$source_file")" -eq 1 || fail
test "$(grep -Fxc '            policyProvider: HomebrewPolicyEnforcementContextProvider {' "$source_file")" -eq 1 || fail
test "$(grep -Fc 'policyProvider: scheduledPolicyProvider' "$source_file")" -eq 1 || fail

echo 'containment composition policy passed'
