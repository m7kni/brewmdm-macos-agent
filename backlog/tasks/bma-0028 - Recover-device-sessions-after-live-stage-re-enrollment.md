---
id: BMA-0028
title: Recover device sessions after live stage re-enrollment
status: In Progress
assignee:
  - '@codex'
created_date: '2026-08-17 07:30'
updated_date: '2026-08-18 12:05'
labels: []
milestone: wave40
dependencies: []
priority: high
type: bug
ordinal: 28000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Wave 39 live acknowledgement proof found macos26 enrolled and delivered baseline revision 1 at 2026-08-17 06:26 UTC, but it has created no device session since that instant. macos27 creates fresh sessions about every minute and fetched revision 2, while macos26 stayed on revision 1 with its daemon continuously running. This is independent of acknowledgement latency: without renewed device-session authority, a long-running re-enrolled endpoint cannot fetch later policy or report application state. Preserve the no-restart proof boundary on BMA-0010; diagnose this separately from the existing acknowledgement mechanism.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 After live database rebuild and re-enrollment, an already-running daemon acquires fresh device-session authority without requiring a process restart
- [ ] #2 The endpoint fetches a subsequently activated policy revision and reports its application acknowledgement through that recovered session
- [ ] #3 A stale or unavailable post-re-enrollment session state is surfaced through closed-vocabulary observability rather than silently stalling policy and reporting work
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
1. Reproduce the post-re-enrollment no-session state with a focused custodian/worker lifecycle test. 2. Identify whether the stopped caller, custodian run state or shared session mint prevents a new challenge after the first credential ages out. 3. Fix closed-vocabulary visibility and recovery without weakening device authority, run the serialized Swift gate, then repeat the live revision/acknowledgement proof.

Wave 44: start with failing lifecycle tests for initial convergence failure and aged/revoked session reminting; make the smallest custodian/orchestration recovery change without cadence or authority changes; run focused tests, the serialized full gate, CodeRabbit and live no-restart session/revision/acknowledgement proof.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Wave 39 evidence: macos26 has one active generation-1 key and exactly three consumed device-session challenges, all ending at 06:26:10.925889 UTC; it created no further challenge through 07:40:12 while its daemon PID 66619 stayed running. macos27 on the same build created 57 consumed challenges through 07:39:55 and fetched revision 2. Source mapping places the recovery path in BrewMDMEnrollmentCustodian session acquisition and its long-running worker callers. Those files are currently part of the explicitly preserved, security-blocked BMA-0003 live-worktree WIP, and restarting macos26 would also destroy BMA-0010's no-restart evidence. No source or endpoint state was changed. Resume after BMA-0003 ownership is released or from an isolated clean integration lane, beginning with a failing lifecycle test rather than a restart workaround.

Wave 40 source preflight confirmed a real silent-stall failure mode: the sole top-level daemon orchestration task returns if initial session establishment or bounded startup policy convergence fails, before long-running workers start, while the process can remain alive. This is not sufficient to explain macos26's exact Wave 39 evidence because that process had already enrolled and delivered revision 1; worker exit, stale custodian state, or older-build behavior remain possible.

Concrete resume boundary: after BMA-0003 releases Sources/BrewMDMDaemon/main.swift and BrewMDMEnrollmentCustodian.swift, first add a focused injectable lifecycle test. Prove failed initial convergence cannot silently leave an alive process without workers and emits closed-vocabulary state; separately prove an established custodian with an aged or invalidated session mints a fresh session on the next worker cycle without restart. Change the custodian only if that test proves stale runState or shared-session minting is the cause; do not alter cadence or bypass policy convergence. Then use the recovered session to fetch a new revision and drive the existing acknowledgement reporter before live proof.

## Wave 42 live ownership check

The Wave 42 handover said the BMA-0003 WIP was absent from working trees, but the observable macOS-agent checkout at `efcd1e854746d061a458757f80f38594f0dcbbad` is level with `origin/main` and again carries the full staged BMA-0003 set. It includes both owned BMA-0028 seams, `Sources/BrewMDMDaemon/main.swift` and `Sources/BrewMDMDaemon/BrewMDMEnrollmentCustodian.swift`, plus their integrated logging/session composition. The checkout has no unstaged BMA-0028 change and the index was not touched.

Decision taken unattended: keep BMA-0028 Parked rather than mix session-lifecycle work into security-blocked staged WIP. No restart, re-enrolment, revision activation, cadence change, test package or endpoint mutation was attempted. Resume after BMA-0003 WIP is released from those files into a clean integration boundary, starting with the already-recorded failing injectable lifecycle tests.

Wave 42 tracker-state commit 46676e7988bcf39cc2728750f0c8be5d21ccc463 is exact-head CI green: run 32110749625 completed successfully.

Wave 44 ownership is now clear because BMA-0003 landed at 0bdb3fe18d0300a7b81be91d3a61c95c7b9bff75. Pre-deploy observation IDs and daemon PIDs were recorded before the authorized database rebuild and re-enrolment.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Parked at a concrete ownership and evidence boundary: macos26 has minted no post-enrollment session since 06:26 UTC, but the likely custodian/worker seam is owned by preserved BMA-0003 WIP and restarting the endpoint would invalidate the active proof. Resume with an isolated failing lifecycle test after that ownership is released.

Wave 40 confirms a real startup orchestration stall but does not claim it caused the observed endpoint. BMA-0028 remains Parked because the required main/custodian seams are staged BMA-0003 ownership and live evidence distinguishes neither worker exit nor stale session state. Resume test-first after that ownership is released; no restart workaround or endpoint mutation occurred.

Wave 42 found the BMA-0003 staged set restored at current origin/main and owning both session-recovery seams. BMA-0028 remains Parked; no source, index, endpoint or cadence changed. Resume only from a clean ownership boundary with the focused lifecycle tests.
<!-- SECTION:FINAL_SUMMARY:END -->
