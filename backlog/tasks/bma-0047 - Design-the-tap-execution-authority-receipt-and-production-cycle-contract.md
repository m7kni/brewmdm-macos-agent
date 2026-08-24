---
id: BMA-0047
title: 'Design the tap execution authority, receipt and production-cycle contract'
status: To Do
assignee: []
created_date: '2026-08-24 08:40'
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
- [ ] #1 The permit is bound through final spawn to its policy, target and freshness authority, and an unbound or replayed permit is unconstructible rather than merely rejected
- [ ] #2 The receipt state machine makes an impossible succeeded target state unrepresentable, rather than validating it away after the fact
- [ ] #3 The restart and crash witnesses exercise the production runCycle, with no parallel witness-only path
- [ ] #4 The empty-label corpus and modified-double disclosure gaps from the seventh verdict are answered in the design, not deferred to implementation
- [ ] #5 The design names precisely which of the seven waves' findings it closes structurally and which remain implementation obligations
- [ ] #6 An independent security review returns a non-BLOCK verdict on the DESIGN before any implementation task is commissioned
- [ ] #7 No production code, no operationtransport.Config.Taps change, no server routing and no release ride along with this task
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->
