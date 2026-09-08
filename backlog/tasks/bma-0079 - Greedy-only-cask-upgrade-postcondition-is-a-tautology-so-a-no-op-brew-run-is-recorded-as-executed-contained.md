---
id: BMA-0079
title: >-
  Greedy-only cask upgrade postcondition is a tautology, so a no-op brew run is
  recorded as executed-contained
status: Parked
assignee:
  - '@codex'
created_date: '2026-09-08 15:30'
updated_date: '2026-09-08 17:33'
labels: []
dependencies: []
priority: high
type: bug
ordinal: 86000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
In `HomebrewContainmentCoordinator.targetPostconditionSatisfied`, the cask/includeSelfUpdating branch is:

    if preEntry.isOutdated { return ordinaryUpgradeCompleted }
    return preEntry.isOutdatedGreedy

For a greedy-only target (a `latest` or self-updating cask, where isOutdated is false and isOutdatedGreedy is true) that final line is a **pre-state** read. It never inspects postEntry and never compares content digests. `operationIsAuthorized` has already required `isOutdatedGreedy == true` for exactly this policy, so the postcondition can only ever return true here.

Consequence: for greedy-only casks the outcome decision at the call site reduces to `executionSucceeded` alone, i.e. brew exited 0. `brew upgrade --cask --greedy <x>` can exit 0 having changed nothing, so a no-op is recorded as `executed-contained` with a server target of `succeeded`.

This is not hypothetical for the wave 99 witness: kitty@nightly is `latest` and took exactly this branch. That upgrade genuinely did execute, but the proof was root measuring the app executable's SHA256 out of band (3a04d176... to a3719cba...), not anything the executor produced. The containment executor exists to produce trustworthy in-band evidence and currently cannot distinguish a successful greedy upgrade from a no-op.

The dropped digest comparison was deliberate and the reason is sound: a `latest` cask keeps the same Homebrew metadata, so contentDigest does not move even when the app bytes do. The gap is that nothing replaced it. Found by main on 2026-09-08 reviewing wave 99 against source; the wave 99 report notes the weakened postcondition but does not record that it became unconditional.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 A greedy-only cask upgrade that changes nothing on disk is NOT reported as executed-contained; a real test drives the no-op case and asserts the failing outcome
- [ ] #2 The executor produces its own in-band evidence that a greedy-only upgrade changed the installed artifact, rather than relying on an operator measuring bytes by hand
- [ ] #3 Where a greedy-only upgrade is genuinely unverifiable in band, the recorded outcome says so explicitly instead of claiming contained execution
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 just check
- [ ] #2 just --fmt --check
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Wave100 root freeze1: coordinator-local bounded installed app-bundle byte witness from installed receipt/config/Caskroom, with no change to protocol, state digest or recovery contracts. Test induced no-op against real temporary artifact bytes first and retain failure; then genuine byte mutation and unavailable evidence. Equal bytes record failed-contained; unavailable records containment-unknown. Root owns full gate, review, commits and source acceptance. No release; provisional BMA0062 AC1/4 and BMA0078 AC4 live re-verification parks for a future authorized package.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Wave100 active checkpoint17:02Z: first real filesystem no-op regression failed on old coordinator exactly as expected (executedContained instead of executionFailedContained); log control-plane/codex/wave100-b-evidence/red-noop-first.txt. Initial65-test green was rejected by independent Sol/high SECURITY for actual receipt mismatch, stale prelaunch timing, noncanonical ordering, traversal omissions, descriptor races and unbounded metadata. Terra/high cycle1 is correcting only new local observer/witness seam; old v3 digest/v2 recovery/report wire remain frozen. No source commit or release/install. Root owns integrated gate, CodeRabbit, new SECURITY review, source AC closure and exact release park. Other wave state and authority ledger in control-plane/codex/wave100-run-state.json; binding goal codex/goal-2026-09-08-wave100.md. Do not treat this checkpoint as completion.

Wave100 candidate remains unlanded and all ACs unchecked. First no-op test correctly failed on the old postcondition: executedContained instead of executionFailedContained (control-plane/codex/wave100-b-evidence/red-noop-first.txt). Root chose bounded canonical app-bundle byte evidence, but final security review found unsupported/ambiguous receipts, incomplete enumeration, directory-generation/metadata races, and a production pre-spawn gap after the coordinator observation. The production executor/spawner seam predates this wave and cannot be amended under delegated section9 authority; no second redispatch was spent on a known hard boundary. Source/test candidate remains in primary worktree and control-plane/codex/wave100-unlanded-b.patch. Full just check failed lint235 vs baseline234; CodeRabbit attempt failed workspace authentication401 with no completed review. No release/install occurred. Resume requires explicit authority for a production launch-bound evidence handshake and its tests, correction of the remaining filesystem blockers, clean full gate and completed review, then source acceptance before any later authorised live proof.

Canonical Wave100 artifact directory: /Users/rob/repos/brewmdm/brewmdm-control-plane/codex/. Earlier control-plane/codex shorthand in the Wave100 notes refers to this directory; no retired control-plane directory exists. Retained candidate: /Users/rob/repos/brewmdm/brewmdm-control-plane/codex/wave100-unlanded-b.patch.
<!-- SECTION:NOTES:END -->
