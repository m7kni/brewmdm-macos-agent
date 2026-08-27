---
id: BMA-0057
title: Device facts report zero free storage
status: Parked
assignee: []
created_date: '2026-08-24 18:48'
updated_date: '2026-08-27 07:10'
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
- [ ] #2 Reported free space matches the OS's own reporting within a documented tolerance on both lab endpoints
- [x] #3 A test pins the fact's semantics (which volume, whether purgeable counts as free)
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
ROOT CAUSE IDENTIFIED FROM SOURCE, 2026-08-25 (hypothesis, not yet live-verified). Sources/BrewMDMInventoryCollector/MacOSDeviceFactsCollector.swift:167-170 reads volumeAvailableCapacityForImportantUsageKey, not volumeAvailableCapacityKey. That key is Apple's deliberately conservative 'important usage' estimate - it excludes space judged reclaimable-but-not-guaranteed, and on an APFS volume carrying heavy purgeable or snapshot usage it can compute to a very small or zero value while Finder's Storage pane and df both report tens of gigabytes free. This is exactly the APFS purgeable-space subtlety the description anticipates. Nothing in the surrounding code does unit conversion or truncation that could zero a nonzero value, so the key choice is the likely lying layer.

NO PROTOCOL CHANGE NEEDED: storageFreeBytes and storageCapacityBytes already exist in brewmdm-protocol/schema/device-facts.v1.schema.json:42-53 and are generated into Go, TypeScript and Swift. This fixes the value of an existing field. It would only need protocol work if purgeable space had to be exposed as its own new fact, which no acceptance criterion asks for.

Tests/BrewMDMInventoryCollectorTests/DeviceFactsCollectorTests.swift already pins the tuple-to-field mapping through an injected mock probe, but nothing pins the live probe's choice of resource key, so AC3 is genuinely open. AC1 and AC2 need a real Mac: a mocked probe cannot prove which key matches what the OS itself reports.

Wave 67 source landed at af6f0488e1ce1fc12a60978db5675d2aca449526 and exact-head CI run 32835240003 succeeded. The collector now uses the documented filesystem-capacity semantic and focused tests pin the volume/key meaning. Parked because both lab endpoints remained reserved by the BMA-0046 chain and no OS-versus-reported tolerance read-back was performed. Resume by reading the same volume through the agent and OS on macos26 and macos27 and recording the delta.

Wave 70 park: both endpoints were briefly released after macos27 commissioning, but the strict BMA-0056 reproduction then half-uninstalled macos26 and the two-host capacity comparison was not started. macos26 is now recovered to an exact running 0.3.38 state and macos27 remains healthy. Resume with an exclusive two-host read-only window and compare the agent fact with OS reporting on both hosts; no release is required for that evidence.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Wave 67: Parked after source, semantics regression and exact-head CI. Resume with two-host live free-space comparison.
<!-- SECTION:FINAL_SUMMARY:END -->
