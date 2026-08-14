---
id: BMA-0024
title: 'Close false-pass gaps in containment, WebSocket and packaging test evidence'
status: Done
assignee: []
created_date: '2026-08-14 15:50'
labels:
  - historical
dependencies: []
ordinal: 24000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
## What was built and why

Two test-evidence-fidelity issues, both about a check that could pass while proving nothing about
production behavior.

## #65 — scheduled containment tests do not prove durable reservation or immediate pre-state refusal

**Status disagreement in the record, not reconciled here:** the file header records this issue as
closed 2026-08-14, but the only recorded comment (2026-08-13) states the issue "remains open" pending
the fenced coordinator boundary — no completion evidence for the two required test additions is
present in the record captured here. Commit `86b174c` covers adjacent test-fidelity repairs only
(real acknowledgement-journal restart/rejection tests, scheduled state-collection and
invocation-gate refusal tests) and does not itself close this issue's own scope.

**Trap/false-pass, precisely:** `ScheduledOperationRunner`'s test returned `.executedContained`
directly (`Tests/BrewMDMMacOSProcessTests/HomebrewContainmentScheduledInvocationTests.swift:275`),
bypassing production's mandatory durable report reservation
(`Sources/BrewMDMMacOSProcess/HomebrewContainmentCoordinator.swift:904`) and its immediate pre-state
equality check (`:718`) — so scheduled reconciliation tests could pass in a state where production
must actually refuse before mutation.

**Negative result:** Wave 31 did not attempt the fix because the coordinator source and adjacent
tap-seam paths were "fenced behind retained Wave 30 stashes" — a blocker, not a decision not to do
it.

No production behaviour change was implied or authorised by this issue — test-only scope.

## #66 — prove production WebSocket close terminates the Foundation task and session

Closed — replaced a same-tick task-state assertion (unreliable) with real `URLSession`
completion/invalidation callback proofs for both cancel and non-cancel close modes. Commit
`d9adea2`.

**Trap/false-pass, precisely named:** a same-tick assertion of `task.state` immediately after
`resume()` and close is **not** reliable evidence — even in the corrected investigation, `task.state`
was observed as neither `.canceling` nor `.completed` right after close (Foundation's WebSocket task
lifecycle is asynchronous), so absence of a stable observation there proves neither presence nor
absence of the termination effect. The fix required choosing an observable production effect other
than a same-tick state check: completion delegate, cancellation callback, session invalidation
callback, or a bounded eventual-state wait.

**Trap:** the first mutant-kill attempt for the production close code was itself too permissive and
passed against a broken mutant. It had to be tightened — forcing `finishTasksAndInvalidate()` to
`invalidateAndCancel()` failed the pending task and two stop callbacks — before it correctly
distinguished the real implementation from the mutant.

**Fix behaviour proven:** `close(cancelPendingTasks: true)` — held pending work completes with
`NSURLErrorCancelled`, session invalidates. `close(cancelPendingTasks: false)` — held pending work
completes/succeeds before invalidation, no new work accepted afterward. No product or protocol change
was required — this was purely a test-fidelity fix.

Condensed from GitHub issues #65, #66; originals at docs/history/issues/0065.md,
docs/history/issues/0066.md.
<!-- SECTION:DESCRIPTION:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Closed a WebSocket-close test-fidelity gap by replacing an unreliable same-tick task-state assertion with real URLSession callback proofs (#66); a companion scheduled-containment test-fidelity issue's completion status is contradicted between its file header (closed) and its only recorded comment (remains open, blocked on a fenced coordinator boundary) and is carried here as an unreconciled disagreement rather than resolved silently (#65). Issues #65, #66.
<!-- SECTION:FINAL_SUMMARY:END -->
