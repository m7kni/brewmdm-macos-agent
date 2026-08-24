---
id: BMA-0049
title: Repair workflow policy checks blocking the artifact action v7 update
status: To Do
assignee: []
created_date: '2026-08-24 09:15'
labels: []
dependencies: []
references:
  - 'https://github.com/m7kni/brewmdm-macos-agent/pull/69'
priority: medium
type: bug
ordinal: 51000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
The artifact action v7 update is blocked by actionlint rejecting the custom macOS runner label and by the restricted release workflow policy. Restore the intended workflow validation without loosening runner or release constraints.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 Workflow lint accepts the configured macOS runner label
- [ ] #2 Restricted release workflow policy passes for pull request 69 or its successor
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->
