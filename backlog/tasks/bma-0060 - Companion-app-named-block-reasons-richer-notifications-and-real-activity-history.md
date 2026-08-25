---
id: BMA-0060
title: >-
  Companion app: named block reasons, richer notifications and real activity
  history
status: Done
assignee: []
created_date: '2026-08-24 18:48'
updated_date: '2026-08-25 11:26'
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
- [x] #1 Policy blocks and containment failures render a human-readable reason naming the package and the policy source where available
- [x] #2 Notifications cover install/removal completion on the device, request decisions, and applied agent updates, each individually opt-out
- [x] #3 Activity shows a bounded persistent history of operations across app restarts
- [x] #4 First-run copy names the four fixed read-only commands, closing the recorded amendment
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [x] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
PREMISE CORRECTION, verified 2026-08-25: two of the four gaps are already closed.

AC3 activity history is ALREADY SHIPPED. BrewMDMDaemonStatusSnapshot carries operationHistory: [BrewMDMDaemonOperationSummary] (Sources/BrewMDMXPC/DaemonStatusXPC.swift:167), bounded to 100 entries by the protocol-defined CompanionAppRuntimeLimitsV1.operationHistoryEntryCount, populated daemon-side and persisted to a private JSON file by HomebrewRemoteOperationJournal.swift:798 so it survives app restarts, exposed as BrewMDMStatusViewModel.completedOperations:329-331, and already rendered in a History GroupBox at BrewMDMStatusView.swift:471-489 under accessibilityIdentifier brewmdm-operation-history. Verify against the amendment record, then tick rather than build.

AC4 first-run copy appears satisfied too: Sources/BrewMDMApp/BrewMDMFirstRun.swift:111-124 already names all four fixed read-only commands.

The two REAL gaps: (1) per-operation failures expose only a bare state enum - BrewMDMDaemonOperationState in DaemonStatusXPC.swift:82-90 is offered/running/succeeded/failed/cancelled/expired/denied with no reason text or policy-source attribution on BrewMDMDaemonOperationSummary:101-116, and operationPresentation at BrewMDMStatusView.swift:984-988 maps the bare state to generic copy, so there is no named-reason path. Daemon-level blocking already does have human strings via blockingHero at BrewMDMNativePresentation.swift:293-320. (2) BrewMDMNotificationTransition.notifications at BrewMDMNotifications.swift:110-135 fires on exactly two transitions, awaitingApproval-to-enrolled and any compliance change - nothing for operation completion, self-service decisions or applied updates.

NO PROTOCOL CHANGE: DaemonStatusXPC.swift defines the daemon-to-companion XPC contract locally; no BrewMDMDaemonOperationSummary or BrewMDMDaemonBlockingReason reference exists in brewmdm-protocol. Both real gaps are unit-testable transformation logic and need no release.

COLLIDES WITH BMA-0063 on Sources/BrewMDMApp/BrewMDMStatusView.swift and BrewMDMNativePresentation.swift. One lane must own both tasks.

Wave 67 completed the two real gaps while retaining the already-shipped bounded persistent history and four-command first-run copy. Named block reasons and individually controlled completion, decision and update notifications landed at af6f0488e1ce1fc12a60978db5675d2aca449526; focused app, notification and view-model tests plus exact-head CI 32835240003 succeeded.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Wave 67: Done. Named failure presentation and the missing notification classes landed; persistent activity and first-run command copy were verified as already shipped.
<!-- SECTION:FINAL_SUMMARY:END -->
