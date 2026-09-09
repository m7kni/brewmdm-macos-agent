---
id: BMA-0006
title: Implement signed unified-log persistence for diagnostics levels
status: Parked
assignee:
  - '@codex'
created_date: '2026-08-14 15:44'
updated_date: '2026-09-09 17:32'
labels:
  - design-approved
  - diagnostics
milestone: wave40
dependencies:
  - BMA-0003
references:
  - docs/history/issues/0055.md
ordinal: 6000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
## What this is — a DESIGN issue, now design-approved; implementation is next

This issue owns the design (not yet the implementation) of how a selected diagnostics level causes macOS unified logging to actually **retain** matching records, without widening the daemon's privilege boundary. It follows #42 (source-complete/closed — authenticated diagnostics-level delivery and expiry), which supplies the level but not persistence.

**Every acceptance box on this issue is the *design approval* checklist, and all five are now ticked** (Wave 31 design doc, Wave 33 protocol cut). The issue stays open because ticking the design boxes only unblocks **implementation**, which hasn't started and has no checkboxes of its own yet — that's what this task now tracks.

## The approved design

`docs/unified-log-persistence-design.md` (Wave 31, `2bdb94b`) freezes: idempotent apply/reset, expiry and crash/reboot recovery back to default, uninstall cleanup, a closed-vocabulary failure/observability contract (no free text, no new authority channel), and an on-device proof plan that explicitly distinguishes "forwarded to `Logger.debug`/`Logger.info`" from "persisted and retrievable" — the actual bar this has to clear.

**Decision (Rob, 2026-08-14): approved — a new, bounded, fixed-purpose root LaunchDaemon.** Its only host mutation is a compiler-fixed `log config` invocation over the three existing categories (`daemon`, `containment`, `root-helper`). No `MachServices`, no listener, no network client, no device-key access, no caller-supplied path or argument, no general command execution. It acts only on a signed effective-policy directive it validates independently, and treats invalid/stale/unavailable/replayed/endpoint-mismatched authority as no directive at all.

Why this owner and not a lesser one, so it isn't re-litigated: `log config` requires root and the daemon itself runs as the non-root `brewmdm` account, so there's no unprivileged route. The **root helper stays signing-only** and does not take this (repo-wide hard constraint). `uk.brewmdm.apply` is the endpoint-update apply boundary — combining log configuration with package installation would widen an already-privileged operation. The installer alone can set/remove a default state but can't honour a changing expiry or repair a crash mid-grant, which only a running daemon-adjacent component can.

**Two conditions attached to the approval:**
1. **The launchd identifier must be variant-derived, not literal** — the design's `uk.brewmdm` subsystem and the proposed `uk.brewmdm.unified-log-persistence` label must both derive from the build-variant constant, because production uses `app.brewmdm`. A hard-coded literal becomes a per-endpoint migration later.
2. **The protocol cut had to come first**, and now has: protocol `f4fe5cdc34e95776251a5255013d8d83cedc80ba` (Wave 33) carries the separate signed diagnostics-persistence directive — policy identity, endpoint identity, effective revision, signing-key epoch, absolute expiry, three closed component levels, canonical digest/length, signatures — with stateful conformance vectors proving it refuses stale/expired/revoked/replayed/endpoint-mismatched authority. Both consumers repinned: control-plane `c86d14c2ed99282768250c787dc68a68d8749ca1` (CI `31807240723`, 13/13), macos-agent `a7adf4c2e4848499e0b89c07674cb36d671eb853` (CI `31807240569`, 7/7). This proves generated bindings and compilation only — **neither consumer reads the directive yet.** The existing unsigned diagnostics document remains explicitly unusable as authority for this privileged path.

## Correction to the issue body

The body originally gated this on "#42's resume-boundary handoff". That's now known to be stale — #42 was already completed in Wave 20, and was never actually a blocker for this issue's design work; the body's language has been corrected to name the real prerequisite (the signed directive above), which is now met.

## What's left

No root LaunchDaemon, no host mutation, no package/signing work, and no on-device persistence proof has been attempted. This is genuinely the implementation phase now: build the LaunchDaemon per the frozen design, wire it to validate and act on the signed directive, and prove on a disposable signed endpoint that records are persisted and retrievable — not merely forwarded to the unified-log APIs.

