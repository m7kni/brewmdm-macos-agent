---
id: BMA-0047
title: 'Design the tap execution authority, receipt and production-cycle contract'
status: Done
assignee:
  - '@codex'
created_date: '2026-08-24 08:40'
updated_date: '2026-08-24 11:59'
labels: []
dependencies: []
priority: medium
ordinal: 49000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
BMA-0025 took seven independent security BLOCKs across seven waves. Its own stop rule parked tap execution for v1. ROB DECISION 2026-08-24: reopened as a DESIGN PROGRAMME, not an eighth repair of the same implementation.

The seventh verdict (wave 62, BLOCK H3/M2) named what the current shape cannot fix by patching:

1. The permit remains freely constructible rather than bound, through final spawn, to policy, target and freshness authority.
2. Receipt handling can accept an impossible succeeded target state.
3. Restart witnesses bypass the production runCycle.
4. Medium: the empty-label corpus, and incomplete modified-double disclosure.

Every repair so far has treated these as bugs in an existing design. Findings 1 and 3 are properties of the design: an unbound permit and a witness path that is not the production path are structural, so a lane that starts from the current implementation will reach an eighth BLOCK.

This task produces a DESIGN, reviewed before any code. The rejected wave 62 implementation is retained as stash@{1}, stash commit e0cbac11c6c098e3f690ef1c25d038a74d98a7fc, and the wave 29 attempt as stash@{2}. Read them as evidence of what the review rejects; do not resume from them.

Scope boundary: operationtransport.Config.Taps stays unset and no server, release or routing activation happens under this task. Implementation is a separate, later task that this design must be approved before.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 The permit is bound through final spawn to its policy, target and freshness authority, and an unbound or replayed permit is unconstructible rather than merely rejected
- [x] #2 The receipt state machine makes an impossible succeeded target state unrepresentable, rather than validating it away after the fact
- [x] #3 The restart and crash witnesses exercise the production runCycle, with no parallel witness-only path
- [x] #4 The empty-label corpus and modified-double disclosure gaps from the seventh verdict are answered in the design, not deferred to implementation
- [x] #5 The design names precisely which of the seven waves' findings it closes structurally and which remain implementation obligations
- [x] #6 An independent security review returns a non-BLOCK verdict on the DESIGN before any implementation task is commissioned
- [x] #7 No production code, no operationtransport.Config.Taps change, no server routing and no release ride along with this task
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [x] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Wave 63 design-only: derive a new permit, receipt-state, and production-runCycle contract from the seven rejected attempts; answer the empty-label and modified-double gaps; map structural closures versus implementation obligations; obtain an independent non-BLOCK security review before any later implementation task is commissioned.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Wave 63 design landed as docs/tap-execution-authority-receipt-cycle-design.md in commit 127feaa. Independent verdict SECURITY: WARN: the design is non-BLOCK and requires no design change before landing. Implementation notes: mint LiveTapLaunchIntent only on the initial durable transition; classify child completion rather than posix_spawn return as success; check both freshness clocks in the final synchronous pre-spawn step. Scripts/check.sh completed successfully with 'complete repository gate passed'. No production source, tap routing, server route, or release changed.

STASH AUDIT 2026-08-24. The rejected tap implementations this design must read as evidence carry files that `git stash show` does not list, because both stashes were made with `-u` and untracked files live in a third parent:

- `stash@{3}` = wave62 BMA-0025 seventh repair (`e0cbac11c6c098e3f690ef1c25d038a74d98a7fc`). Untracked parent `39ca3079c06d` is an EMPTY tree — no hidden files. Its `stash show` listing is complete.
- `stash@{4}` = wave29 tap attempt. Untracked parent `43a2a842bd12` holds FOUR files invisible to `stash show`:
  - `Sources/BrewMDMMacOSProcess/TapOperationContainmentAdapter.swift`
  - `Sources/BrewMDMMacOSProcess/TapOperationJournal.swift`
  - `Sources/BrewMDMMacOSProcess/TapOperationJournalWorker.swift`
  - `Tests/BrewMDMMacOSProcessTests/TapOperationJournalTests.swift`

The journal and its worker are the part the reviews kept blocking, so a design that reads only `stash show` would be reasoning about the rejected work without having seen its core. Read them with `git show stash@{4}^3:<path>`.

Stash indices shift as stashes are pushed and popped. Address these by their stash COMMIT sha, or re-derive the index from `git stash list` before using it.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Done in 127feaa: authority/receipt/production-cycle design completed, independently reviewed SECURITY: WARN (non-BLOCK), and full Scripts/check.sh passed. Implementation remains a later separately commissioned task.
<!-- SECTION:FINAL_SUMMARY:END -->
