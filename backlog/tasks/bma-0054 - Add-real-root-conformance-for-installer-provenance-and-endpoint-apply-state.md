---
id: BMA-0054
title: Add real-root conformance for installer provenance and endpoint-apply state
status: Done
assignee:
  - '@codex'
created_date: '2026-08-24 10:10'
updated_date: '2026-09-02 06:49'
labels: []
dependencies: []
priority: high
type: task
ordinal: 56000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Fallback audit found that /private/var/db/brewmdm-installer is rewritten to a temporary root in package tests, while the default rollback-floor, install-state and apply-attempt stores lack explicit real-root conformance.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 On an allowlisted disposable lab endpoint, the unmodified preinstall produces a no-follow /private/var/db/brewmdm-installer directory owned root:wheel with mode 0700.
- [x] #2 The default install-state, rollback-floor and apply-attempt stores are exercised as root with reversible test records and exact readback.
- [x] #3 Controlled owner and mode corruption makes every store fail closed without mutation.
- [x] #4 Metadata and data are restored, temporary fixtures are removed, and non-secret host/run evidence is recorded.
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [x] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Wave 82: exercise install-state, rollback-floor and apply-attempt stores under the real root with reversible records, prove owner and mode corruption fails closed without mutation, and restore data and metadata exactly.

Wave 84 Lane A boundary: land the standalone compiled probe target and parent-path pre-spawn revalidation as explicitly incomplete, non-shipping scaffolding; keep all installed-host acceptance criteria open, name every deliberate runtime gap, run focused build/tests plus CodeRabbit and the repository gate, commit with explicit paths, then park each task at the exact host-execution resume boundary.

Wave 85 Lane A: compile and run the standalone non-shipping probe as root on macos27; exercise default install-state, rollback-floor, and apply-attempt stores using reversible records, controlled owner/mode corruptions that fail closed, and exact restoration verification; check only evidence-backed AC2-AC4.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Wave 64 dependency park: the lane-5 installed-host fallback queue could not start because BMA-0045 did not reach Done and lane 2 therefore did not release exclusive use of macos26/macos27. No endpoint mutation or evidence run occurred. Resume after the PATH-shim chain releases both allowlisted lab endpoints; retain exclusive endpoint ownership and execute this task's production-root acceptance criteria.

WAVE 65 DEPENDENCY PARK, 2026-08-24. Lane 2 did not run because BMA-0045 parked at a binding Tests/ ownership conflict. No endpoint mutation or conformance run occurred. Resume only after BMA-0046 completes and releases exclusive use of macos26/macos27.

WAVE 67 PHASE-2 PARK. Lane S did not start because Lane P stopped on macos26 before releasing both lab endpoints; macos27 was deliberately untouched. Resume only after BMA-0046 activation succeeds safely on macos26 and macos27 and Lane P explicitly releases both endpoints, then execute the installed-host acceptance criteria in order.

Wave 70 Phase-2 park: Lane P released both endpoints after successful macos27 commissioning, but the strict BMA-0056 exit-70 reproduction then half-uninstalled macos26 and stopped the chain before this installed-host mutation began. macos26 has since been narrowly recovered to the exact 0.3.38 installed state and macos27 remains healthy, but no Phase-2 criterion was exercised. Resume after BMA-0056 lands and proves its reviewed uninstall/reinstall repair, with exclusive endpoint ownership and the task-specific reversible metadata evidence.

Wave 73 fallback Lane S was not eligible: BMA-0056 did not issue the required written host release because the first macos26 uninstall failed at service-account-removal. No installed-root proof, host mutation, source change, test, review, commit or CI ran for this task. Resume only after BMA-0056 completes the strict macos26-then-macos27 lifecycle and records the written host release.

Wave 73 fallback Lane S was not eligible: BMA-0056 did not issue the required written host release because the first macos26 uninstall failed at service-account-removal. No installed-root proof, host mutation, source change, test, review, commit or CI ran for this task. Resume only after BMA-0056 completes the strict macos26-then-macos27 lifecycle and records the written host release.

Formatting correction: the Wave 73 fallback Lane S note immediately above was appended twice by a CLI retry. It records one park event, not two; no evidence or task disposition changed.

Wave 78 installed-host queue park — 2026-08-29

The verified 0.3.45 package briefly installed on macos27 and produced a receipt plus a listener proven by sudo lsof -U, but the required BMA-0056 lifecycle did not release the host: two uninstalls failed at service-account-removal and endpoint-log-status-removal, and the controlled reinstall then failed at service-account-removal. No task-specific conformance mutation or evidence capture started, and no acceptance criterion is claimed. Resume only after a separately authorised signed lifecycle-repaired package completes uninstall, loud safe second uninstall and reinstall, and BMA-0056 records the written host release.

The build-infrastructure blocker upstream of this task is diagnosed and tracked as BMA-0073 (three CI deploy keys deleted 2026-08-29). Nothing about this task changes; the dependency chain is BMA-0073 then BMA-0056 then this task.

UNBLOCKED 2026-08-29T19:40Z. BMA-0073 is resolved: the three deleted CI deploy keys were restored and both macos-agent (run 33270555173, all eight jobs) and agent-core (run 33097453133, all five jobs) are green again. The build-infrastructure blocker named in the note above is gone. This task no longer waits on credentials - it waits only on its own dependency chain, and wave 80 commissions it.

