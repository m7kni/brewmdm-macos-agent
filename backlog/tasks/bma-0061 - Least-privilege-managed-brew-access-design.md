---
id: BMA-0061
title: Least-privilege managed brew access design
status: Parked
assignee: []
created_date: '2026-08-24 18:48'
updated_date: '2026-08-24 23:24'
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
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Parked at SECURITY BLOCK H1 before landing. The design and four sized task drafts are preserved in stash 185c99e857d68cae46fa125d85cab8a45fbe81c2; its third parent exists and contains exactly the five untracked files. Resume only after selecting an executable authority model for access grant/revocation, then revise and re-review from scratch. No source, tests, endpoint, release, protocol, pin or generated artifact changed; CodeRabbit was skipped because the attempted work is documentation/tracker-only.
<!-- SECTION:FINAL_SUMMARY:END -->
