---
id: BMA-0058
title: Endpoint tap trust enforcement
status: Parked
assignee: []
created_date: '2026-08-24 18:48'
updated_date: '2026-08-27 06:49'
labels:
  - policy
milestone: m-3
dependencies: []
priority: high
type: feature
ordinal: 60000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Endpoint half of the control-plane task 'Centralised tap trust delivery' (BMC-0094): with tap trust mandatory since Homebrew 6.0.0, the agent must apply fleet-managed trust so blessed taps evaluate for standard users without anyone running a trust command, and revoke it when the fleet withdraws a tap. Work against the frozen protocol seam from the paired task - do not invent wire shapes here. The agent applies trust through Homebrew's supported mechanism under its own closed process boundary, reports the applied trusted set as inventory/facts so the console can show actual vs intended, and handles the offline case under the existing last-known-good policy model. Note the existing tap-execution security-review history on this board (BMA-0025 and the tap execution design docs) - trust application must not reopen the rejected execution paths.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 Blessed taps evaluate on a lab endpoint for a standard user without any manual trust action
- [ ] #2 Withdrawing a tap revokes trust on the endpoint and evaluation stops, proven live
- [ ] #3 The endpoint reports its applied trusted set and the console can diff actual against intended
- [ ] #4 Offline behaviour follows the last-known-good policy model, covered by tests
- [ ] #5 The security constraints from the tap-execution review history are demonstrably respected
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Wave 69 design slice only: freeze endpoint tap-trust application/readback/revocation/offline behavior against BMA-0047, plus the exact wave-70 protocol delta and future-MDM attachment; obtain an independent trust/authority review verdict.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Wave 69 Lane K owns only the reviewed design slice. No endpoint implementation, protocol cut, generated binding, pin, release, or installed-host mutation is authorised in this lane.

Wave 69 design draft is docs/tap-trust-policy-and-endpoint-contract.md; exact Wave 70 schema/generated work is BMP-0019 on the protocol board. Live evaluation, revocation and offline behavior remain unproven until implementation.

Wave 69 independent REVIEW verdict: BLOCK. Supported Homebrew commands do not provide one transaction spanning readback, untrust and subordinate restores, leaving a direct-user mutation race; the report contract also contradicts its exact top-level fields/remote handling and lacks a multi-identity aggregation rule. Resume at those paper-contract gaps before another review.

Wave 70 D4 disposition — 2026-08-27

The independent review of the exact tap-trust packet returned BLOCK. BMP-0019 records the unresolved findings. No protocol cut, generated binding, pin, endpoint implementation, release, or activation is authorised. Resume only after repairing the design and obtaining a fresh independent ALLOW.
<!-- SECTION:NOTES:END -->
