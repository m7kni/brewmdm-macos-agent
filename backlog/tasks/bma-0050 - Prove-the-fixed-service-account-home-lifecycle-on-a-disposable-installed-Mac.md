---
id: BMA-0050
title: Prove the fixed service-account home lifecycle on a disposable installed Mac
status: Done
assignee:
  - '@codex'
created_date: '2026-08-24 10:10'
updated_date: '2026-09-01 21:58'
labels: []
dependencies: []
priority: high
type: task
ordinal: 52000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Fallback audit found that the production /var/db/brewmdm service-home lifecycle is permission-checked in source but covered only through an injected fabricated parent. Add real production-root proof without weakening descriptor-relative or no-follow handling.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 On an allowlisted disposable lab Mac, controlled fresh install, inspect, uninstall and reinstall exercise the default Darwin service-account system.
- [x] #2 /var/db/brewmdm and /private/var/db/brewmdm are proven to name the intended directory with the exact brewmdm uid/gid and mode 0700 after creation.
- [x] #3 Final pathname/inode readback proves exact removal and absence before reinstall; the endpoint is restored to the installed state.
- [x] #4 The host, package/run identity and retained non-secret evidence are recorded.
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Wave 82: leave AC1 out of scope under the operator release deferral; execute the installed-host lifecycle evidence needed for AC3 only if the already-installed package can prove the absence boundary, then restore macos27 exactly.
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

Wave 80 Release A installed-host sample on macos27 at 2026-08-30T01:12:57Z. Package uk.brewmdm.agent.test version 0.3.47-wave80.c3e8031-test came from exact SHA c3e8031e3ad0c7813cc2089f22bb3f3bed9fa9f2 and successful release run 33284123707. /var/db/brewmdm and /private/var/db/brewmdm resolved to the same inode 1087397, uid 502 gid 702, mode 0700; the hidden service account is uid 502 gid 702, home /var/db/brewmdm, shell /usr/bin/false. The endpoint is enrolled and PID 62660 owns the real command-observation socket. AC2 and AC4 are proven. AC1 and AC3 remain unproven because this lane did not retain the complete fresh-install transition or exact pathname/inode absence across uninstall. Resume with a deliberately instrumented uninstall/reinstall capture of the pre-state, absence state, and recreated inode rather than inferring it from the final host.

Wave 81 instrumented lifecycle attempt on macos27. Pre-state was captured, but supported uninstall failed at stage=service-account-removal with error=readbackFailed before an absence transition could be proven. Recovery reinstalled the exact prior 0.3.47-wave80.c3e8031-test package, re-enrolled as endpoint 575930bb-acd2-4034-af68-9737589ff3a2, restored the service-home inode 1105998 and exact /opt/homebrew metadata digest, and proved the command-observation listener with sudo lsof -U. No new criterion is checked: AC1 and AC3 require a successful uninstall absence transition, not the recovered final state.

ROOT-THREAD CORRECTION 2026-08-30, verifying wave 81. This task is NOT blocked on the OpenBao broker and does not need a new signed package.

Wave 81 reported that its macos27 lifecycle probe 'stopped' at `stage=service-account-removal error=readbackFailed` and therefore checked no new criterion across BMA-0050 through BMA-0054. That exit is the DOCUMENTED, ACCEPTED behaviour, not a failure. BMA-0056's own wave 80 closing proof records both consecutive uninstalls exiting 70 at exactly that stage, states the group deletion committed despite the bounded readback timeout, and concludes: 'the exit code remains an impatient verification signal, not a permanent lifecycle wedge.' Wave 81 treated a known-benign signal as a hard stop and stalled the whole conformance set behind it.

macos27 currently runs uk.brewmdm.agent.test 0.3.47-wave80.c3e8031-test, which postdates the last service-account readback source change (1aac057, 2026-08-28). The installed bytes are current.

