---
id: BMA-0089
title: Repin the shared core before the version-ceiling product protocol cut
status: Done
assignee:
  - '@loop192'
created_date: '2026-10-20 00:04'
updated_date: '2026-10-20 20:38'
labels: []
dependencies: []
references:
  - /Users/rob/repos/brewmdm/brewmdm-agent-core/docs/dependency-pinning.md
  - >-
    /Users/rob/repos/brewmdm/brewmdm-control-plane/codex/loop190/PIN-REVIEW/return.md
priority: high
type: chore
ordinal: 96000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Loop190 full macOS gate at de20c2b exposed an unsatisfiable SwiftPM graph: product direct protocol794fe759 conflicts with selected core27685ea9 embeddingc9b7197e. Existing direct-only twelve-path pin is not landable. The frozen dependency-pinning contract requires a matching validated immutable core release before product pinning. Q190-3 holds the missing root core-gate/release authority; do not substitute local paths, alter identity or weaken equality checks. Source work is on the existing macOS board, never a new core board. BMC-0097 (per-package version ceilings) remains the consuming product task.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 A validated immutable core release embeds the selected protocol794fe759 and preserves ordinary package/build-policy checks and both build variants.
- [x] #2 The macOS product selects that exact core coordinate and matching direct protocol at every manifest, lock, CI, release and policy site, with canonical SwiftPM identities and a resolvable graph.
- [x] #3 Root-authorised complete core and product gates and exact-SHA hosted CI pass before dependent source is accepted; no publication is attempted without the named gate/release grant.
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [x] #1 just check
- [x] #2 just --fmt --check
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Loop191 Q190-3: root now authorised complete core/product gates and immutable releases. Decouple from blocked facts-v2 Node gate: core v0.1.12 embeds already-published794fe759, then product direct794 plus exact matching core SHA/tag at all live pin sites. Preserve canonical identities, existing URL and variants; no consumer-enforcement claim. Later facts-v2 may take another authorised lockstep.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Loop190drain: Q3shared-corefullgate/source+immutable-release authority UNGRANTED, selectedcore27685ea9 embedsoldc9b vsdirect794. No newcore/localpath/release/graphbypass. IndependentBMA0088probeff0d85a source/fullgate/CIall8DoneONLY, nomatchingprotocolgraph/productconsumeracceptance. Resumeexplicitcoreauthority thenvalidatedimmutablecore->matchingproductpin+rootgate. Finalcloseout /Users/rob/repos/brewmdm/brewmdm-control-plane/codex/closeout-2026-10-19-loop190.md.

Loop191 core8dfb729 full Scripts/check.sh both variants passed, guarded REVIEW2 PASS, hostedCI5/5green, immutable v0.1.12 tagged/pushed. Product504e4601 literal graph prepared; full mac gate not started after log-redirection wrapper form was denied, Q191-4 explicit bare invocation awaiting owner. No product compilation/enforcement acceptance.

Loop192 exact retained12file patch bda9970d unchanged after full native gate71d76f9b EXIT0. Fresh guarded REVIEW1 PASS; dependency/literal wiring CodeRabbit skipped. Source ab7d9d6 plus preserved board history composed clean d3f398da, final full gate0edfd504 EXIT0 including all Swift suites/both variants/package skeleton/release metadata/signers; exact unchanged d3f398da pushed. Canonical identities remain protocol and brewmdm-agent-core. Exact-SHA hosted CI watcher45e62a56 active; no AC3/Done yet. This validates graph794fe759/corev0.1.12 only, not facts-v2 or ceiling execution. No manual release/publication contract guessed.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Delivered source ab7d9d6 in pushed composed d3f398da, matching direct protocol794fe759 and immutable core8dfb729/v0.1.12 at all twelve manifest/lock/CI/release/policy sites. Canonical identities preserved; escaped stale-core-tag fixture repaired without weakening checker. Full retained and exact clean composed gates passed both variants/package skeleton; exact product CI39492230628 all8 jobs successful; prior core CI39390709310 all5 successful. Fresh guarded review PASS; CodeRabbit skipped pure dependency/literal wiring. This qualifies compilation/graph only, not facts-v2 or ceiling enforcement. Existing test skips remain skips.
<!-- SECTION:FINAL_SUMMARY:END -->
