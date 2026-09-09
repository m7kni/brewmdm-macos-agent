---
id: BMA-0025
title: Repair the endpoint half of tap execution against the wave 33 review findings
status: Parked
assignee:
  - '@codex'
created_date: '2026-08-14 18:42'
updated_date: '2026-09-09 17:32'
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
- [ ] #1 In the integrated production composition: (a) invalidated final policy or target authority cannot result in tap launch; (b) no-launch and unknown outcomes never report success and record their correct terminal result; (c) a fresh restart reconstructs all state necessary to reach the same valid terminal outcome as uninterrupted processing; and (d) every remote accepted at the final executor and runner boundary satisfies the authoritative host corpus, while rejected remotes cause no external action
- [ ] #2 The mandatory adversarial security review runs against the integrated result and its verdict is recorded on this task
- [ ] #3 Attempts from any environment to dispatch a tap offer produce no dispatch while this work remains unapproved for enablement
- [ ] #4 For every introduced or modified test double, the accompanying brief identifies each relevant production rule that the double does not enforce
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Wave 34 sixth repair: close the four endpoint findings at the real failure moments with red-first tests, including authority through posix_spawn, real terminal rules, production worker restart reconstruction, and the full host corpus at the final boundary; state double-vs-production gaps; keep tap routing unset; await mandatory integrated security review.

Wave 62 seventh attempt: close only the four accepted endpoint boundaries against current main with RED-first production-shaped witnesses, keep operationtransport.Config.Taps unset, document every modified double versus its production rules, run the focused and binding gates, then obtain exactly one fresh integrated adversarial SECURITY verdict. A seventh BLOCK parks tap execution for v1; no eighth repair is proposed.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Wave 34 L6 mandatory adversarial security review — VERDICT: BLOCK (sixth consecutive block). Commit 04507ce repairs the final validator's empty-label handling and adds a direct a..b regression, but does not close the integrated contract. (1) Final policy and target checks still precede multiple suspension and detached-task boundaries before real posix_spawn, with no authority permit reaching the spawner. (2) The production-composition server double still returns targetState=succeeded for policy and target refusals that the real store terminalises as failed. (3) Crash matrices still call runThrowing and drainThrowing, reconstruct only the tap worker, and reuse coordinator, policy, binding, transport, and latch state rather than driving production worker cycles and full restart reconstruction. (4) The authoritative shared remote corpus remains unchanged and omits the empty-label vector, so the named fixture half remains open. Server dispatch routing remains unset. Resume in a later wave at these four exact boundaries; do not make a seventh repair attempt in Wave 34.

WAVE 54 CRITERIA AUDIT, read-only. Verdict: the criteria are not sound for the mechanism-versus-property defect. AC1 mandates red-first testing rather than the safe integrated behavior; AC3 names routing state although its no-dispatch clause is observable. Proposed property-only replacements:

1. In the integrated production composition: (a) invalidated final policy or target authority cannot result in tap launch; (b) no-launch and unknown outcomes never report success and record their correct terminal result; (c) a fresh restart reconstructs all state necessary to reach the same valid terminal outcome as uninterrupted processing; and (d) every remote accepted at the final executor and runner boundary satisfies the authoritative host corpus, while rejected remotes cause no external action.
2. The mandatory adversarial security review runs against the integrated result and its verdict is recorded on this task.
3. Attempts from any environment to dispatch a tap offer produce no dispatch while this work remains unapproved for enablement.
4. For every introduced or modified test double, the accompanying brief identifies each relevant production rule that the double does not enforce.

No source, tests, task criteria or status changed by the audit, and no seventh repair was attempted.

CRITERIA REPLACED -- 2026-08-21, applying the wave 54 read-only audit verdict. Rob accepted the audit's rewrite for the server half (BMC-0008) on 2026-08-21; the endpoint half is the same defect and the audit proposed the same shape of replacement, so it is applied here too rather than leaving one half of a paired feature rewritten and the other not.

What changed and why: old AC1 mandated red-first testing at the real failure moment -- a MECHANISM, and a testing practice the operating model already requires -- where the criterion should state the safe integrated BEHAVIOUR. Old AC3 named routing state (operationtransport routing remains unset) although only its no-dispatch clause is observable. This is the mechanism-versus-property defect that consumed five waves on BMA-0003.02, where the named mechanism turned out to be the exact resource unavailable on the path that needed it. Red-first testing is still expected; it is simply no longer an acceptance property.

A REWRITTEN CRITERION IS NOT A PASSING REVIEW. Six consecutive adversarial BLOCKs stand and the four endpoint boundaries from the wave 34 verdict are unchanged: final policy and target authority separable from posix_spawn; the no-launch composition transport returning impossible success receipts; restart tests reusing in-memory composition rather than production worker cycles and full reconstruction; and the empty-label validator fix absent from the authoritative shared corpus. Commit 04507ce is retained as a proven empty-host-label hardening increment; zero of the four findings is fully closed. wave30-tap-endpoint-parked is a record of an approach that FAILED review -- never resume from it. The next attempt faces a fresh integrated adversarial review.

