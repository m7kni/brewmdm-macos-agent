---
id: BMA-0025
title: Repair the endpoint half of tap execution against the wave 33 review findings
status: To Do
assignee: []
created_date: '2026-08-14 18:42'
labels:
  - tap
  - containment
milestone: m-0
dependencies: []
ordinal: 25000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
## What this is

The endpoint half of the sixth tap repair attempt. **Rob decided `repair` on 2026-08-14**, choosing it over parking tap execution, on the grounds that the fifth review names concrete production seams rather than an open design fork. The server half is BMC-0008 on the control-plane board.

Tap execution has been blocked by mandatory adversarial security review **five consecutive times** — waves 27, 29, 30, 32 and 33. `operationtransport.Config.Taps` is unset and no tap offer has ever left the server.

## The four findings this repair exists to close

From the wave 33 review (V3). Endpoint-side share:

1. Serialised final authority through to `posix_spawn` — the authority decision and the spawn must not be separable.
2. Real terminal rules for no-launch and unknown outcomes, rather than treating them as a success or a generic failure.
3. Full production worker-cycle restart reconstruction — the restart path must rebuild the same state the steady-state path holds.
4. The authoritative host corpus applied at the final executor and runner boundary, not earlier where it can be bypassed.

## Prior attempts are preserved, and are a record of what was rejected

The wave 29 and wave 30 endpoint attempts were stashed and are now git tags rather than stashes:
`wave30-tap-endpoint-parked` (402 insertions) and the wave 29 stash still in the stash list.
**Neither is on `main` and neither applies cleanly** — waves 32 and 33 rewrote the same files with different attempts. Read them as a record of approaches that failed review, never as a base to resume from.

## Constraints that are not negotiable here

- Remote execution goes through the **containment coordinator boundary**. No new mach service, no new privilege path, and the root helper signs and does nothing else.
- **Keep agent tap routing unset even if every source check passes.** Wiring it on is a later, explicit decision and is not in this task.
- Cask install and upgrade remain fail-closed.
- The defect class behind four of the five blocks: **a test double more permissive than its production counterpart.** For every double, state what rule the real counterpart enforces that the double does not.
- Never name a competing product.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 Each of the four review findings is closed with a red-first test at the real failure moment, and the test is shown failing before it passes
- [ ] #2 The mandatory adversarial security review runs against the integrated result and is recorded on this task with its verdict
- [ ] #3 operationtransport routing remains unset and no tap offer is dispatched from any environment
- [ ] #4 For every test double introduced or touched, the brief states which production rule it does not enforce
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->
