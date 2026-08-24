---
id: BMA-0053
title: Prove package and tap execution homes under their production parents
status: To Do
assignee: []
created_date: '2026-08-24 10:10'
labels: []
dependencies: []
priority: high
type: task
ordinal: 55000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Fallback audit found that package and tap execution-home checks use fixed production parents but every permission, swap and cleanup test injects a temporary parent. Exercise the default initializers under the real service identity.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 As the actual brewmdm account, both default initializers prove exact parent and child ownership, mode and initial emptiness under /private/var/db/brewmdm.
- [ ] #2 Immediate pre-spawn pathname/inode readback succeeds and native brew works while each execution home is active.
- [ ] #3 Each child is removed after use, including when the production parent was initially absent.
- [ ] #4 A controlled real-parent pathname replacement fails closed; all state is restored and cleaned afterward.
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->
