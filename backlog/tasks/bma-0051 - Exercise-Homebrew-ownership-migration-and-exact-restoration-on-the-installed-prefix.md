---
id: BMA-0051
title: >-
  Exercise Homebrew ownership migration and exact restoration on the installed
  prefix
status: Done
assignee:
  - '@codex'
created_date: '2026-08-24 10:10'
updated_date: '2026-08-30 19:33'
labels: []
dependencies: []
priority: high
type: task
ordinal: 53000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Fallback audit found that the production /opt/homebrew ownership migration is tested through fakes or a /private/tmp prefix, never the real installed prefix. Prove the descriptor and restoration contract on an allowlisted disposable lab Mac.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 Before mutation, record inode, uid, gid and type for /opt/homebrew and representative directory, regular-file and symlink entries without recording content.
- [x] #2 The default inspect, apply, readback and restore path changes every journalled entry to the intended brewmdm ownership without identity or type drift, then restores every entry exactly.
- [x] #3 Native brew succeeds after apply and again after restoration.
- [x] #4 The prefix is left fully restored and the host/run evidence is retained.
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Wave 82: snapshot production-prefix identities, run the default inspect/apply/readback/restore path on macos27, prove native brew after apply and restore, and verify exact final restoration.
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

Wave 80 Release A installed-host sample found /opt/homebrew inode 168171 owned 502:702; bin/brew and Library retained type and ownership, representative /opt/homebrew/bin/hello remained a symlink, and native /opt/homebrew/bin/brew --version succeeded as the brewmdm account from its service home with Homebrew 6.0.17. This is current applied-state evidence only. No task-specific pre-mutation snapshot, every-entry journal comparison, or post-restoration invocation was retained, so no AC is checked. Resume with a controlled reversible ownership journal run capturing before, apply and restore identities plus native brew execution at both points.

Wave 81 did not begin the ownership-migration transition because the prerequisite lifecycle uninstall stopped at service-account-removal/readbackFailed. The pre-state and final /opt/homebrew metadata digest matched exactly after recovery, but that is restoration evidence only, not inspect/apply/readback/restore proof. All four criteria remain open. Resume only after the uninstall readback failure is repaired, then run the full ATTR_VOL_UUID plus inode journal and native brew checks on both sides.

ROOT-THREAD CORRECTION 2026-08-30, verifying wave 81. This task is NOT blocked on the OpenBao broker and does not need a new signed package.

Wave 81 reported that its macos27 lifecycle probe 'stopped' at `stage=service-account-removal error=readbackFailed` and therefore checked no new criterion across BMA-0050 through BMA-0054. That exit is the DOCUMENTED, ACCEPTED behaviour, not a failure. BMA-0056's own wave 80 closing proof records both consecutive uninstalls exiting 70 at exactly that stage, states the group deletion committed despite the bounded readback timeout, and concludes: 'the exit code remains an impatient verification signal, not a permanent lifecycle wedge.' Wave 81 treated a known-benign signal as a hard stop and stalled the whole conformance set behind it.

macos27 currently runs uk.brewmdm.agent.test 0.3.47-wave80.c3e8031-test, which postdates the last service-account readback source change (1aac057, 2026-08-28). The installed bytes are current.

Of the 16 unticked criteria across the five tasks, only BMA-0050 #1 and #3 need a full fresh install/uninstall/reinstall cycle. Every other open criterion is a read-only probe, a reversible test-record round-trip, or a controlled metadata-corruption-and-restore against the ALREADY INSTALLED agent. Do not park these behind BMA-0073 again; exercise them on the installed host and only stop for a failure whose signature is not the one documented above.

Wave 82 complete installed-prefix transition on macos27, package 0.3.47-wave80.c3e8031-test. Before mutation, /opt/homebrew, Library, bin/brew and symlink bin/hello were recorded by device/inode/type/uid/gid/mode without content; representative applied-state ownership was 502:702 and the full sorted non-content metadata manifest digest was 4e8ffd086b6028ae91e8bab3b1b80d9234657ebd3fa63f7d908a3ab9bdb4e461. The supported uninstall ran the default journal restore path: representative entries retained device, inode and type while returning to 501:80, and the full restored-state digest changed to 9fc288a39ef38f4e3822856dd85f6a9c05b5982f0d272d1f73c4badcd2c4a030. Native Homebrew 6.0.17 succeeded as the console owner from a root-created empty disposable HOME, which was removed. Reinstall ran the default inspect/apply/readback path; native Homebrew 6.0.17 succeeded as brewmdm from /var/db/brewmdm, and the final complete metadata digest returned exactly to 4e8ffd086b6028ae91e8bab3b1b80d9234657ebd3fa63f7d908a3ab9bdb4e461. Final package receipt, enrolled status, all doctor checks and the brewmdmd-owned observation listener prove restoration. AC1-AC4 are proven.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Wave 67: Parked unstarted because the BMA-0046 first-host stop kept both lab endpoints unavailable to Phase 2.

Wave 82 proved the complete production-prefix inspect, ownership apply, readback, exact restoration and native Homebrew contract on macos27; all four acceptance criteria are complete.
<!-- SECTION:FINAL_SUMMARY:END -->
