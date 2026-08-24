---
id: BMA-0059
title: Blocking-process detection and deferral on the endpoint
status: To Do
assignee: []
created_date: '2026-08-24 18:48'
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