COMMISSIONED FOR WAVE 62 -- Rob, 2026-08-23. A seventh attempt IS authorised, scoped to the four wave 34 endpoint boundaries and nothing wider. Those boundaries are already this task AC1(a)-(d) verbatim in substance, so no criteria rewrite is needed or permitted: (a) final policy and target authority must not be separable from posix_spawn; (b) the no-launch composition transport must stop returning impossible success receipts; (c) restart tests must drive production worker cycles and full reconstruction rather than reusing in-memory composition; (d) the empty-label validator fix must be present in the authoritative shared corpus.

Considered and REJECTED: parking tap execution out of v1 (would require rescoping BMC-0005 AC3, which makes tap policy a v1 completion gate), and splitting the tap allowlist out of BMC-0008 to land separately. Rob chose to run the endpoint boundaries.

WHY THE ENDPOINT HALF AND NOT THE SERVER. Three of the wave 34 verdict four findings are endpoint-side. BMC-0008 server commit b47cf7c is an ACCEPTED bounded hardening increment -- the review explicitly accepted that command authorization denial is terminal, tap fallback occurs only on not-found, and the real tap store retains active-session, current-authority, custody, plan/pre-state, containment-evidence, terminal-outcome and canonical-receipt binding. Do not redo the server half.

BINDING AND UNCHANGED: operationtransport.Config.Taps stays UNSET even if every source check passes. Enablement is a separate, later, explicit decision that this commission does NOT grant. The parked branches wave29-tap-server-parked, wave30-tap-server-parked and wave30-tap-endpoint-parked record approaches that FAILED review -- never resume from one. A commissioned lane is not a passing review: this faces a fresh integrated adversarial review, and a seventh BLOCK is a legitimate outcome.

STOPPING CONDITION FOR THIS ONE. If review seven blocks, that is evidence to park tap execution for v1 rather than authorise an eighth. Say so in the run report rather than proposing another repair round.

CRITERIA STATUS -- correcting a claim made earlier in this session. Both BMC-0008 and BMA-0025 already carry property-shaped criteria; they were replaced by Rob on 2026-08-21 acting on the wave 54 read-only audit, at the same time BMC-0055 was split out. An assistant assessment on 2026-08-23 stated the criteria were still the unrewritten originals. That was WRONG. BMA-0025 AC4 also already encodes the test-double trap by name. No criteria work remains on either task.

WAVE 62 SEVENTH SECURITY BLOCK, 2026-08-23. RED: finalSpawnRequiresBoundAuthority failed because no permit API existed. Focused GREEN after the attempted repair: TapOperationExecutionTests 7/7, TapOperationJournalTests 15/15, HomebrewContainmentCoordinatorTests 54/54; git diff --check passed. The single fresh integrated SECURITY review returned BLOCK H3/M2. High: (1) the package-scoped name/remote permit is freely constructible and does not bind policy, target or freshness authority through posix_spawn; (2) endpoint receipt handling can still accept and retire an impossible succeeded targetState for no-launch/unknown outcomes; (3) restart witnesses still call test-only runThrowing/drainThrowing rather than HomebrewRemoteOperationWorker.runCycle, and one fixture reuses in-memory providers, sink and binding. Medium: the shared empty-label corpus reaches static validator/spec construction rather than dynamic final spawn, and modified-double disclosures remain incomplete. operationtransport.Config.Taps remained unset; no server work, release, commit, push or routing activation occurred. Per the binding stopping condition, seven consecutive BLOCKs are evidence to park tap execution for v1. No eighth repair is proposed or authorised. The attempted source changes are not landed.

ROB DECISION 2026-08-24: NOT an eighth repair. Reopened as a design programme under BMA-0047, which must return a non-BLOCK independent verdict on the DESIGN before any implementation is commissioned. BMA-0025 stays parked and its rejected bytes stay in stash@{1} (e0cbac11c6c098e3f690ef1c25d038a74d98a7fc) and stash@{2}. operationtransport.Config.Taps remains unset.

Wave 103 programme decision, Rob 2026-09-09: tap execution is closed as not for v1. Routing remains unset, every rejected candidate remains preserved, and no eighth repair is authorised. The task stays Parked as the durable record; it is not marked implemented.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Parked after the mandatory sixth adversarial review blocked. Commit 04507ce is retained as a proven empty-host-label hardening increment; zero of the four endpoint review findings is fully closed. Resume in a later wave at the four exact recorded boundaries and run a fresh integrated review.

Wave 62 seventh attempt ended at mandatory SECURITY BLOCK H3/M2 after focused tests passed. Tap execution is parked for v1, routing remains unset, and no implementation commit was made. There is no eighth repair boundary under the current decision.
<!-- SECTION:FINAL_SUMMARY:END -->
