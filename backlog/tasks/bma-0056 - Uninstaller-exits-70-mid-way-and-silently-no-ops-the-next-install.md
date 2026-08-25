---
id: BMA-0056
title: Uninstaller exits 70 mid-way and silently no-ops the next install
status: Parked
assignee: []
created_date: '2026-08-24 18:48'
updated_date: '2026-08-25 11:26'
labels:
  - installer
milestone: m-3
dependencies: []
priority: high
type: bug
ordinal: 58000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
On any endpoint where the agent has actually run, the uninstaller (Installer/brewmdm-uninstall) exits 70 after restoring recorded Homebrew ownership but before clearing installer state - so the machine is left half-uninstalled and, worse, the NEXT install silently no-ops against the leftover state; recovery is manual state surgery. Recorded as a known trap in this repo's AGENTS.md with no open task until now. Reproduce on a lab endpoint, fix the exit path so uninstall completes ownership restoration AND state clearance atomically enough that a rerun converges, and make the uninstaller idempotent - running it twice must be safe and loud, not silent.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 The failing exit path is reproduced and its cause recorded on this task
- [ ] #2 Uninstall completes fully on an endpoint that has run the agent, and a subsequent install proceeds normally, proven on a lab endpoint
- [ ] #3 Running the uninstaller twice is safe and reports clearly both times
- [ ] #4 The AGENTS.md trap entry is updated to point at the fix
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
WAVE 66 DEPENDENCY PARK, 2026-08-25. The strict Lane I order is BMA-0045 -> BMA-0046 -> BMA-0056 -> BMA-0041. BMA-0046 could not start because both macos26 and macos27 lack the mandatory fixed runtime directory and the declared Release A order provides no authorised pre-BMA-0046 package install. No BMA-0056 source, test, release, uninstall, or endpoint mutation occurred. Concrete resume boundary: resolve BMA-0046 live-readback/release ordering, complete BMA-0046 and release the endpoints, then reproduce the exit-70 half-uninstall on one lab endpoint before changing the uninstall path.

WAVE 67 PARK. Not started because BMA-0046 first-host activation stopped at the missing runtime-directory transition on macos26. The strict chain did not advance. Resume only after BMA-0046 telemetry identifies and repairs the optional command-path reconciliation failure, Release B activates successfully on macos26 and then macos27, and both lab endpoints are released.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Wave 66: Parked before implementation behind the strict BMA-0046 predecessor. Resume only after BMA-0046 completes and releases a lab endpoint; first action is the live exit-70 reproduction required by AC1.

Wave 67: Parked unstarted behind BMA-0046 first-host live failure; no source, package or uninstall mutation occurred.
<!-- SECTION:FINAL_SUMMARY:END -->