Migrated from GitHub issue #55; full original at docs/history/issues/0055.md.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 Fixed-purpose root LaunchDaemon built and wired per docs/unified-log-persistence-design.md, with launchd label/subsystem derived from the build-variant constant (never a uk.brewmdm literal).
- [ ] #2 The daemon applies and removes unified-log persistence only on a validated signed diagnostics-persistence directive (protocol f4fe5cdc34e95776251a5255013d8d83cedc80ba), treating invalid/stale/unavailable/replayed/endpoint-mismatched authority as no directive.
- [ ] #3 Mutation is idempotent, expiry-bound, and restores default state after crash or reboot, per the frozen design.
- [ ] #4 Failure and current-effective-mode are observable through the closed-vocabulary contract, with no free-text logging and no new authority channel.
- [ ] #5 On-device proof shows records are actually persisted and retrievable in the unified log, not merely forwarded to Logger.debug/Logger.info.
<!-- AC:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
1. Add the variant-derived fixed-purpose root LaunchDaemon and independently validate only the signed diagnostics-persistence directive.
2. Implement compiler-fixed three-category log configuration, crash-safe root-owned state, idempotent apply/reset, expiry/reboot recovery, closed observability, packaging, and uninstall cleanup.
3. Run focused tests, integrate through the serialized Swift gate, obtain the mandatory adversarial security verdict, and only after PASS perform the authorized signed lab-endpoint persistence proof.

Wave 38: implement the approved variant-derived fixed-purpose root LaunchDaemon, independent signed-directive validation, compiler-fixed log configuration, crash-safe reset/expiry behavior, packaging and cleanup; run focused validation; obtain the mandatory security review before any Done transition or endpoint proof.

Wave 40 attempt three: revise only docs/unified-log-persistence-design.md to close the four recorded bootstrap-binding, canonical root-state, producer-recovery, and exact-byte/clock findings; obtain a fresh Sol/high adversarial design verdict; cut diagnostics projection authority only if that verdict is PASS. No BMA-0006 implementation, package, host, endpoint, or effective-policy work.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
## Decision 2026-08-14 (Rob): IMPLEMENT, in a dedicated security-reviewed wave

Offered `implement` the approved fixed-purpose root LaunchDaemon now that the signed directive contract is cut, versus `park` after contract completion. **Rob chose implement.**

**Deliberately NOT scheduled into wave 34.** The decision was for a dedicated wave with independent security review and signed on-device proof owned by Rob, and folding it into a general wave would lose exactly that. Wave 34 is tap repair, the brew telemetry shim, startup diagnostics and the console capability guard; this is the wave after the enrichment work, at the earliest.

Why it needs its own review rather than a normal lane: it adds a **privileged component**, a fixed-purpose root LaunchDaemon. That does not violate the root-helper-signs-only constraint — it is a separate component, not a new root-helper capability — but it is a new privileged path and must be reviewed as one rather than as an implementation detail of a contract that already exists.

Carry these into that wave:

- The launchd identifier must be **variant-derived**, never the literal `uk.brewmdm`, because production uses `app.brewmdm` and a hard-coded literal becomes a per-endpoint migration later.
- The contract is at protocol `f4fe5cdc34e95776251a5255013d8d83cedc80ba` and both consumers have since been repinned forward to `a7e05730ce22121150627131c719d79f885b381d`, which carries it unchanged. **Neither consumer reads the directive yet.**
- The existing unsigned `agent-diagnostics-configuration:v1` document remains explicitly unusable as authority for this privileged path.

Wave 37 stopped under goal §8 before this lane began because BMA-0003 was proven to require a forbidden signing-boundary change. No BMA-0006 source files changed, no Swift tests ran, and the mandatory security review did not run, so there is no PASS/BLOCK verdict.

Concrete resume boundary: begin from the unchanged macos-agent product source at 137efe1 after a new run contract resolves or explicitly authorises the BMA-0003 signing prerequisite. Execute the recorded implementation plan, serialize SwiftPM, integrate the fixed-purpose variant-derived LaunchDaemon, then run the mandatory Sol/high security review before any Done transition or endpoint installation.

Wave 38 implementation preflight found a blocking authority-contract gap before source edits. The pinned protocol defines a standalone signed directive, but no control-plane route, macOS consumer route, daemon producer, local handoff path/format/ownership/lifecycle, or independently anchored root trust projection exists. Existing policy trust and enrollment binding state are service-account-owned and cannot safely become root authority; reusing them would let the lower-privilege account replace the trust anchor and signed bytes together. Decision taken while Rob was unavailable: do not invent a file authority channel or weaken ownership checks. Proposed resume boundary is a security-reviewed end-to-end contract freezing delivery bytes and route, producer, fixed handoff path/mode/atomic lifecycle, independent root anchor, and revision/epoch/replay/expiry transitions without touching effective-policy signing, the root helper, or the protocol pin. A mandatory security reviewer will now return the lane verdict.

