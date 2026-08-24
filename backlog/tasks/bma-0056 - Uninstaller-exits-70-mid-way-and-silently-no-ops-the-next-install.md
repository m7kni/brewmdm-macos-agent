---
id: BMA-0056
title: Uninstaller exits 70 mid-way and silently no-ops the next install
status: To Do
assignee: []
created_date: '2026-08-24 18:48'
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
