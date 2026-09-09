---
id: BMA-0079
title: >-
  Greedy-only cask upgrade postcondition is a tautology, so a no-op brew run is
  recorded as executed-contained
status: Done
assignee:
  - '@codex'
created_date: '2026-09-08 15:30'
updated_date: '2026-09-09 09:15'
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
- [x] #1 A greedy-only cask upgrade that changes nothing on disk is NOT reported as executed-contained; a real test drives the no-op case and asserts the failing outcome
- [x] #2 The executor produces its own in-band evidence that a greedy-only upgrade changed the installed artifact, rather than relying on an operator measuring bytes by hand
- [x] #3 Where a greedy-only upgrade is genuinely unverifiable in band, the recorded outcome says so explicitly instead of claiming contained execution
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [x] #1 just check
- [x] #2 just --fmt --check
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Wave100 root freeze1: coordinator-local bounded installed app-bundle byte witness from installed receipt/config/Caskroom, with no change to protocol, state digest or recovery contracts. Test induced no-op against real temporary artifact bytes first and retain failure; then genuine byte mutation and unavailable evidence. Equal bytes record failed-contained; unavailable records containment-unknown. Root owns full gate, review, commits and source acceptance. No release; provisional BMA0062 AC1/4 and BMA0078 AC4 live re-verification parks for a future authorized package.

Wave101: authorized production executor/spawner seam amendment. Root freezes pre-witness immediately before posix_spawn after detached scheduling and all setup, post-witness after process completion, with executor-owned typed evidence and no coordinator fallback. Independent Sol/high design review precedes Terra/high implementation. Preserve and correct wave100 filesystem observer, add pre-spawn mutation/no-op regression, close all five security blockers, SwiftLint at most234, full gate and CodeRabbit plus final independent SECURITY. One root-only test release follows exact-source CI, then native no-op/genuine-upgrade proof. Canonical run record is brewmdm-control-plane/codex/wave101-lane-contract.md.

Wave102 narrow correction on frozen wave101 candidate: red-first cleared-greedy-state regression with actual consumption assertion, remove added postEntry conjunct and only touched over-queued fixture/comment. Full gate SwiftLint <=234, CodeRabbit and one independent delta SECURITY, then root source acceptance and CI before release.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Wave100 active checkpoint17:02Z: first real filesystem no-op regression failed on old coordinator exactly as expected (executedContained instead of executionFailedContained); log control-plane/codex/wave100-b-evidence/red-noop-first.txt. Initial65-test green was rejected by independent Sol/high SECURITY for actual receipt mismatch, stale prelaunch timing, noncanonical ordering, traversal omissions, descriptor races and unbounded metadata. Terra/high cycle1 is correcting only new local observer/witness seam; old v3 digest/v2 recovery/report wire remain frozen. No source commit or release/install. Root owns integrated gate, CodeRabbit, new SECURITY review, source AC closure and exact release park. Other wave state and authority ledger in control-plane/codex/wave100-run-state.json; binding goal codex/goal-2026-09-08-wave100.md. Do not treat this checkpoint as completion.

Wave100 candidate remains unlanded and all ACs unchecked. First no-op test correctly failed on the old postcondition: executedContained instead of executionFailedContained (control-plane/codex/wave100-b-evidence/red-noop-first.txt). Root chose bounded canonical app-bundle byte evidence, but final security review found unsupported/ambiguous receipts, incomplete enumeration, directory-generation/metadata races, and a production pre-spawn gap after the coordinator observation. The production executor/spawner seam predates this wave and cannot be amended under delegated section9 authority; no second redispatch was spent on a known hard boundary. Source/test candidate remains in primary worktree and control-plane/codex/wave100-unlanded-b.patch. Full just check failed lint235 vs baseline234; CodeRabbit attempt failed workspace authentication401 with no completed review. No release/install occurred. Resume requires explicit authority for a production launch-bound evidence handshake and its tests, correction of the remaining filesystem blockers, clean full gate and completed review, then source acceptance before any later authorised live proof.

Canonical Wave100 artifact directory: /Users/rob/repos/brewmdm/brewmdm-control-plane/codex/. Earlier control-plane/codex shorthand in the Wave100 notes refers to this directory; no retired control-plane directory exists. Retained candidate: /Users/rob/repos/brewmdm/brewmdm-control-plane/codex/wave100-unlanded-b.patch.

