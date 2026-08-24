---
id: BMA-0050
title: Prove the fixed service-account home lifecycle on a disposable installed Mac
status: Parked
assignee: []
created_date: '2026-08-24 10:10'
updated_date: '2026-08-24 16:32'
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
- [ ] #2 /var/db/brewmdm and /private/var/db/brewmdm are proven to name the intended directory with the exact brewmdm uid/gid and mode 0700 after creation.
- [ ] #3 Final pathname/inode readback proves exact removal and absence before reinstall; the endpoint is restored to the installed state.
- [ ] #4 The host, package/run identity and retained non-secret evidence are recorded.
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Wave 64 dependency park: the lane-5 installed-host fallback queue could not start because BMA-0045 did not reach Done and lane 2 therefore did not release exclusive use of macos26/macos27. No endpoint mutation or evidence run occurred. Resume after the PATH-shim chain releases both allowlisted lab endpoints; retain exclusive endpoint ownership and execute this task's production-root acceptance criteria.

WAVE 65 DEPENDENCY PARK, 2026-08-24. Lane 2 did not run because BMA-0045 parked at a binding Tests/ ownership conflict. No endpoint mutation or conformance run occurred. Resume only after BMA-0046 completes and releases exclusive use of macos26/macos27.
<!-- SECTION:NOTES:END -->
