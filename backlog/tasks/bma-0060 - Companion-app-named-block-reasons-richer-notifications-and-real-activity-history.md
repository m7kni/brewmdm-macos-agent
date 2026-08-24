---
id: BMA-0060
title: >-
  Companion app: named block reasons, richer notifications and real activity
  history
status: To Do
assignee: []
created_date: '2026-08-24 18:48'
labels:
  - app
  - ux
milestone: m-3
dependencies: []
priority: high
type: feature
ordinal: 62000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Three end-user gaps in the companion app, all previously design-flagged: (1) when policy blocks or containment fails, the user sees a technical enum string (blockingReason.rawValue) or 'did not say why' - never 'docker was blocked by your organisation's policy; ask your admin'; (2) notifications fire on exactly two triggers (enrollment approved, compliance flip) - nothing for a completed install/removal on the user's machine, a self-service request decision, or an update applied; (3) activity shows at most one active plus one most-recent completed operation - no bounded history (the design gap the redesign left open). Fix all three: human-readable reason strings composed from policy context where the daemon has it, notification coverage for the events a user actually cares about (respecting the existing opt-in), and a bounded persistent operation history in the Activity view. Update the first-run copy to name the four fixed read-only commands per the recorded design amendment.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 Policy blocks and containment failures render a human-readable reason naming the package and the policy source where available
- [ ] #2 Notifications cover install/removal completion on the device, request decisions, and applied agent updates, each individually opt-out
- [ ] #3 Activity shows a bounded persistent history of operations across app restarts
- [ ] #4 First-run copy names the four fixed read-only commands, closing the recorded amendment
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->
