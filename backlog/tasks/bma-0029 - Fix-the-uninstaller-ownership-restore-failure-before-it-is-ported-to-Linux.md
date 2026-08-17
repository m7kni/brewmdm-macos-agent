---
id: BMA-0029
title: Fix the uninstaller ownership-restore failure before it is ported to Linux
status: Parked
assignee: []
created_date: '2026-08-17 09:15'
updated_date: '2026-08-17 16:55'
labels:
  - v2
  - bug
milestone: m-2
dependencies: []
type: bug
ordinal: 29000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Phase 0 of the v2 Linux programme (BMC-0044). **Live macOS defect and a hard prerequisite for the Linux ownership work.**

## The defect

The shipped uninstaller `exit 70`s on any endpoint that has run. It fails **after** restoring Homebrew ownership but **before** clearing state, so the next install is a silent no-op and the endpoint has to be reset by hand.

## Why it blocks the Linux programme

D8 settled that the Linux agent chowns the Homebrew prefix to a `brewmdm` service account, exactly as macOS does — enforcement is not possible without it. The ownership traversal code is pure POSIX and should port nearly as-is, which means **porting it as-is also ports this defect onto a second platform.** Fixing it once here is strictly cheaper than fixing it twice.

The reversal path matters more on Linux than macOS, because D7 settled on a prefix pinned at enrolment rather than a fixed constant, so the uninstaller cannot assume a hardcoded path to restore.

## Related

`BrewMDMHomebrewOwnership` holds the traversal (`DarwinHomebrewOwnershipMigrationSystem`, currently keyed to the `/opt/homebrew` fixed prefix). Sequence this before the shared-core extraction so the fix lands once in the shared code rather than in two copies.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 The uninstaller completes with exit 0 on an endpoint that has run, proven on a real lab endpoint rather than a fresh one
- [ ] #2 Ownership restore and state clearing are ordered so that a failure in either leaves the endpoint reinstallable rather than silently wedged
- [ ] #3 A reinstall immediately after an uninstall succeeds and enrols, rather than being a silent no-op
- [ ] #4 The failure path is covered by a test that exercises the real uninstaller script, not a reimplementation of its logic
- [ ] #5 The restore path does not assume a hardcoded prefix, so it remains correct once the prefix is pinned per device
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Wave 41: implement the resumable uninstall and real transformed-script failure matrix only after BMA-0003 releases the shared installer/package wiring paths.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Wave 41 mapping found direct overlap with the still-staged BMA-0003 change in Installer/brewmdm-uninstall, Package.swift, and Packaging/test-package-skeleton.sh. The lifecycle ordering defect is real, but mixing it into the security-blocked endpoint-log index would destroy lane ownership. Concrete resume boundary: after BMA-0003 is either landed or removed from the index, add test-first post-ownership-restore failures for account removal, identity-key removal and state removal; preserve exact-prefix/read-back safety; prove immediate uninstall retry and reinstall with the actual transformed script, then run the serial Swift gate and live endpoint acceptance.
<!-- SECTION:NOTES:END -->
