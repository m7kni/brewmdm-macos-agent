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
# Both runners take the durable-state customer mirror guard (macos-agent #284).
test "$(grep -Fxc '        let mirrorGuard = HomebrewMirrorLocalGuard(store: DarwinHomebrewMirrorAssignmentStore())' "$source_file")" -eq 1 || fail
test "$(grep -Fc 'mirrorAdmission: mirrorGuard' "$source_file")" -eq 2 || fail

echo 'containment composition policy passed'
