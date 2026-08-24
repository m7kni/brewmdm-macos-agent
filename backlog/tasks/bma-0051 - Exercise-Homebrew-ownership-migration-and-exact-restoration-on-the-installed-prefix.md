---
id: BMA-0051
title: >-
  Exercise Homebrew ownership migration and exact restoration on the installed
  prefix
status: To Do
assignee: []
created_date: '2026-08-24 10:10'
labels: []
dependencies: []
priority: high
type: task
ordinal: 53000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Fallback audit found that the production /opt/homebrew ownership migration is tested through fakes or a /private/tmp prefix, never the real installed prefix. Prove the descriptor and restoration contract on an allowlisted disposable lab Mac.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 Before mutation, record inode, uid, gid and type for /opt/homebrew and representative directory, regular-file and symlink entries without recording content.
- [ ] #2 The default inspect, apply, readback and restore path changes every journalled entry to the intended brewmdm ownership without identity or type drift, then restores every entry exactly.
- [ ] #3 Native brew succeeds after apply and again after restoration.
- [ ] #4 The prefix is left fully restored and the host/run evidence is retained.
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->
