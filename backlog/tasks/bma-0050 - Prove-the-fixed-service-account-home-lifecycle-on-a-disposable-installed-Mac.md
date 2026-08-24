---
id: BMA-0050
title: Prove the fixed service-account home lifecycle on a disposable installed Mac
status: To Do
assignee: []
created_date: '2026-08-24 10:10'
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
