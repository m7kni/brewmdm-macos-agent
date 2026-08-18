---
id: BMA-0029
title: Fix the uninstaller ownership-restore failure before it is ported to Linux
status: Parked
assignee: []
created_date: '2026-08-17 09:15'
updated_date: '2026-08-18 13:15'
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

Wave 44 reconciled this task against current source and durable task history before editing. The stated live defect is stale: BMA-0020 records the exact shipped exit-70 wedge fixed and live-proven at 9366d704a0ae2addf4158dd49f503641d624dbd2, with the later bounded OpenDirectory read-back repair at d5f0ae0bef789a2e680447173fa8c0945337adfd. Current BrewMDMInstallLifecycleTests.reinstallRepairsInterruptedUninstall proves that a reinstall after interrupted account removal recreates the service identity and remigrates ownership rather than silently no-oping. Current Installer/test-brewmdm-uninstall.sh transforms and executes the real production script, preserves lifecycle failure before removal, and rejects a deliberately fail-open lifecycle mutant. The full repository gate has repeatedly exercised that harness. Re-implementing ACs #2 and #4 would duplicate an already-landed repair and create a second contract.

The genuine remaining gap is AC #5: ownership core still deliberately binds to /opt/homebrew in DarwinHomebrewOwnershipMigrationSystem and HomebrewOwnershipMigration, while the future Linux contract requires a prefix pinned per device at enrollment. That is not a three-file uninstaller patch. It needs a design that persists an immutable exact prefix in install/enrollment provenance, validates and descriptor-opens it without symlink or traversal ambiguity, threads it through install, restore, uninstall, package generation and reinstall recovery, and defines the shared-core boundary before Linux extraction. Unattended decision: PARK rather than guess this cross-platform authority contract or claim package proof for source that does not exist. Concrete resume boundary: commission and approve the pinned-prefix provenance/shared-core design with exhaustive file ownership; then implement it test-first, dispatch a signed notarised test package from the resulting exact SHA, and prove AC #1 and #3 by real uninstall/reinstall on a populated lab endpoint. The Wave 44 package predates any such code and is not evidence for it.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Parked in Wave 44 at a corrected design boundary. The exit-70/reinstall wedge and real-script failure harness were already fixed under BMA-0020, so no duplicate source change was made. Resume only after the per-device pinned-prefix provenance and shared ownership-core contract is commissioned; then require a signed exact-SHA package and populated-endpoint uninstall/reinstall proof before checking the remaining ACs.
<!-- SECTION:FINAL_SUMMARY:END -->
