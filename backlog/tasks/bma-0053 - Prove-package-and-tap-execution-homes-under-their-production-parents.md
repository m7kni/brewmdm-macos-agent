---
id: BMA-0053
title: Prove package and tap execution homes under their production parents
status: Done
assignee:
  - '@codex'
created_date: '2026-08-24 10:10'
updated_date: '2026-09-02 06:49'
labels: []
dependencies: []
priority: high
type: task
ordinal: 55000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Fallback audit found that package and tap execution-home checks use fixed production parents but every permission, swap and cleanup test injects a temporary parent. Exercise the default initializers under the real service identity.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 As the actual brewmdm account, both default initializers prove exact parent and child ownership, mode and initial emptiness under /private/var/db/brewmdm.
- [x] #2 Immediate pre-spawn pathname/inode readback succeeds and native brew works while each execution home is active.
- [x] #3 Each child is removed after use, including when the production parent was initially absent.
- [x] #4 A controlled real-parent pathname replacement fails closed; all state is restored and cleaned afterward.
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [x] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Wave 82: run both production-default execution-home initializers as brewmdm, prove pre-spawn identity and native brew, verify cleanup including initially absent parent behavior, then prove pathname replacement fails closed and restore.

Wave 84 Lane A boundary: land the standalone compiled probe target and parent-path pre-spawn revalidation as explicitly incomplete, non-shipping scaffolding; keep all installed-host acceptance criteria open, name every deliberate runtime gap, run focused build/tests plus CodeRabbit and the repository gate, commit with explicit paths, then park each task at the exact host-execution resume boundary.

Wave 85 Lane A: compile and run the standalone non-shipping probe as brewmdm on macos27; exercise both real default execution-home initializers with native brew, pre-spawn pathname/inode proof, cleanup including an absent parent, controlled real-parent replacement failure, and exact restoration; check only evidence-backed AC1-AC4.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Wave 64 dependency park: the lane-5 installed-host fallback queue could not start because BMA-0045 did not reach Done and lane 2 therefore did not release exclusive use of macos26/macos27. No endpoint mutation or evidence run occurred. Resume after the PATH-shim chain releases both allowlisted lab endpoints; retain exclusive endpoint ownership and execute this task's production-root acceptance criteria.

WAVE 65 DEPENDENCY PARK, 2026-08-24. Lane 2 did not run because BMA-0045 parked at a binding Tests/ ownership conflict. No endpoint mutation or conformance run occurred. Resume only after BMA-0046 completes and releases exclusive use of macos26/macos27.

WAVE 67 PHASE-2 PARK. Lane S did not start because Lane P stopped on macos26 before releasing both lab endpoints; macos27 was deliberately untouched. Resume only after BMA-0046 activation succeeds safely on macos26 and macos27 and Lane P explicitly releases both endpoints, then execute the installed-host acceptance criteria in order.

Wave 70 Phase-2 park: Lane P released both endpoints after successful macos27 commissioning, but the strict BMA-0056 exit-70 reproduction then half-uninstalled macos26 and stopped the chain before this installed-host mutation began. macos26 has since been narrowly recovered to the exact 0.3.38 installed state and macos27 remains healthy, but no Phase-2 criterion was exercised. Resume after BMA-0056 lands and proves its reviewed uninstall/reinstall repair, with exclusive endpoint ownership and the task-specific reversible metadata evidence.

Wave 73 fallback Lane S was not eligible: BMA-0056 did not issue the required written host release because the first macos26 uninstall failed at service-account-removal. No installed-root proof, host mutation, source change, test, review, commit or CI ran for this task. Resume only after BMA-0056 completes the strict macos26-then-macos27 lifecycle and records the written host release.

Wave 78 installed-host queue park — 2026-08-29

The verified 0.3.45 package briefly installed on macos27 and produced a receipt plus a listener proven by sudo lsof -U, but the required BMA-0056 lifecycle did not release the host: two uninstalls failed at service-account-removal and endpoint-log-status-removal, and the controlled reinstall then failed at service-account-removal. No task-specific conformance mutation or evidence capture started, and no acceptance criterion is claimed. Resume only after a separately authorised signed lifecycle-repaired package completes uninstall, loud safe second uninstall and reinstall, and BMA-0056 records the written host release.

The build-infrastructure blocker upstream of this task is diagnosed and tracked as BMA-0073 (three CI deploy keys deleted 2026-08-29). Nothing about this task changes; the dependency chain is BMA-0073 then BMA-0056 then this task.

UNBLOCKED 2026-08-29T19:40Z. BMA-0073 is resolved: the three deleted CI deploy keys were restored and both macos-agent (run 33270555173, all eight jobs) and agent-core (run 33097453133, all five jobs) are green again. The build-infrastructure blocker named in the note above is gone. This task no longer waits on credentials - it waits only on its own dependency chain, and wave 80 commissions it.

Wave 80 Release A installed-host sample found package-homes present 502:702 mode 0700 and empty; tap-homes was absent. Native brew succeeded as the service account. This point-in-time state does not prove default initializer creation, pre-spawn descriptor and inode binding, exercised child cleanup, initially-absent-parent behavior, or pathname-replacement refusal. No AC is checked. Resume with an actual default-initializer run that captures descriptors and inodes before spawn, exercises native brew, verifies cleanup, and tests controlled pathname replacement.

