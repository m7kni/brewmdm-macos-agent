---
id: BMA-0061
title: Least-privilege managed brew access design
status: To Do
assignee: []
created_date: '2026-08-24 18:48'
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
