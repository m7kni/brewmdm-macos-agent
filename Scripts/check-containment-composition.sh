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
# The local invocation and forwarded brew update runners pass the policy
# source directly; the forwarded upgrade-all passes it to its coordinator.
test "$(grep -Fxc '            policyProvider: policySource,' "$source_file")" -eq 2 || fail
test "$(grep -Fxc '                policyProvider: policySource,' "$source_file")" -eq 1 || fail
# Every manual runner reads the stored verified policy first: the local
# invocation, and the forwarded brew update and upgrade-all (macos-agent #440).
# The source asks the control plane only when that read fails, and opens the
# device only on a current "no policy assigned" answer (macos-agent #665).
test "$(grep -Fc 'policyProvider: policySource,' "$source_file")" -eq 3 || fail
test "$(grep -Fxc '            cached: { try await currentPolicyContext(store: policyStore) },' "$source_file")" -eq 1 || fail
test "$(grep -Fxc '        let policySource = BrewMDMContainmentPolicyContextSource(' "$source_file")" -eq 1 || fail
test "$(grep -Fc 'policyProvider: scheduledPolicyProvider' "$source_file")" -eq 1 || fail
# The scheduled, local invocation and upgrade-all runners take the
# durable-state customer mirror guard (macos-agent #284). The forwarded update
# needs none: its runner refuses any boundary but the public default.
test "$(grep -Fxc '        let mirrorGuard = HomebrewMirrorLocalGuard(store: DarwinHomebrewMirrorAssignmentStore())' "$source_file")" -eq 1 || fail
test "$(grep -Fc 'mirrorAdmission: mirrorGuard' "$source_file")" -eq 3 || fail

echo 'containment composition policy passed'
