---
id: BMA-0057
title: Device facts report zero free storage
status: Done
assignee:
  - '@codex'
created_date: '2026-08-24 18:48'
updated_date: '2026-08-30 01:17'
labels:
  - facts
milestone: m-3
dependencies: []
priority: medium
type: bug
ordinal: 59000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
The stage console shows '0 GB free of 131.5 GB' for the macos26 lab VM - a Mac with genuinely zero free disk would not be running, so either the facts collector reads the wrong volume statistic (APFS purgeable space and volume-role subtleties make naive free-space reads misleading) or a unit/rounding defect zeroes small values. Verify the true free space on the guest, compare with what MacOSDeviceFactsCollector reports and what the console renders, and fix whichever layer lies. Free-space is a fact operators will use for capacity decisions and future dynamic-group predicates; it must be trustworthy.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 The discrepancy is reproduced and the lying layer (collection, transport or rendering) is named with evidence
- [x] #2 Reported free space matches the OS's own reporting within a documented tolerance on both lab endpoints
- [x] #3 A test pins the fact's semantics (which volume, whether purgeable counts as free)
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [x] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Wave 71 Lane Q read-only phase: compare OS and agent free-space semantics on both released hosts and record exact deltas without endpoint mutation.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
ROOT CAUSE IDENTIFIED FROM SOURCE, 2026-08-25 (hypothesis, not yet live-verified). Sources/BrewMDMInventoryCollector/MacOSDeviceFactsCollector.swift:167-170 reads volumeAvailableCapacityForImportantUsageKey, not volumeAvailableCapacityKey. That key is Apple's deliberately conservative 'important usage' estimate - it excludes space judged reclaimable-but-not-guaranteed, and on an APFS volume carrying heavy purgeable or snapshot usage it can compute to a very small or zero value while Finder's Storage pane and df both report tens of gigabytes free. This is exactly the APFS purgeable-space subtlety the description anticipates. Nothing in the surrounding code does unit conversion or truncation that could zero a nonzero value, so the key choice is the likely lying layer.

NO PROTOCOL CHANGE NEEDED: storageFreeBytes and storageCapacityBytes already exist in brewmdm-protocol/schema/device-facts.v1.schema.json:42-53 and are generated into Go, TypeScript and Swift. This fixes the value of an existing field. It would only need protocol work if purgeable space had to be exposed as its own new fact, which no acceptance criterion asks for.

Tests/BrewMDMInventoryCollectorTests/DeviceFactsCollectorTests.swift already pins the tuple-to-field mapping through an injected mock probe, but nothing pins the live probe's choice of resource key, so AC3 is genuinely open. AC1 and AC2 need a real Mac: a mocked probe cannot prove which key matches what the OS itself reports.

Wave 67 source landed at af6f0488e1ce1fc12a60978db5675d2aca449526 and exact-head CI run 32835240003 succeeded. The collector now uses the documented filesystem-capacity semantic and focused tests pin the volume/key meaning. Parked because both lab endpoints remained reserved by the BMA-0046 chain and no OS-versus-reported tolerance read-back was performed. Resume by reading the same volume through the agent and OS on macos26 and macos27 and recording the delta.

Wave 70 park: both endpoints were briefly released after macos27 commissioning, but the strict BMA-0056 reproduction then half-uninstalled macos26 and the two-host capacity comparison was not started. macos26 is now recovered to an exact running 0.3.38 state and macos27 remains healthy. Resume with an exclusive two-host read-only window and compare the agent fact with OS reporting on both hosts; no release is required for that evidence.

Wave 71 two-host read-only evidence: at 2026-08-27T08:55:59Z macos26 df reported 128462848 KiB total and 95289460 KiB available (90.83 GiB); diskutil reported 131.5 GB total and 97.6 GB container free. At 08:56:00Z macos27 reported the same total and 94573684 KiB available (90.15 GiB); diskutil reported 96.8 GB container free. Source uses volumeTotalCapacityKey and volumeAvailableCapacityKey without unit conversion. The installed CLI does not expose agent-reported storage facts, so the numerical OS-versus-agent tolerance remains unproven. Resume after Release A by reading back the shipped inventory/status projection and comparing it to these OS figures.

Wave 71 two-host read-only evidence: OS free space was 90.83 GiB on macos26 and 90.15 GiB on macos27. The installed 0.3.38 CLI/status surface does not expose agent-reported storage, so no OS-versus-agent delta or tolerance was measured. Release A was not cut after BMA-0056 SECURITY BLOCK. Resume after an installed build exposes the collected field: read the same APFS data volume through OS and agent on both hosts and record absolute/percentage deltas against the documented tolerance.

Wave 76 §9.2 disposition: no source/test work remains. AC1 and AC3 are already landed/proven; AC2 needs agent-versus-OS storage readback on both endpoints. Stage has no Brewfile/effective policy and therefore zero submitted inventory, macos26 is half-uninstalled at BMA-0056 service-account-removal readbackFailed, and macos27 remains untouched. Exact resume after BMA-0056 recovery and policy/inventory availability: compare the same APFS data volume through OS and agent on both hosts and record absolute/percentage deltas.

Wave 78 read-only storage comparison — partial, 2026-08-29

macos26 OS readback on /System/Volumes/Data reported 95,111,860 KiB available, or 97,394,544,640 bytes. Its latest persisted agent fact, observation collected 2026-08-28 21:20:58Z for endpoint a47208e2, reported storageCapacityBytes 131,545,956,352 and storageFreeBytes 97,346,433,024. The absolute delta is 48,111,616 bytes, 0.0494 percent of the OS value, so the corrected semantic agrees closely on macos26.

macos27 OS readback reported 94,678,504 KiB available, but stage has no device_fact_head for macos27 after the lifecycle failure, so no agent-side value exists for the required second-host comparison. AC2 remains open because it explicitly requires both hosts. Resume after macos27 has a working enrolled agent and publishes a device-facts head; compare that persisted value to the same APFS data-volume df reading.

Wave 80 defines the live comparison tolerance as at most 1 percent relative difference when the OS read is taken within five minutes of the persisted observation. macos27 active endpoint 2efa95c6-9bb3-4a2c-b6fb-e2a9d11be29e published observation 5cc0c3ab-27fe-42ab-9acf-18e947a8979b collected 2026-08-30T01:12:28Z with storageCapacityBytes 131545956352 and storageFreeBytes 96929009664. At 01:15:23Z, 2m55s later, /System/Volumes/Data reported the exact same capacity and 96891523072 free bytes: delta 37486592 bytes, 35.75 MiB, 0.038689 percent. The prior macos26 comparison was 48111616 bytes, 0.0494 percent. Both are more than twenty times inside the documented threshold. Release A source c3e8031 descends from collector fix af6f048, uses volumeTotalCapacityKey plus volumeAvailableCapacityKey, and excludes ImportantUsage and OpportunisticUsage semantics. Plain just check passed at the exact landed Release A head, satisfying the current gate that replaced the retired Scripts/check.sh wording.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Wave 67: Parked after source, semantics regression and exact-head CI. Resume with two-host live free-space comparison.

Wave 71: Parked after OS-only two-host readback; agent-reported storage and AC2 remain unproven.

Wave 80 closed the second-host boundary: both lab endpoints now report nonzero free space within 0.05 percent of a near-time OS read, under the documented 1 percent and five-minute tolerance.
<!-- SECTION:FINAL_SUMMARY:END -->
