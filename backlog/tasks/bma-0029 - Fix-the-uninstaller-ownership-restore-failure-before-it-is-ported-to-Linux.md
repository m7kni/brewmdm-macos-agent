---
id: BMA-0029
title: Fix the uninstaller ownership-restore failure before it is ported to Linux
status: To Do
assignee: []
created_date: '2026-08-17 09:15'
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
