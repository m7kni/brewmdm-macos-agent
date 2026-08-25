---
id: BMA-0061
title: Least-privilege managed brew access design
status: Parked
assignee: []
created_date: '2026-08-24 18:48'
updated_date: '2026-08-25 06:54'
labels:
  - security
  - product
milestone: m-3
dependencies: []
priority: high
type: spike
ordinal: 63000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
The category-defining pitch for Homebrew fleet management is not package management - it is letting developers keep brew while the organisation removes local admin. BrewMDM has no answer today: whether a standard (non-admin) user can use brew on a managed Mac is undesigned. Scope the least-privilege story: how standard users get brew CLI access (group-based access control; detecting real human accounts - UID, hidden flags and SecureToken possession are the workable heuristic - versus service accounts); how that interacts with the agent's existing service-account ownership of the prefix and the containment model; what happens on Macs where users remain admins; revocation semantics (the known trap: disabling such a feature must actually revoke granted access). Constraints to design against explicitly: the DDM services-configuration-files surface now manages /etc/sudoers and the shell profiles on managed Macs - anything we write there must detect and defer, not fight; and Homebrew 6 ships as-console-user for MDM-invoked flows - evaluate where it applies. Deliverable: a reviewed design plus sized implementation tasks. No implementation under this spike.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 A reviewed design covers standard-user access mechanics, human-account detection, revocation, and interaction with the existing prefix-ownership and containment model
- [ ] #2 The design states its posture toward the DDM-managed sudoers/profile surfaces and toward as-console-user
- [ ] #3 Implementation tasks are created and sized from the design
<!-- AC:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Wave 66 independent SECURITY design review: BLOCK H1. The draft assigns creation and ongoing membership/revocation of a real OpenDirectory brewmdm-access group to the non-root daemon, but current OpenDirectory mutation is root-guarded through the install lifecycle. The signing-only root helper and no-new-root-path invariants leave no principal capable of applying policy or account-drift changes, so the proposed revocation contract cannot execute. No acceptance criterion is checked and no design or follow-on task is landed.

WIP preserved unstaged in stash SHA 185c99e857d68cae46fa125d85cab8a45fbe81c2. It has hidden third parent fbf2ebcbcaa9fba2c6ab6a3156d9d3af4f7bf4ea containing exactly the untracked design document and BMA-0061.01 through BMA-0061.04 task files; the ordinary tracked diff contains only this task draft state. Resume by applying, never popping, that SHA after architecture authority chooses one boundary: either explicitly commission a bounded privileged principal for the fixed access-group lifecycle, or reject a real local group and freeze a peer-authenticated logical access cohort that needs no root mutation. Revise the document and task split around that decision, then obtain a fresh independent SECURITY verdict because any correction invalidates the BLOCK review.

ROB DECISION 2026-08-25: BOUNDED PRIVILEGED RECONCILER AUTHORISED, and the scope is deliberately wider than this task's access-group need. Rob's reasoning: future generic MDM capabilities (custom scripts and similar imperative actions) will require privileged execution, so the controlled foundation should be built once, now, rather than bolted on per-feature.

This INVALIDATES the wave 66 BLOCK H1 and it also RE-SCOPES the spike. The deliverable is no longer 'a design for group-based brew access'. It is:
  (a) a design for a BOUNDED PRIVILEGED ACTION PRIMITIVE - a narrow privileged principal with an explicit, enumerated, non-extensible action set, provenance on every invocation, rate and blast-radius limits, and an auditable refusal path; and
  (b) the fixed access-group lifecycle as that primitive's FIRST and only initially-enumerated consumer.

Binding constraints on the redesign:
- The signing-only root helper invariant is being opened DELIBERATELY and under bounds. State precisely what the new privileged surface may do and, more importantly, enumerate what it may never do.
- Secure Enclave remains categorically out of scope. That prohibition is separate and is NOT relaxed by this decision.
- The action set must be enumerated and closed, never a generic 'run this' escape hatch. A future MDM custom-script capability must arrive as a NEW reviewed enumerated action, not by widening this one.
- Design against the DDM services-configuration-files surface as the task description already requires: detect and defer, never fight.
- Cross-repo protocol sizing, provenance and broker resource bounds were all called incomplete by the wave 66 review and must be complete this time.

A fresh independent SECURITY verdict is REQUIRED because the correction invalidates the prior review. Apply, never pop, stash 185c99e857d68cae46fa125d85cab8a45fbe81c2 as the starting draft, then revise around the primitive framing.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Parked at SECURITY BLOCK H1 before landing. The design and four sized task drafts are preserved in stash 185c99e857d68cae46fa125d85cab8a45fbe81c2; its third parent exists and contains exactly the five untracked files. Resume only after selecting an executable authority model for access grant/revocation, then revise and re-review from scratch. No source, tests, endpoint, release, protocol, pin or generated artifact changed; CodeRabbit was skipped because the attempted work is documentation/tracker-only.
<!-- SECTION:FINAL_SUMMARY:END -->
