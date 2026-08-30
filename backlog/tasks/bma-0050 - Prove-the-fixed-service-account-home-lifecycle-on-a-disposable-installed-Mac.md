---
id: BMA-0050
title: Prove the fixed service-account home lifecycle on a disposable installed Mac
status: Parked
assignee: []
created_date: '2026-08-24 10:10'
updated_date: '2026-08-30 18:05'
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
- [ ] #1 On an allowlisted disposable lab Mac, controlled fresh install, inspect, uninstall and reinstall exercise the default Darwin service-account system.
- [x] #2 /var/db/brewmdm and /private/var/db/brewmdm are proven to name the intended directory with the exact brewmdm uid/gid and mode 0700 after creation.
- [ ] #3 Final pathname/inode readback proves exact removal and absence before reinstall; the endpoint is restored to the installed state.
- [x] #4 The host, package/run identity and retained non-secret evidence are recorded.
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

Wave 80 Release A installed-host sample on macos27 at 2026-08-30T01:12:57Z. Package uk.brewmdm.agent.test version 0.3.47-wave80.c3e8031-test came from exact SHA c3e8031e3ad0c7813cc2089f22bb3f3bed9fa9f2 and successful release run 33284123707. /var/db/brewmdm and /private/var/db/brewmdm resolved to the same inode 1087397, uid 502 gid 702, mode 0700; the hidden service account is uid 502 gid 702, home /var/db/brewmdm, shell /usr/bin/false. The endpoint is enrolled and PID 62660 owns the real command-observation socket. AC2 and AC4 are proven. AC1 and AC3 remain unproven because this lane did not retain the complete fresh-install transition or exact pathname/inode absence across uninstall. Resume with a deliberately instrumented uninstall/reinstall capture of the pre-state, absence state, and recreated inode rather than inferring it from the final host.

Wave 81 instrumented lifecycle attempt on macos27. Pre-state was captured, but supported uninstall failed at stage=service-account-removal with error=readbackFailed before an absence transition could be proven. Recovery reinstalled the exact prior 0.3.47-wave80.c3e8031-test package, re-enrolled as endpoint 575930bb-acd2-4034-af68-9737589ff3a2, restored the service-home inode 1105998 and exact /opt/homebrew metadata digest, and proved the command-observation listener with sudo lsof -U. No new criterion is checked: AC1 and AC3 require a successful uninstall absence transition, not the recovered final state.

ROOT-THREAD CORRECTION 2026-08-30, verifying wave 81. This task is NOT blocked on the OpenBao broker and does not need a new signed package.

Wave 81 reported that its macos27 lifecycle probe 'stopped' at `stage=service-account-removal error=readbackFailed` and therefore checked no new criterion across BMA-0050 through BMA-0054. That exit is the DOCUMENTED, ACCEPTED behaviour, not a failure. BMA-0056's own wave 80 closing proof records both consecutive uninstalls exiting 70 at exactly that stage, states the group deletion committed despite the bounded readback timeout, and concludes: 'the exit code remains an impatient verification signal, not a permanent lifecycle wedge.' Wave 81 treated a known-benign signal as a hard stop and stalled the whole conformance set behind it.

macos27 currently runs uk.brewmdm.agent.test 0.3.47-wave80.c3e8031-test, which postdates the last service-account readback source change (1aac057, 2026-08-28). The installed bytes are current.

Of the 16 unticked criteria across the five tasks, only BMA-0050 #1 and #3 need a full fresh install/uninstall/reinstall cycle. Every other open criterion is a read-only probe, a reversible test-record round-trip, or a controlled metadata-corruption-and-restore against the ALREADY INSTALLED agent. Do not park these behind BMA-0073 again; exercise them on the installed host and only stop for a failure whose signature is not the one documented above.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Wave 67: Parked unstarted because the BMA-0046 first-host stop kept both lab endpoints unavailable to Phase 2.
<!-- SECTION:FINAL_SUMMARY:END -->
