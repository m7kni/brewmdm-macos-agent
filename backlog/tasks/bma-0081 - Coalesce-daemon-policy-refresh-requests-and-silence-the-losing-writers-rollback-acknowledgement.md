---
id: BMA-0081
title: >-
  Coalesce daemon policy-refresh requests and silence the losing writer's
  rollback acknowledgement
status: Done
assignee:
  - '@codex'
created_date: '2026-09-12 19:15'
updated_date: '2026-09-13 10:27'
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
- [x] #1 Concurrent policy-refresh requests inside one refresh's lifetime share a single network refresh, proven by a red-first test with overlapping fake requests
- [x] #2 A losing writer whose policy is older than the store's current policy sends no rollback acknowledgement, proven by a red-first test
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [x] #1 just check
- [x] #2 just --fmt --check
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Wave 110 (main, 2026-09-13): Lane C, fixture-proven with SECURITY review; no release this wave. No protocol bound, no *-limits value and no new policy-refresh outcome case.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Wave 110 landed candidate identity before commit: owned five-file binary diff SHA-256 1b2f5fb0f1575469dc9a86ca64b382cb5f0adcd8684f24d81447086ed8d4e20b against base 802d2d93fe75b177b1c27d18a01fd86b39171a41. Focused coalescing, cancellation and rollback tests, just check, just --fmt --check and git diff --check passed. SECURITY first blocked incomplete deterministic cap/cancellation and rollback-coordinate proof, then blocked cancel-and-replace accounting; both were repaired. Final SECURITY ALLOW proves one leader, eight bounded live waiter continuations, required ninth refusal, four cancellation/replacement cycles with cancelled waiters completed before capacity reuse, one performer, reset, and correct older-duplicate versus genuine rollback acknowledgement behavior. Root CodeRabbit final review produced one major suggestion to replace continuation waiters with direct shared-task awaits; rejected because that reintroduces the SECURITY-proven suspended-waiter accounting flaw and contradicts the verified completion-before-capacity-release design. Its minor request to conditionally compile the DEBUG-only test call is not impactful: the call is in test-only source, the repository test configuration defines DEBUG, and the full gate including release/package-skeleton production builds passed.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Wave 110 complete: concurrent daemon policy refreshes share one network refresh and journal-flush pair with eight bounded waiters and the required over-cap refused fallback. Cancelled waiters finish before capacity is reused. Older/equal losing writers emit no rollback acknowledgement or version-lock receipt; genuine rollback coordinates retain existing refusal reporting. No protocol, limits, workflow, signing, store-shape or 60-second deadline change; no release dispatched.
<!-- SECTION:FINAL_SUMMARY:END -->
