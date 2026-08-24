---
id: BMA-0054
title: Add real-root conformance for installer provenance and endpoint-apply state
status: To Do
assignee: []
created_date: '2026-08-24 10:10'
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
- [ ] #1 On an allowlisted disposable lab endpoint, the unmodified preinstall produces a no-follow /private/var/db/brewmdm-installer directory owned root:wheel with mode 0700.
- [ ] #2 The default install-state, rollback-floor and apply-attempt stores are exercised as root with reversible test records and exact readback.
- [ ] #3 Controlled owner and mode corruption makes every store fail closed without mutation.
- [ ] #4 Metadata and data are restored, temporary fixtures are removed, and non-secret host/run evidence is recorded.
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->