Wave 38 mandatory security review verdict: BLOCK. The standalone signed directive has no control-plane producer or authenticated delivery route, no daemon producer/runtime verifier, no fixed service-to-root handoff contract, and no independently anchored root trust projection. Existing policy trust and enrollment state are service-account-owned; adapting root to trust them would allow the lower-privilege account to replace the enrollment binding, policy root and signed bytes together. The endpoint-update precedent is not reusable because diagnostics has no compiled/root-owned trust root or revision floor. No source was edited and no build or endpoint work ran for this lane. Resume only after a security-reviewed design addendum freezes exact delivery bytes/route and producer; an independently authenticated root trust projection binding instance/device/baseline/key epoch/revision; signed key transitions and revocation/re-enrollment semantics; a fixed bounded no-follow atomic handoff slot and lifecycle; strict root validation/replay/expiry rules; root-owned revision/applied state; package ordering and reset behavior. This preserves the fences: no effective-policy verifier change, root-helper expansion, protocol repin or new Mach service.

## Wave 39 authority-delivery addendum authored

The design addendum is now in docs/unified-log-persistence-design.md. It freezes a separate variant-compiled diagnostics projection authority with OpenBao-held signing custody; a device-session-authenticated fixed delivery route and sole control-plane producer; exact signed projection frames and canonical bytes; a bounded fixed no-follow atomic service-to-root slot; independent root validation, replay floors, root-owned state, signed policy-key transitions, revocation and re-enrollment; and install, upgrade, downgrade, reset, and uninstall ordering.

The addendum explicitly requires a future reviewed protocol cut before implementation. Wave 39 makes no protocol, package, launchd, root-helper, effective-policy, host, or endpoint change for this task. Documentation validation used git diff --check; no source test was appropriate for this design-only change. Mandatory adversarial review is next.

Wave 39 mandatory adversarial design review verdict: BLOCK. Finding 1, high: first bootstrap is not independently device-bound; a fresh root owner can accept a variant-valid projection copied from another endpoint because it has no root-held local bootstrap identity. Freeze a root-created or installer-provisioned per-endpoint binding in the signed frames, including rotation and re-enrolment lifecycle. Finding 2, high: root state keeps only the active key fingerprint and revoked-set digest, which cannot verify the next old-root transition or prove monotonic revoked-set growth; its whole-record digest is undefined and self-referential. Freeze canonical digest-excluded state bytes and persist the bounded active public key plus complete revoked set, or equivalent authenticated proofs. Finding 3, high: the producer signs an exact prior root-state digest it cannot observe because the state is root-only, root has no network, and no acknowledgement exists. Missed delivery or failed publication makes later revocation or re-enrolment bind the wrong predecessor. Freeze a bounded authenticated state receipt and recovery mechanism, or a projection chain that can advance from any permitted root floor without trusting service-owned state. Finding 4, medium: schema and wrapper member names, kind byte mapping, reset/current prior-digest semantics, lifetime bounds, overlap-key identity and retirement floor, canonical root-state digest bytes, and clock-rollback high-water state remain unfrozen. The fixed no-follow slot, dual-signature intent, package ordering, cleanup, variant-derived identifiers, and stated fences were otherwise sound. Resume only by revising the addendum to close all four findings and repeating the adversarial design review. No implementation, protocol, package, host, endpoint, or effective-policy change is authorised by this artifact.

## Third attempt authorised, and its protocol cut is authorised but GATED (Rob, 2026-08-17)

Two adversarial reviews have now returned BLOCK. Rob was offered parking this to redesign the authority model with him directly, and chose **one more addendum revision followed by the same review**. The reviewer called everything outside the four findings sound, so this is convergent work rather than open-ended.

**Close all four findings, then repeat the adversarial design review:**

1. **High — first bootstrap is not device-bound.** A fresh root owner would accept a variant-valid projection copied from another endpoint, because root holds no local bootstrap identity. Freeze a root-created or installer-provisioned per-endpoint binding inside the signed frames, with its rotation and re-enrolment lifecycle.
2. **High — root state is insufficient and its digest is self-referential.** Keeping only the active key fingerprint and a revoked-set digest cannot verify the next old-root transition or prove monotonic revoked-set growth. Freeze canonical digest-excluded state bytes and persist the bounded active public key plus the complete revoked set, or equivalent authenticated proofs.
3. **High — the producer signs a prior root-state digest it cannot observe.** Root state is root-only, root has no network, and no acknowledgement exists, so a missed delivery binds the wrong predecessor on later revocation or re-enrolment. Freeze a bounded authenticated state receipt and recovery mechanism, or a projection chain that can advance from any permitted root floor without trusting service-owned state.
4. **Medium — exact bytes and semantics unfrozen.** Schema and wrapper member names, kind byte mapping, reset and current prior-digest semantics, lifetime bounds, overlap-key identity and retirement floor, canonical root-state digest bytes, and clock-rollback high-water state.

