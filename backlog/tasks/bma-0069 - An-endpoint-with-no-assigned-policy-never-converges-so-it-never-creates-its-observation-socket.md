---
id: BMA-0069
title: >-
  An endpoint with no assigned policy never converges, so it never creates its
  observation socket
status: Parked
assignee:
  - '@codex'
created_date: '2026-08-28 18:51'
updated_date: '2026-08-28 20:01'
labels:
  - bug
  - daemon
dependencies: []
priority: high
type: bug
ordinal: 76000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Verified end to end on stage 2026-08-28 by the root thread, on a freshly installed and freshly enrolled macos26 running 0.3.44.

The complete chain, every link measured:
1. brewfiles holds 0 rows on stage, so no effective policy exists for any endpoint.
2. GET /agent/v1/policy/effective returns 404 on EVERY poll, for both endpoints. Ten 404s in an eight-minute sample, across device a47208e2 (macos26) and 5ca3babd (macos27).
3. The daemon maps that to PolicyRefreshError.unavailable, which BrewMDMDaemonPolicyConvergence.refreshAttempt turns into .retryableFailure(.policyTrustUnavailable). It retries with backoff, forever.
4. The daemon logs event=policy-reconciliation-refused cause=policy-trust-unavailable and event=convergence-blocked cause=policy-trust-unavailable.
5. Convergence never succeeds, so the observation socket at /private/var/db/brewmdm-runtime/command-observation.v1.sock is NEVER CREATED. On the freshly installed macos26 the runtime directory exists and is empty.
6. With no observation socket, containment endpoint logs have nowhere to be delivered, and event=containment-endpoint-log-loss fires about twice per 60-second containment cycle.

THE QUESTION THIS TASK MUST SETTLE. Is 'this endpoint has no assigned policy' an ERROR or a legitimate steady state? Right now the agent treats it as a retryable failure and blocks convergence indefinitely. A defensible alternative is that an endpoint with no policy should converge to 'nothing to enforce' - create its runtime surfaces, deliver its logs, report inventory - and simply apply an empty desired state. A fleet where an unassigned machine is permanently non-functional and permanently emitting errors is hard to defend, and it is the state stage has been in since the database was dropped.

Note the control-plane half is part of the decision: a 404 is a reasonable response to 'no policy assigned' only if the consumer treats it as an empty result rather than an outage. If the answer is that no-policy is legitimate, the contract should probably say so explicitly rather than leaving it to a status code.

Consequence for other work, recorded so it is not re-derived: this blocks BMA-0041's installed-runtime proof. The 0.3.44 repair cannot be evaluated on a host that never creates the socket, so the repair is currently UNPROVEN, not DISPROVEN.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 Whether an endpoint with no assigned policy is an error state or a legitimate converged state is decided and the reasoning recorded
- [x] #2 The agent's behaviour matches that decision rather than retrying policy trust forever
- [x] #3 The protocol or API contract states what a consumer must do when no policy is assigned, rather than leaving it implicit in a 404
- [ ] #4 Proven live on stage: a freshly enrolled endpoint with no assigned policy reaches its decided steady state, and its observation socket state matches that decision
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [x] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Wave 77 Lane A: decide the no-policy steady-state contract from current API and daemon semantics, record the reasoning, add a failing regression, implement the narrowest contract-consistent agent/API behavior, and run focused checks. Root owns tracker finalization, commits, CI, and any live host proof.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Wave 77 source disposition, 2026-08-28. Decision: an authenticated effective-policy 404 is the explicit no-assignment signal and a legitimate empty desired state. Only that 404 maps to no-policy-assigned; 503, malformed or unauthenticated responses, authority changes and corrupt state remain fail-closed. The daemon maps no-policy-assigned to converged, and the control-plane route records the consumer contract. Focused tests passed (18 policy-refresh, 6 convergence, and internal/httpapi), CodeRabbit completed on the m7kni plan with one minor test-name correction, and the complete Scripts/check.sh gate ended complete repository gate passed. AC1-AC3 and the repository DoD are proven. AC4 is unproven because no release or deploy is authorised: macos26 still runs 0.3.44, which predates this repair. Resume after an authorised signed package is installed on macos26; require policy-less convergence and the observation socket, without touching macos27.
<!-- SECTION:NOTES:END -->
