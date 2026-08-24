---
id: BMA-0045
title: Relocate the PATH-shim handoff runtime directory under a safe fixed parent
status: Parked
assignee:
  - '@codex'
created_date: '2026-08-23 21:44'
updated_date: '2026-08-24 16:29'
labels:
  - path-shim
  - security
dependencies: []
references:
  - BMA-0044
priority: high
type: task
ordinal: 47000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
The PATH-shim activation path currently provisions /private/var/run/brewmdm, while /private/var/run is root:daemon 775 on stock macOS. A daemon-group process can rename the handoff directory, and the lifecycle correctly rejects that group-writable ancestor. Move the socket to a dedicated fixed runtime directory under a safe parent without weakening the invariant, reusing the service HOME or root-only installer state, or making the PATH shim available in this task.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 The fixed runtime directory and socket path are frozen under a parent whose complete ancestor chain is owner-verified, free of set-ID bits, and neither group- nor other-writable before the leaf is created or trusted
- [ ] #2 The runtime leaf is descriptor-provisioned and read back with exact owner, service group, and mode; symlinks, pathname substitution, unexpected ownership, set-ID bits, or unsafe parent modes fail closed
- [ ] #3 Install lifecycle, daemon receiver, and unprivileged observer use one identical socket pathname, with no stale /private/var/run/brewmdm producer or consumer
- [ ] #4 The non-root daemon can bind and drain the socket, and an unprivileged observer can send the fixed bounded record without gaining directory mutation authority
- [ ] #5 Unsafe runtime-path state degrades shim status to unavailable and cannot fail package installation or alter native brew execution
- [ ] #6 Existing /private/var/run/brewmdm state receives an explicit install, upgrade, and uninstall disposition without following or trusting substituted paths
- [ ] #7 Production-root filesystem coverage exercises the actual fixed ancestor chain rather than only an injected temporary root
- [ ] #8 The task leaves the PATH shim inert: no successful native probe, paths.d activation, or first-live activation is part of this increment
- [ ] #9 No protocol, credential, root-helper, signing, cask, or package-operation HOME authority changes
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Wave 63: choose and justify a dedicated fixed runtime parent with a safe complete ancestor chain; add production-root coverage first; relocate every lifecycle, receiver, and observer socket consumer; define safe old-state install/upgrade/uninstall handling; keep the shim inert; run focused coverage, security review, the repository gate, and exact-head CI before live readback.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Wave 63 independent security verdict: SECURITY BLOCK. (1) Legacy retirement compares the writable-parent pathname and opened inode only before cleanup; it needs final descriptor-relative pathname/inode readback plus a race-focused substitution test, or a disposition that does not claim the pathname retired. (2) The root trust anchor itself is not metadata-validated, so the complete ancestor proof excludes slash; validate the root descriptor and add unsafe injected-root rejection coverage. (3) The socket access test uses one identity and therefore does not prove service bind plus unrelated-observer send while create, rename, and unlink fail; add a root-capable distinct-identity integration check. (4) Production first-install resolves the service UID/GID while constructing the filesystem before install creates the account, outside the optional-shim failure-open boundary; defer lookup or contain it after account creation and cover the production composition. The full Scripts/check.sh run was stopped after the BLOCK and had already shown the immutable Package.resolved identity being rewritten by SwiftPM; that generated drift was restored and no pin changed.

Wave 64: BLOCK C0/H1/M0/L0. The safe runtime relocation made the existing successful native-probe activation path reachable, violating the inert-only increment: paths.d activation could occur. AC1-AC7 were proven locally; AC8 and AC9 remain unsatisfied, and the full gate/CI were not run for these unlanded bytes. WIP is preserved in stash bc323d432ead989692cfdcaa76dc3d6f7cbfa9ce; its hidden third parent exists and is empty. Resume by separating relocation from activation so relocation deactivates paths.d and records inert/unavailable status, then obtain a fresh SECURITY verdict before any landing or live readback.

## DECISION D2 — Rob, 2026-08-24: relocation stays strictly inert

Wave 65 scope is **relocation only**. The increment must:

- deactivate `paths.d` and record inert/unavailable shim state as part of relocating, rather than
  leaving the pre-existing successful-probe activation branch merely unreached;
- keep **all** successful-probe activation authority in BMA-0046, with none of it reachable from
  this task's code path.

Option 2 (combining relocation and activation behind a new security plan) was considered and
**rejected**: it removes exactly the isolation AC8 exists to provide.

**AC1-AC7 are ticked but NONE of that code is in `main`.** The proof was local only; the bytes live
in stash `bc323d432ead989692cfdcaa76dc3d6f7cbfa9ce` (its hidden third parent exists and is EMPTY,
so `^3` carries nothing and every changed file is in the ordinary tracked diff — 8 files, 846
insertions). Read the ticks as "proven locally against unlanded bytes", not as landed behaviour. If
the reworked increment changes any AC1-AC7 surface, re-prove that criterion; do not inherit the tick.

Sequence is unchanged and strict: this task lands first, then BMA-0046, then BMA-0050-0054. Rob's
standing authorisation for the first-live PATH activation on macos26/macos27 remains attached to
BMA-0046, not to this task.

WAVE 65 PRE-FLIGHT PARK, 2026-08-24. The preserved patch was inspected by commit identity before application. It necessarily modifies Tests/BrewMDMDaemonTests/BrewCommandObservationReceiverTests.swift and Tests/BrewMDMDaemonTests/BrewMDMInstallLifecycleTests.swift, while the binding wave-65 ownership map assigns all Tests/ exclusively to lane 4. BMA-0045 is security-critical and the wave also requires test-first, so applying only source or dropping the two regression tests would be a false pass. No stash was applied; the worktree and index remain clean, and stash bc323d432ead989692cfdcaa76dc3d6f7cbfa9ce remains preserved with an empty hidden third parent. AC1-AC7 were unchecked because their proof is against unlanded stash bytes, not main. Concrete resume boundary: explicitly grant these two named Tests/ files to the source chain (and keep lane 4 off them), or rescope the acceptance proof before re-commissioning. Lanes 2-4 remain dependency-parked.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Parked after SECURITY BLOCK; no source landed. Resume from named stash 'wave63 BMA-0045 SECURITY BLOCK runtime relocation' and repair all four findings together before a fresh independent verdict. Lane 3 must not start until this task lands, exact-head CI is green, and live runtime-directory readback succeeds.
<!-- SECTION:FINAL_SUMMARY:END -->
