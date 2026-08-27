---
id: BMA-0059
title: Blocking-process detection and deferral on the endpoint
status: Parked
assignee: []
created_date: '2026-08-24 18:48'
updated_date: '2026-08-27 06:49'
labels:
  - containment
  - ux
milestone: m-3
dependencies: []
priority: high
type: feature
ordinal: 61000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Endpoint half of the control-plane task 'Upgrade safety policy' (BMC-0095). Today a policy-driven upgrade or remediation proceeds regardless of whether the target application is running - killing a developer's active editor costs more trust than the upgrade earns. Against the frozen seam from the paired task: before a mutating operation on a package whose policy names blocking processes, detect whether those processes are running; apply the policied behaviour (defer / notify-then-proceed / proceed); on defer, record a structured deferral the control plane can display and retry on the policy cadence; as a deadline approaches, escalate user-visible notifications through the companion app; after the deadline, proceed at the next opportunity. All detection and any process interaction stays inside the existing containment and privilege model - no new privilege paths.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 A mutating operation on a package with a running blocking process defers, records the deferral, and later converges, proven on a lab endpoint
- [ ] #2 The companion app shows deferral state and escalating notifications as the deadline approaches
- [ ] #3 Post-deadline behaviour applies the upgrade at the next opportunity and records that the deadline forced it
- [ ] #4 No new privilege path or process-kill capability is introduced without explicit policy naming it
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Wave 69 design slice only: freeze the endpoint blocking-process and deferral state model, fail-closed detection behavior, deadlines/quiet hours, reporting seam, exact wave-70 protocol delta, and future-MDM attachment; obtain an independent upgrade-safety review verdict.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Wave 69 Lane K owns only the reviewed design slice. No endpoint implementation, protocol cut, generated binding, pin, release, or installed-host mutation is authorised in this lane.

Wave 69 design draft is brewmdm-control-plane/docs/design/upgrade-safety-policy-and-deferral-contract.md; exact Wave 70 schema/generated work is BMP-0020. No process-kill or new privilege authority is introduced. Live deferral and convergence remain unproven.

Wave 69 independent REVIEW verdict: BLOCK. Restrict terminal transitions to started -> applied|failed, give deadline-blocked-detection-unavailable an outbound re-entry/supersession path, and clarify whether upgradeSafetyStates is an exact 13-state count or an upper bound before another review.

Wave 70 D4 disposition — 2026-08-27

The independent review of the exact upgrade-safety packet returned BLOCK. BMP-0020 records the unresolved findings. No protocol cut, generated binding, pin, endpoint implementation, release, or activation is authorised. Resume only after repairing the design and obtaining a fresh independent ALLOW.
<!-- SECTION:NOTES:END -->
