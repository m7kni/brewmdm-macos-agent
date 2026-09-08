---
id: BMA-0079
title: >-
  Greedy-only cask upgrade postcondition is a tautology, so a no-op brew run is
  recorded as executed-contained
status: To Do
assignee: []
created_date: '2026-09-08 15:30'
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