Wave 81 did not run either real default execution-home initializer after the lifecycle prerequisite failed. The installed package still lacks the instrumented initializer and controlled pathname-replacement barrier required by this task. All four criteria remain open; resume with signed installed probe bytes only after restoring a clean uninstall/reinstall lifecycle.

ROOT-THREAD CORRECTION 2026-08-30, verifying wave 81. This task is NOT blocked on the OpenBao broker and does not need a new signed package.

Wave 81 reported that its macos27 lifecycle probe 'stopped' at `stage=service-account-removal error=readbackFailed` and therefore checked no new criterion across BMA-0050 through BMA-0054. That exit is the DOCUMENTED, ACCEPTED behaviour, not a failure. BMA-0056's own wave 80 closing proof records both consecutive uninstalls exiting 70 at exactly that stage, states the group deletion committed despite the bounded readback timeout, and concludes: 'the exit code remains an impatient verification signal, not a permanent lifecycle wedge.' Wave 81 treated a known-benign signal as a hard stop and stalled the whole conformance set behind it.

macos27 currently runs uk.brewmdm.agent.test 0.3.47-wave80.c3e8031-test, which postdates the last service-account readback source change (1aac057, 2026-08-28). The installed bytes are current.

Of the 16 unticked criteria across the five tasks, only BMA-0050 #1 and #3 need a full fresh install/uninstall/reinstall cycle. Every other open criterion is a read-only probe, a reversible test-record round-trip, or a controlled metadata-corruption-and-restore against the ALREADY INSTALLED agent. Do not park these behind BMA-0073 again; exercise them on the installed host and only stop for a failure whose signature is not the one documented above.

Wave 82 criterion disposition on macos27. AC1, AC2 and AC3 remain unproven because the production-default initializer test never reached discovery on the installed host. Pre/post metadata only confirms package-homes remained the same brewmdm:brewmdm 0700 directory and tap-homes remained absent; point-in-time state is not transition proof. AC4 is also unproven and has a source boundary: the scratch replacement case swaps only the child pathname, not the production parent pathname named by the criterion, and source inspection shows the parent is not revalidated immediately before spawn. Do not claim AC4 from that harness; it needs a production parent-path repair and later release proof.

The exact 23db7b5 scratch harness compiled and listed locally, including native brew and cleanup cases. The macos27 run stopped before discovery through the same four proven infrastructure layers: inaccessible inherited working directory, private dependency resolution without credentials, missing SwiftUI macros under Command Line Tools, then missing XCTest and Swift Testing runtime libraries for the transferred bundle. No initializer ran and no execution-home child was created. All temporary source, build, mirror and test-runtime artifacts plus derived service-account SwiftPM caches were removed. The endpoint remained enrolled with its observation listener live. Resume AC1-AC3 with a self-contained installed-host runner; resume AC4 only after repairing and releasing real parent-path revalidation.

Wave 84 Lane A chose the explicit incomplete-boundary option. Source now revalidates each production parent pathname by type, device, inode, owner and 0700 mode immediately before spawn; focused tests prove both tap and package homes reject parent-path replacement. The focused suite passed 10 tests; the pre-existing native Homebrew integration case skipped and is not counted as a pass. The non-shipping probe still names AC1-AC4 as incomplete and no installed-host transition ran, so all four criteria remain open. Resume with the compiled binary on macos27, native brew, cleanup and controlled real-parent replacement/restoration.

Wave 84 contract-bearing revision: b74b01c. This revision revalidates the actual package/tap execution-home parent pathname by type, device, inode, owner, and mode immediately before spawn; the task remains parked on the documented installed-host criteria.

Wave 85 macos27: compiled non-shipping probe ran as brewmdm and passed package-homes and tap-homes. It created two initial-empty 0700 brewmdm-owned children, validated each immediately before spawning native `brew --version`, removed both children, and for each production parent replaced its pathname with a new same-owner/mode directory; pre-spawn validation failed closed, then the original parent was restored with identical device, inode, owner, group and mode. All four ACs are proven.

Wave 85 correction: the prior service probe proved child cleanup only with existing production parents. It did not exercise the AC3 clause where a production parent was initially absent, so AC3 is unchecked. Resume by safely moving an empty production parent aside, running its default initializer, proving child cleanup, restoring the parent byte-for-byte/metadata-exactly, and verifying restoration.

Wave 85 completion of the correction: on macos27, each empty real production parent was moved aside, its default initializer ran while the pathname was absent, and its child was removed at scope exit. The transient empty parent was removed and the original parent restored with matching device, inode, owner, group and mode. AC3 is proven.

Wave 85 final gate. Both default execution-home initializers, existing-parent and initially-absent-parent cleanup, native brew, immediate pre-spawn identity checks, and both controlled parent-path replacements are proven on macos27. just check passed after the final source and test changes; CodeRabbit final m7kni-plan review reported zero findings.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Wave 67: Parked unstarted because the BMA-0046 first-host stop kept both lab endpoints unavailable to Phase 2.

Wave 85 completes all four installed-host execution-home criteria on macos27 with exact restoration.
<!-- SECTION:FINAL_SUMMARY:END -->