Wave101 initial frozen candidate passed full just check (session 97978, control-plane/codex/wave101-a-full-check.log), focused coordinator 71 and process 19 tests, with one native Homebrew fixture skipped. CodeRabbit completed on the m7kni plan with five findings. Root accepts directory-generation baseline, greedy post-flag clearing and readdir errno corrections; independent SECURITY also found executable-path traversal admission. Candidate remains unlanded for bounded correction. The SwiftLint requirement is at most 234; the earlier plan omitted the space. Final acceptance still requires corrected evidence and independent verdict.

Wave101 partial closeout: source remains unlanded after initial independent SECURITY BLOCK (control-plane/codex/wave101-a-security-final.md). The launch binding itself is accepted by review, but retained generation baselines, wrapper executable binding, cleared greedy post-state and vacuous negative tests remain material defects. Initial full just check passed and CodeRabbit completed with five findings; those are not source acceptance. Root prepared correction1 in wave101-a-cycle1-plan.md but failed to invoke the worker follow-up: repeated invalid wait calls reached no agent and do not count as valid redispatch cycles or a section9 two-cycle stop. This is a root orchestration failure, not an exhausted repair budget or missing owner authority. Resume directly with the authorized Terra/high correction packet, then independent Sol/high review, full gate, CodeRabbit second pass and exact-source CI. No AC is checked. Lane D did not run and floor400 is declared undelivered.

CORRECTION within wave101 before terminal report: root resolved the orchestration call and successfully invoked collaboration.followup_task for Terra/high correction1. The preceding partial-closeout park was premature and is superseded. Source repair now continues within the same original four-file seam and SwiftPM mutex. No correction budget was consumed by invalid root wait calls. Ledger currently records the still-undispatched state and will be reconciled only after source outcome. Final report has not been written.

Wave101 correction1 passed79 coordinator/19 process focused tests, full just check and second/final CodeRabbit0, but independent Sol/high review BLOCKED resource bounds, relative staging-link resolution and retained weak assertions (wave101-a-correction1-security-direct.md). Root authorized bounded correction2 in wave101-a-correction2-brief.md: depth64, aggregate path bytes1MiB, per-path4096, actual descriptor work/deadline accounting, canonical absolute staging links only, and each exact false-pass test repaired. Direct CLI worker runtime01a0832a-f778-7371-9a12-e508ca4a1444 verified Terra/high, workspace-write, no delegation; original worker completed. A repeated test-family failure after this correction stops the lane. Source remains uncommitted, no release. Do not treat prior superseded park checkpoint as current stop.

Wave101 final stop supersedes the earlier premature park and its same-run resumption. Correction2 passed81 coordinator tests,19 runner tests and the complete root just check (exit0, control-plane/codex/wave101-a-correction2-full-check.log), with SwiftLint234/234 and frozen hashes unchanged. Independent Sol/high SECURITY BLOCK in wave101-a-correction2-security-final.md confirms the repeated false-pass family: the cleared-greedy-flag test queues six before states then after, but execution consumes only five states, so after never reaches the postcondition. Production again requires postEntry.isOutdatedGreedy and rejects a genuine changed upgrade when that flag clears. The explicitly final correction attempt therefore stops under section9; no further repair this wave. Other corrected tests now discriminate, but remaining resource/fixture surfaces are not independently allowed after this stop. Source remains unlanded in four owned files. Patch SHA256 6fc657298a5ae097c764be182b6045ceef36c6f0a74c37fcd72372672e32e787; four file hashes in wave101-a-correction2-identity.json. CodeRabbit second/final pass was zero on correction1; correction2 used root delta review and independent SECURITY, not a third pass. All ACs remain unchecked. Lane D was never dispatched; floor400 is declared undelivered and unspent. Resume in a new authorized bounded cycle at the actual cleared-state predicate and a fixture asserting the consumed post-state, then independent SECURITY, full gate, accepted source and exact CI before live release proof.

Main, 2026-09-09, re-derived against the working tree at 590c913 and confirmed by Rob: the wave 101 stop was correct, and the remaining fix is far smaller than wave 101 believed. Correction2 added a second conjunct at HomebrewContainmentCoordinator.swift:2784, so the cask includeSelfUpdating branch now returns preEntry.isOutdatedGreedy AND postEntry.isOutdatedGreedy. That is a REGRESSION, not an incomplete fix. isOutdatedGreedy is membership in brew outdated --json=v2 --greedy, and for an auto_updates cask carrying a concrete version a successful upgrade makes installed equal tap, so the cask leaves that list and the flag CLEARS. requiresGreedyCaskArtifactEvidence gates on exactly that shape, so the branch rejects the dominant real case. Both success branches at lines 2563 and 2568 require the postcondition AND the witness, so a .changed filesystem witness cannot rescue it: a genuine upgrade reports executionFailedContained. The committed single-term predicate is vacuous inside an authorised operation because operationIsAuthorized already requires isOutdatedGreedy, so with it restored the new launch-bound witness alone decides the outcome, which is what AC1 to AC3 actually ask for. The test at HomebrewContainmentCoordinatorTests.swift:2062 queues seven states while the path consumes exactly five, so the changed post-state is never reached; were it consumed the assertion on line 2087 would fail, which independently proves the regression. Its fixture comment at line 1486 states the wrong belief in full. Resume narrowly: delete the added conjunct, make the fixture consume and assert the actual final state, keep the rest of correction2, re-run independent SECURITY on that diff only. Do not open a fresh three-cycle budget.

