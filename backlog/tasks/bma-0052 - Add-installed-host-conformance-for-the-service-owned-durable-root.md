---
id: BMA-0052
title: Add installed-host conformance for the service-owned durable root
status: Parked
assignee:
  - '@codex'
created_date: '2026-08-24 10:10'
updated_date: '2026-09-02 06:49'
labels: []
dependencies: []
priority: high
type: task
ordinal: 54000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Fallback audit found that production-default durable stores under /private/var/db/brewmdm have permission and ownership coverage only under injected temporary roots. Add installed-host conformance without reading or exposing stored secret values.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 Under the actual launchd service identity, the real durable root is proven no-follow, brewmdm:brewmdm and mode 0700.
- [ ] #2 Every production-default durable store is exercised with a non-destructive read-only probe or controlled reversible fixture, and existing managed records/locks are proven regular with expected ownership and modes.
- [x] #3 The conformance probe cannot accept a temporary-root override.
- [ ] #4 Controlled metadata corruption on a disposable allowlisted host proves fail-closed behavior, then restores metadata and records non-secret evidence.
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Wave 82: exercise every production-default durable store with read-only or reversible fixtures, prove the probe rejects root overrides, corrupt metadata under control, verify fail-closed behavior, and restore exactly.

Wave 84 Lane A boundary: land the standalone compiled probe target and parent-path pre-spawn revalidation as explicitly incomplete, non-shipping scaffolding; keep all installed-host acceptance criteria open, name every deliberate runtime gap, run focused build/tests plus CodeRabbit and the repository gate, commit with explicit paths, then park each task at the exact host-execution resume boundary.

Wave 85 Lane A: enumerate every production-default /private/var/db/brewmdm durable store from source; compile a standalone non-shipping probe that rejects arguments; run it as brewmdm on macos27 with read-only inspection or reversible fixtures, controlled metadata corruption, and exact restoration verification; check only evidence-backed AC2-AC4.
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

Wave 80 Release A installed-host sample proves AC1: /private/var/db/brewmdm is a real directory, not a symlink, owned 502:702 mode 0700, matching the running daemon identity. Existing top-level managed records and locks sampled as regular 502:702 mode 0600 files, but absence of other stores is not exercise proof. AC2 through AC4 remain unproven because the installed conformance probe and controlled corruption were not run. Resume with the production-root conformance probe plus reversible ownership and mode corruption with exact restoration.

Wave 81 did not run the production-default durable-store probe or controlled metadata corruption after the lifecycle prerequisite failed. Existing point-in-time metadata was not promoted into transition proof. AC1 remains the only checked criterion; AC2 through AC4 remain open pending a signed installed probe that invokes every default store, rejects root overrides and restores reversible corruption.

ROOT-THREAD CORRECTION 2026-08-30, verifying wave 81. This task is NOT blocked on the OpenBao broker and does not need a new signed package.

Wave 81 reported that its macos27 lifecycle probe 'stopped' at `stage=service-account-removal error=readbackFailed` and therefore checked no new criterion across BMA-0050 through BMA-0054. That exit is the DOCUMENTED, ACCEPTED behaviour, not a failure. BMA-0056's own wave 80 closing proof records both consecutive uninstalls exiting 70 at exactly that stage, states the group deletion committed despite the bounded readback timeout, and concludes: 'the exit code remains an impatient verification signal, not a permanent lifecycle wedge.' Wave 81 treated a known-benign signal as a hard stop and stalled the whole conformance set behind it.

macos27 currently runs uk.brewmdm.agent.test 0.3.47-wave80.c3e8031-test, which postdates the last service-account readback source change (1aac057, 2026-08-28). The installed bytes are current.

Of the 16 unticked criteria across the five tasks, only BMA-0050 #1 and #3 need a full fresh install/uninstall/reinstall cycle. Every other open criterion is a read-only probe, a reversible test-record round-trip, or a controlled metadata-corruption-and-restore against the ALREADY INSTALLED agent. Do not park these behind BMA-0073 again; exercise them on the installed host and only stop for a failure whose signature is not the one documented above.