Of the 16 unticked criteria across the five tasks, only BMA-0050 #1 and #3 need a full fresh install/uninstall/reinstall cycle. Every other open criterion is a read-only probe, a reversible test-record round-trip, or a controlled metadata-corruption-and-restore against the ALREADY INSTALLED agent. Do not park these behind BMA-0073 again; exercise them on the installed host and only stop for a failure whose signature is not the one documented above.

Wave 82 installed-host AC3 proof on macos27, 2026-08-30T19:24:14Z onward. The retained signed and notarised package /private/tmp/BrewMDM-0.3.47-wave80.c3e8031-test.pkg freshly hashed to bece5fe657d6213b96294a6490258d08edf16e27b2b29053170fd8c7cef6d907, matching the Wave 80 sidecar-derived contract. Pre-state /var/db/brewmdm and /private/var/db/brewmdm were the same device/inode 16777233/1105998, uid 502 gid 702 mode 0700. Supported uninstall pass 1 exited 70 at the documented convergent service-account-removal/readbackFailed boundary with the user absent and group present; pass 2 returned the same documented boundary with both absent; pass 3 exited 0. Both service-home pathnames were then proven neither present nor symlinks and both account and group readbacks were absent. Reinstall succeeded from the exact retained package and recreated both pathnames as the same new device/inode 16777233/1118100, uid 502 gid 702 mode 0700. The stale active macos27 row 575930bb-acd2-4034-af68-9737589ff3a2 was retired alone after the first approved claim reached the documented active-name-conflict state; a new proof-verified claim was approved. Final brewmdm status is enrolled, every doctor check passes, and sudo lsof -U proves brewmdmd PID 15631 owns command-observation.v1.sock. AC3 is proven. AC1 remains deliberately out of Wave 82 scope under the binding release deferral.

Wave 82 criterion disposition: AC1 is deliberately out of scope under the binding release and OpenBao deferral; AC2 and AC4 remain proven from the retained package/host identity evidence; AC3 is newly proven by the complete absence-before-reinstall lifecycle recorded above. The task is parked only on AC1 and no fresh signed package or production release was attempted.

Wave 84 installed-host completion on macos27, against signed package source ef5e8c3cb416d2ab3b5c0c2f570770c5723549b0 and release run 33531769574. The exact package BrewMDM-0.3.49-wave83.ef5e8c3-test.pkg passed its own SHA-256 sidecar, Developer ID signature, Apple notarisation, Gatekeeper install assessment and staple validation locally and on-host. Upgrade from 0.3.47 exited 0 and reported receipt 0.3.49. Pre-uninstall service home was device/inode 16777233/1118100, uid/gid 502:702, mode 0700. Supported uninstall pass 1 and pass 2 each returned the already-documented convergent boundary exit 70 at stage=service-account-removal error=readbackFailed; after pass 1 the user and both home pathnames were absent while the group remained, and after pass 2 both user and group were absent. Pass 3 exited 0. The absence boundary proved user/group absent, both /var/db/brewmdm pathnames absent and not symlinks, all four root services absent, no command-observation socket listener or pathname, and zero /opt/homebrew entries owned by uid 502. Reinstall of the same package exited 0 on the first attempt and recreated the home at new inode 1236368 with exact 502:702 mode 0700, restored all four services, re-enrolled one new active endpoint 0e917ccf-d09d-457a-bc67-c0931938929e, passed every doctor check and restored the Unix listener under brewmdmd. AC1 is proven; AC2-AC4 were already proven.

Honest residual: the supported uninstaller does not invoke pkgutil --forget, so the uk.brewmdm.agent.test package-database receipt remained visible at the file/account absence boundary even though the next same-package install proceeded normally and refreshed it. Receipt deletion is not an acceptance criterion on BMA-0050 and was not claimed. If complete package-receipt removal is desired, that is a separate product/lifecycle decision; no unsupported manual pkgutil mutation was used.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Wave 67: Parked unstarted because the BMA-0046 first-host stop kept both lab endpoints unavailable to Phase 2.
<!-- SECTION:FINAL_SUMMARY:END -->
