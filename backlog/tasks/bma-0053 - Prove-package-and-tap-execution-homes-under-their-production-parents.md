---
id: BMA-0053
title: Prove package and tap execution homes under their production parents
status: Parked
assignee: []
created_date: '2026-08-24 10:10'
updated_date: '2026-08-30 14:03'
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
- [ ] #1 As the actual brewmdm account, both default initializers prove exact parent and child ownership, mode and initial emptiness under /private/var/db/brewmdm.
- [ ] #2 Immediate pre-spawn pathname/inode readback succeeds and native brew works while each execution home is active.
- [ ] #3 Each child is removed after use, including when the production parent was initially absent.
- [ ] #4 A controlled real-parent pathname replacement fails closed; all state is restored and cleaned afterward.
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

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
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Wave 67: Parked unstarted because the BMA-0046 first-host stop kept both lab endpoints unavailable to Phase 2.
<!-- SECTION:FINAL_SUMMARY:END -->
