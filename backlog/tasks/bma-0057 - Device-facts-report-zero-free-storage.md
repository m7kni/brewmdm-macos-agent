---
id: BMA-0057
title: Device facts report zero free storage
status: To Do
assignee: []
created_date: '2026-08-24 18:48'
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
- [ ] #1 The discrepancy is reproduced and the lying layer (collection, transport or rendering) is named with evidence
- [ ] #2 Reported free space matches the OS's own reporting within a documented tolerance on both lab endpoints
- [ ] #3 A test pins the fact's semantics (which volume, whether purgeable counts as free)
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->
