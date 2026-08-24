---
id: BMA-0048
title: Restore CI policy validation for the Swift 6.3 image update
status: To Do
assignee: []
created_date: '2026-08-24 09:15'
labels: []
dependencies: []
references:
  - 'https://github.com/m7kni/brewmdm-macos-agent/pull/71'
priority: medium
type: bug
ordinal: 50000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
The Swift 6.3 container update is blocked by a private-dependency CI policy failure. Identify the policy mismatch and preserve the immutable dependency checks while allowing a valid update.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 The private-dependency CI policy passes for pull request 71 or its successor
- [ ] #2 The policy still rejects an intentionally invalid private dependency revision
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->