Wave 82 criterion disposition on macos27. AC1 remains proven. AC2 is not proven: metadata-only readback found endpoint-log-stream.v1.json as a regular brewmdm:brewmdm 0600 file, while enrollment-binding.v2, endpoint-update-stage-v1.json, endpoint-update-stage-v1.pkg and endpoint-update-apply-failure-v1.json were absent; absence was not treated as exercise evidence, and the scratch harness enumerated only these five names rather than every production-default store. AC3 is not proven because the incomplete probe could not be executed on-host. AC4 is not proven because no controlled corruption ran.

The exact 23db7b5 scratch harness compiled and listed locally. On macos27, execution stopped before test discovery at four independently observed test-infrastructure boundaries: inaccessible inherited working directory, private dependency resolution without credentials, missing SwiftUI macro support under Command Line Tools, and then missing XCTest plus Swift Testing runtime libraries when the matching local bundle was transferred. Supplying source mirrors and test-only frameworks advanced the loader but did not produce a test execution. No durable-root record was mutated. All created /private/tmp trees, five derived SwiftPM repository caches and three manifest-cache files were removed; the endpoint remained enrolled and the observation socket listener remained owned by brewmdmd PID 15631. Resume with a self-contained signed or standalone conformance runner that enumerates every production store, does not link the unavailable test runtime, rejects root overrides and performs reversible metadata corruption.

Wave 84 Lane A chose the explicit incomplete-boundary option. The standalone probe is a non-shipping development product, accepts no arguments or root override, performs no host inspection or mutation, emits no passing criterion, names AC2-AC4 as incomplete, and exits EX_CONFIG for root/brewmdm modes. The release build completed. No installed-host run occurred, so AC2-AC4 remain open. Resume by implementing every production-default store exercise plus controlled corruption and exact restoration, then run the compiled binary on macos27.

Wave 84 contract-bearing revision: b74b01c. This revision adds the non-shipping compiled probe boundary and deliberately exits EX_CONFIG without claiming a host criterion until the remaining real-root readback is implemented.

Wave 85 macos27: compiled non-shipping probe ran as brewmdm. Its no-argument service run exercised package-homes and tap-homes; each created and removed one child, performed native brew --version with a traversable /private/tmp cwd, and performed one real-parent pathname replacement that failed closed then restored the original device, inode, owner, group and mode. Argument attempt `--root /private/tmp/not-allowed` exited 64. AC3 is proven. AC2 and AC4 remain open: no complete durable-store enumeration/exercise or metadata-corruption fixture ran.

Wave 85 root-store completion did not satisfy this task: it covered only installer-root stores for BMA-0054. Source inventory still contains additional production-default service-owned durable stores, and no complete per-store read-only exercise or controlled service-store metadata corruption ran. AC2 and AC4 remain open; no pass is claimed.

Wave 85 service-store inventory expansion: the standalone probe now performs no-content, no-follow descriptor and fstat checks for 35 source-defined /private/var/db/brewmdm records, locks, and execution-home directories. On macos27 as brewmdm, every present inventory item was regular/directory with expected brewmdm ownership and mode; absent items were emitted as absent, not counted as acceptance evidence. The temporary /private/tmp probe binary was removed and package/tap parent metadata read back unchanged. This is an inventory/metadata step only: AC2 remains open until every store has a typed read-only exercise or controlled reversible fixture, and AC4 remains open until a service-store metadata corruption proves its typed fail-closed path and exact restoration.

Wave 85 final lane disposition. AC3 is proven, but AC2 and AC4 remain unproven. The 35-artifact service-root pass established safe metadata only for present items and reported every absent item as absent; it did not exercise every typed store, and no service-store metadata corruption invoked each typed fail-closed path. Resume with an explicit production-default store-to-probe map, reversible fixtures for absent stores, and exact restoration of a controlled service-store corruption. The repository full gate passed after the source changes.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Wave 67: Parked unstarted because the BMA-0046 first-host stop kept both lab endpoints unavailable to Phase 2.
<!-- SECTION:FINAL_SUMMARY:END -->
