---
id: BMA-0028
title: Recover device sessions after live stage re-enrollment
status: Parked
assignee: []
created_date: '2026-08-17 07:30'
updated_date: '2026-08-17 07:40'
labels: []
milestone: wave39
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
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Wave 39 evidence: macos26 has one active generation-1 key and exactly three consumed device-session challenges, all ending at 06:26:10.925889 UTC; it created no further challenge through 07:40:12 while its daemon PID 66619 stayed running. macos27 on the same build created 57 consumed challenges through 07:39:55 and fetched revision 2. Source mapping places the recovery path in BrewMDMEnrollmentCustodian session acquisition and its long-running worker callers. Those files are currently part of the explicitly preserved, security-blocked BMA-0003 live-worktree WIP, and restarting macos26 would also destroy BMA-0010's no-restart evidence. No source or endpoint state was changed. Resume after BMA-0003 ownership is released or from an isolated clean integration lane, beginning with a failing lifecycle test rather than a restart workaround.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Parked at a concrete ownership and evidence boundary: macos26 has minted no post-enrollment session since 06:26 UTC, but the likely custodian/worker seam is owned by preserved BMA-0003 WIP and restarting the endpoint would invalidate the active proof. Resume with an isolated failing lifecycle test after that ownership is released.
<!-- SECTION:FINAL_SUMMARY:END -->
