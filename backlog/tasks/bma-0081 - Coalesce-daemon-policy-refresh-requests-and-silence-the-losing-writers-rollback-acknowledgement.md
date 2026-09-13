---
id: BMA-0081
title: >-
  Coalesce daemon policy-refresh requests and silence the losing writer's
  rollback acknowledgement
status: To Do
assignee: []
created_date: '2026-09-12 19:15'
updated_date: '2026-09-13 08:40'
labels:
  - daemon
  - containment
dependencies: []
priority: low
ordinal: 88000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Follow-ups from the independent SECURITY review of BMC-0200's daemon policy-refresh route (control-plane codex/wave109-lane-d-security.md, findings S3 and S4), both minor and outside that lane's bounded scope. S3: the daemon listener spawns one unstructured Task per policy-refresh request (Sources/BrewMDMXPC/DaemonPolicyRefreshXPC.swift around the handler), so overlapping containment invocations each drive a full network refresh plus two journal flushes; the session mint is coalesced behind the custodian leader but the refresh is not. Add a coalescing gate so concurrent requests share one in-flight refresh, and a small cap. S4: when the executor's direct-mint fallback races the daemon's late refresh, the losing writer's PolicyTrustManager.accept assesses rollback and PolicyRefreshClient (Sources/BrewMDMReportingTransport/PolicyRefreshClient.swift around :118-125) sends a spurious refused/rollback acknowledgement to the control plane for a policy that was never rolled back. Distinguish an older-duplicate from a genuine rollback before acknowledging. Neither changes a protocol bound or a *-limits.v1.json value.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 Concurrent policy-refresh requests inside one refresh's lifetime share a single network refresh, proven by a red-first test with overlapping fake requests
- [ ] #2 A losing writer whose policy is older than the store's current policy sends no rollback acknowledgement, proven by a red-first test
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 just check
- [ ] #2 just --fmt --check
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Wave 110 (main, 2026-09-13): Lane C, fixture-proven with SECURITY review; no release this wave. No protocol bound, no *-limits value and no new policy-refresh outcome case.
<!-- SECTION:PLAN:END -->