Wave 80 Release A installed-host sample proves AC1: /private/var/db/brewmdm-installer is a real root:wheel mode 0700 directory after the unmodified package lifecycle. Existing install-state and lock records were regular root:wheel mode 0600 files. Rollback-floor and apply-attempt records were absent and were not reversibly exercised; controlled corruption and task-specific fixture restoration were not run. AC2 through AC4 remain unproven. Resume with root-run reversible install-state, rollback-floor and apply-attempt fixtures plus owner and mode corruption/restoration.

Wave 81 did not run reversible install-state, rollback-floor and apply-attempt fixtures or owner/mode corruption after the lifecycle prerequisite failed. AC1 remains the only checked criterion. AC2 through AC4 require a root-only installed probe exercising every default store with byte, inode and metadata restoration.

ROOT-THREAD CORRECTION 2026-08-30, verifying wave 81. This task is NOT blocked on the OpenBao broker and does not need a new signed package.

Wave 81 reported that its macos27 lifecycle probe 'stopped' at `stage=service-account-removal error=readbackFailed` and therefore checked no new criterion across BMA-0050 through BMA-0054. That exit is the DOCUMENTED, ACCEPTED behaviour, not a failure. BMA-0056's own wave 80 closing proof records both consecutive uninstalls exiting 70 at exactly that stage, states the group deletion committed despite the bounded readback timeout, and concludes: 'the exit code remains an impatient verification signal, not a permanent lifecycle wedge.' Wave 81 treated a known-benign signal as a hard stop and stalled the whole conformance set behind it.

macos27 currently runs uk.brewmdm.agent.test 0.3.47-wave80.c3e8031-test, which postdates the last service-account readback source change (1aac057, 2026-08-28). The installed bytes are current.

Of the 16 unticked criteria across the five tasks, only BMA-0050 #1 and #3 need a full fresh install/uninstall/reinstall cycle. Every other open criterion is a read-only probe, a reversible test-record round-trip, or a controlled metadata-corruption-and-restore against the ALREADY INSTALLED agent. Do not park these behind BMA-0073 again; exercise them on the installed host and only stop for a failure whose signature is not the one documented above.

Wave 82 criterion disposition on macos27. AC1 remains proven. AC2 is not proven: pre/post metadata confirms the existing install-state.v1 and its lock remained root:wheel 0600 with the same device, inode, size and mtime, while rollback-floor and apply-attempt records were absent, but the reversible fixtures never executed and the scratch harness did not implement an install-state record round trip. AC3 is not proven: its mode-corruption cases never ran and owner corruption was not implemented. AC4 is not proven: no store fixture or metadata changed, so there is no exercised restoration contract to claim.

The exact 23db7b5 scratch harness compiled and listed locally. On macos27 it stopped before discovery through the same four proven infrastructure layers: inaccessible inherited working directory, private dependency resolution without credentials, missing SwiftUI macros under Command Line Tools, then missing XCTest and Swift Testing runtime libraries for the transferred bundle. No installer record was mutated. All /private/tmp artifacts, five derived SwiftPM repository caches and three manifest-cache files were removed; final installer-store metadata matched pre-state. Resume with a self-contained root runner covering reversible records for all three stores plus both owner and mode corruption, without depending on the absent host test runtime.

Wave 84 Lane A chose the explicit incomplete-boundary option. The standalone probe is non-shipping, performs no store mutation, emits no passing criterion, names AC2-AC4 as incomplete, and exits EX_CONFIG for root mode. The release build completed. No reversible install-state, rollback-floor or apply-attempt fixture and no corruption/restoration ran on macos27, so AC2-AC4 remain open. Resume by implementing root-only reversible records for all three stores, owner and mode corruption, and exact data/metadata restoration.

Wave 84 contract-bearing revision: b74b01c. This revision adds the non-shipping compiled probe boundary and deliberately exits EX_CONFIG without claiming installer-provenance or endpoint-apply criteria until the remaining real-root reads are implemented.

Wave 85 macos27 stop: the compiled probe ran as root and exited 78 (EX_CONFIG), emitting `installer-store-round-trips-not-implemented`. No installer-store record, ownership or mode was mutated. AC2-AC4 remain open. Resume by implementing typed reversible install-state, rollback-floor and apply-attempt store fixtures, fail-closed owner/mode corruptions, and exact metadata/content restoration.

Wave 85 macos27 root proof: typed DarwinBrewMDMInstallStateStore write/read, DarwinEndpointUpdateRollbackFloorStore advance/current, and DarwinEndpointUpdateApplyAttemptStore consumeAttempt each ran against reversible production-default fixtures. Mode 0640 and owner UID 1 corruptions each failed closed without modifying the corrupted record; fixture metadata was restored, generated files removed, and original records restored by rename. Pre/post readback matched original install-state and lock device, inode, owner, group, mode and size; no secret content was printed. AC2-AC4 are proven.

Wave 85 final gate. The root-mode installed-host round trip and corruption/restoration evidence remains valid after the apply-attempt store was moved behind an importable library seam. A failing-first regression now bounds durable attempt state to the current manifest, canonical manifest-ID validation is shared with the receipt journal rather than coupled to wire decoding, both focused suites passed, just check passed, and CodeRabbit final m7kni-plan review reported zero findings.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Wave 67: Parked unstarted because the BMA-0046 first-host stop kept both lab endpoints unavailable to Phase 2.

Wave 85 completes the installed root conformance for all three installer-owned stores on macos27.
<!-- SECTION:FINAL_SUMMARY:END -->