Wave102 source acceptance: retained the frozen Wave101 candidate, removed only the erroneous postEntry.isOutdatedGreedy conjunct, corrected the touched five-state/four-policy fixture with actual consumed-state assertions, and added the separate concrete-version auto_updates cleared-flag regression. That exact new test ran RED before the fix with executionFailedContained instead of executedContained (wave102-b-red-first-auto-updates.log); final focused coordinator82 and runner19 passed. Full just check exit0, SwiftLint234/234, complete CodeRabbit on m7kni plan0 findings, independent Sol/high delta SECURITY ALLOW (wave102-b-security.md). Delta SHA256471a7f1bbdc3c657caac4350e6cc170ed028b7318a7f4acce5474829530a526e; runner files remain byte-identical to frozen candidate. AC1-3 checked at source only: launch-bound changed evidence is mandatory, unchanged is non-success and unavailable remains explicitly unverifiable. Native opt-in/isolated helper/notarized-package fixture skips are not passes. Hardware proof follows exact-source CI through Lane C only. No protocol cut or new correction budget.

Wave102 installed proof complete on macos26 with signed test package0.3.51-wave102.7d3ccf8-test, source7d3ccf8, release34331320165, floor400. The package digest from its own sidecar is5645b293be785b56b49c8c7cbbcd4052867e58f76fde01bf7b3d616d267c9f05; provenance, signature, Gatekeeper and staple passed; both guests installed successfully and settled doctor checks all passed.
AC1 live: induced kitty no-op1dbe0260 emitted unchanged with identical in-band digests8a3817ec... despite brew termination succeeded, report execution-failed-contained and server failed. The initial repeatbc06249e was target-denied before launch and is not no-op proof. Archive of Homebrew LATEST_DOWNLOAD_SHA256 made the real current bundle eligible without altering app bytes or executor.
AC2 live: concrete-version auto_updates Amethyst0.24.2 to0.24.3 operation6fe9fd79 emitted changed30af62fd... toaa4c2aa1..., report executed-contained/server succeeded; ordinary outdated was empty and greedy included0.24.2 before, greedy empty after. Homebrew6.0.22 now upgrades auto_updates in ordinary mode by default; its supported HOMEBREW_NO_UPGRADE_AUTO_UPDATES_CASKS=1 fixture setting selected the required branch and was archived afterwards.
AC3 live: Rectangle0.99 to1.100 operation0a60659e emitted unavailable, report containment-unknown/server failed with brew termination succeeded. Its uninstall receipt key is outside the frozen supported app/command_wrapper/zap shape. This is explicitly unverifiable, not positive proof. The supported Amethyst fixture completed the positive check without changing that seam.
Populated kitty upgrade3d5fc0f9 emitted changed and executed-contained while preserving configuration, Dock/login item and app-directory inode918524 under current FDAgranted facts. BMA0062 AC1/4 and BMA0078 AC4 are reverified. Two new fixture apps remain installed; official tap/config and package temporary files are archived. Evidence is brewmdm-control-plane/codex/wave102-c-{native-final,amethyst-journal,noop-induced-journal,preservation-result,package-verification}.json. No production dispatch, second test dispatch, protocol cut or source widening.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Wave101 partial: launch-bound candidate preserved unlanded after repeated false-pass/post-state SECURITY BLOCK. Full local gate passed but no source acceptance or release. Resume boundary and exact patch identity are in the final implementation note.

Wave102 closes source and installed proof: changed concrete auto_updates upgrade succeeds, unchanged artifact fails despite brew exit0, unsupported witness reports containment-unknown. Full source gate SwiftLint234/234, CodeRabbit0, independent delta SECURITY ALLOW, exact source CI34330669896 and release34331320165 success.
<!-- SECTION:FINAL_SUMMARY:END -->
