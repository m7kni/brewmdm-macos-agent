---
id: BMA-0058
title: Endpoint tap trust enforcement
status: Parked
assignee: []
created_date: '2026-08-24 18:48'
updated_date: '2026-09-09 17:32'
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
- [ ] #1 Blessed taps evaluate on a lab endpoint for a standard user without any manual trust action.
- [ ] #2 Withdrawing a tap revokes trust on the endpoint and evaluation stops, proven live on the managed path; any bypass-capable disposition prevents an endpoint-wide revocation claim.
- [ ] #3 The endpoint reports its bounded applied trusted set and the console can diff actual against intended. A managed identity may appear only as an opaque bounded repair-row key alongside the remote; user-store identity and all related personal data, home paths, credentials, command lines and process telemetry are prohibited.
- [ ] #4 Offline behaviour follows the last-known-good policy model, covered by focused tests; fetch, decode, store or readback failure never widens trust.
- [ ] #5 The endpoint uses exactly one service-owned trust-only configuration home, never opens a user trust store, rejects store and shadow conflicts, and revalidates the unchanged BMA-0047 final-spawn authority.
- [ ] #6 A fresh independent REVIEW/SECURITY ALLOW validates the exact repaired packet before any protocol cut or endpoint implementation.
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Wave 78 design-repair only.

1. Treat docs/tap-trust-policy-and-endpoint-contract.md as the frozen review packet and preserve the Wave 69/Wave 70 BLOCK history.
2. Keep the task Parked: no schema, generated binding, protocol pin, endpoint source, release or host action is authorised.
3. Before any implementation cut, obtain a fresh independent REVIEW/SECURITY ALLOW against the exact packet, including dedicated-store ownership, corruption refusal, remote/corpus binding, revocation ordering, shadow conflict and bypass disclosure, last-known-good generation coupling, report legality/aggregation and the unchanged BMA-0047 final-spawn fence.
4. Only after that ALLOW, execute the paired BMP-0019 protocol cut and the separately authorised endpoint work; live managed-path evaluation and revocation remain future evidence.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Wave 69 Lane K owns only the reviewed design slice. No endpoint implementation, protocol cut, generated binding, pin, release, or installed-host mutation is authorised in this lane.

Wave 69 design draft is docs/tap-trust-policy-and-endpoint-contract.md; exact Wave 70 schema/generated work is BMP-0019 on the protocol board. Live evaluation, revocation and offline behavior remain unproven until implementation.

Wave 69 independent REVIEW verdict: BLOCK. Supported Homebrew commands do not provide one transaction spanning readback, untrust and subordinate restores, leaving a direct-user mutation race; the report contract also contradicts its exact top-level fields/remote handling and lacks a multi-identity aggregation rule. Resume at those paper-contract gaps before another review.

Wave 70 D4 disposition — 2026-08-27

The independent review of the exact tap-trust packet returned BLOCK. BMP-0019 records the unresolved findings. No protocol cut, generated binding, pin, endpoint implementation, release, or activation is authorised. Resume only after repairing the design and obtaining a fresh independent ALLOW.

Wave 78 §9.8 design repair — 2026-08-28

The previous BLOCK is retained as history. The review-ready packet at docs/tap-trust-policy-and-endpoint-contract.md now closes its three named paper gaps: (1) the direct-user mutation race is removed by a single dedicated service-owned trust-only home; BrewMDM never opens, reconciles or restores a user store, so supported untrust has no subordinate state to preserve. (2) The report is a closed, digest-covered managed-entry-only object with exact top-level fields, required policy/ledger-bound non-null remotes, dispositions, entry legality and no user-store telemetry. (3) Rows key by (identity, remote), include desired plus unreconciled previously owned ledger rows, sort canonically, and reduce by the fixed conflict > store-unavailable > policy-unavailable > partial > revoking > applying > converged precedence.

The packet additionally freezes signed intent provenance, remote/corpus binding, deny-before-cleanup ordering, descriptor-safe readback, shadow-conflict and bypass disclosures, last-known-good generation coupling, bounds, consumer dispositions and the unchanged BMA-0047 final-spawn fence. No source, schema, binding, pin, release, deployment or live-host evidence was produced here.

Fresh independent REVIEW/SECURITY ALLOW is still required. It was not commissioned by this lane because independent child review is not authorised under the current no-delegation constraint. Resume exactly by giving an independent reviewer the unchanged packet and the preserved Wave 70 BLOCK, then record a new verdict before authorising BMP-0019 or any endpoint cut.

Wave 78 fresh independent review — BLOCK, 2026-08-29

The repaired packet still lacks three contracts: numeric values for tapTrustEntries and tapTrustGenerationMaximum; legal cross-field combinations plus exhaustive outcome-to-top-level-state aggregation and exact collision definitions; and a coherent managed-home mutation boundary naming the trust-store path, owner/mode, and locking/serialization while the daemon writes it. Remote binding, deny-before-cleanup ordering, LKG fail-closed behavior, managed-entry-only reporting, and the BMA-0047 predecessor are otherwise clear. Keep Parked. Resume by repairing those numeric, state-legality/aggregation, and writable-store contracts, then obtain a fresh REVIEW/SECURITY ALLOW before BMP-0019 or endpoint implementation.

Wave 103 accepted doc-0003 G2 obligation: before any implementation attempt, produce one consolidated managed-store trust contract with exact numeric limits, a legal state table, collision and omission rules, custody, and serialization. Preserve the service-owned managed-home boundary, avoid user-store introspection, and obtain a fresh independent ALLOW. No implementation is commissioned in this wave.
<!-- SECTION:NOTES:END -->
