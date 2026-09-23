---
id: BMA-0086
title: Prevent service-UID lock-name pre-creation denial of service
status: To Do
assignee: []
created_date: '2026-09-23 11:00'
updated_date: '2026-09-23 11:00'
labels: []
dependencies: []
type: task
ordinal: 93000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
EP r4.2 residual: a service UID may pre-create a lock name and deny endpoint custody progress.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 Lock acquisition withstands attacker pre-creation without trusting the reused inode.
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 just check
- [ ] #2 just --fmt --check
<!-- DOD:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
EP r4.2 residual, wave141 D141-2.
<!-- SECTION:NOTES:END -->