## The cut is authorised but must not happen before the review passes

Rob authorised protocol cuts for both the mirror and this task in wave 40. **That authorisation is not permission to cut first.** This addendum has failed review twice; cutting protocol surface for an authority model that has not passed review would bake an unreviewed design into an immutable revision, and a protocol revision is far harder to walk back than a document.

**Order is: revise the addendum → adversarial review returns PASS → then and only then the cut.** If the review returns BLOCK a third time, park and do not cut. Rob's own choice of a revise-and-review lane implies this ordering; it is not a narrowing of his authorisation.

Fences unchanged: no effective-policy verifier change, no root-helper expansion, no new Mach service, and the launchd identifier stays variant-derived rather than the literal `uk.brewmdm`.

Wave 40 started the authorised third addendum attempt. The review gate remains authoritative: any third BLOCK parks the task and cancels Cut 2.

## Wave 40 third adversarial design review verdict: BLOCK

Finding 1, high: effectiveNow = max(wall clock, persisted high-water) can remain below absolute expiry after a backward clock step, extending privileged persistence. A future revision must reset/refuse on rollback or freeze an equivalent monotonic persisted deadline across reboot.

Finding 2, medium: the root binding advertisement has a maximum age but no periodic pre-expiry renewal, monotonic revision advancement, atomic publication, server retry acceptance, or restart recovery.

Finding 3, medium: binding rotation publishes successor authority state before a multi-file key transition, while the missing-key rule then resets/refuses after an interrupted transition. Freeze explicit crash-recoverable phases and safe non-authoritative pending-key regeneration.

Finding 4, medium: the design requires projection/directive enrollmentGeneration equality, but DiagnosticsPersistenceDirectiveV1 has no enrollmentGeneration member. Make the projection the sole signed generation binding or version the directive and freeze new canonical/signature bytes.

The canonical full root-state/revoked-set finding and producer-recovery-without-root-state finding are closed. Fences remained intact: no effective-policy, root-helper, Mach service, implementation, package, host, endpoint, production, or protocol change. Per the Wave 40 gate, this third BLOCK parks the task and cancels Cut 2.

Wave 47 dependency reconciliation encoded the same-board prerequisite recorded in the resume history: the signed endpoint-log stream foundation in BMA-0003 must exist before the privileged persistence implementation can consume its authority contract.

Wave 48 fallback disposition: NOT STARTED. The task remains Parked after its third adversarial design BLOCK, whose resume boundary requires new authority before correcting clock rollback, advertisement renewal, crash-safe binding rotation and the nonexistent directive-generation comparison, followed by a fresh PASS before any protocol cut. Its explicit same-board dependency BMA-0003 is also Parked by this wave at BLOCK C0/H5/M1/L0. No design revision, protocol, source, package, host or endpoint work ran.

Wave 103 accepted doc-0003 G3 obligation: redesign the diagnostics privileged-action packet before implementation. It must bind bootstrap, replay, final launch authority, clock and crash recovery, use explicit deny-only recovery, and bound every admission and refusal resource. Obtain fresh independent review before source work. No implementation is commissioned in this wave.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Parked unstarted because Wave 37 hit its campaign-wide signing-boundary stop in BMA-0003. BMA-0006 remains wholly unimplemented and unreviewed; resume from the recorded plan and require the mandatory security verdict before completion.

Wave 38 parked at the mandatory security gate with verdict BLOCK. Preflight and adversarial review proved the approved fixed-purpose LaunchDaemon lacks a safe producer-to-root authority contract in the pinned source. No BMA-0006 product source, package, host or endpoint changed. Resume at the security-reviewed end-to-end contract recorded in the implementation notes.

Wave 39 produced the requested authority-delivery addendum and stopped at its mandatory adversarial review with verdict BLOCK. The addendum remains design-only and BMA-0006 remains wholly unimplemented. Resume by closing the four recorded bootstrap-binding, root-state, producer-recovery, and exact-byte/clock findings, then repeat the adversarial review before any protocol cut or implementation.

Wave 40 completed the authorised third addendum revision and obtained the mandatory adversarial verdict: BLOCK. The improved design is preserved, but Cut 2 did not happen and BMA-0006 implementation remains out of scope. Resume only under new authority by correcting the four clock rollback, advertisement renewal, crash-safe binding rotation, and nonexistent directive-generation comparison findings, then obtaining a fresh adversarial PASS before any protocol cut.
<!-- SECTION:FINAL_SUMMARY:END -->
