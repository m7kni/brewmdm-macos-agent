---
id: BMA-0075
title: >-
  Signing runners have no /opt/homebrew/bin on PATH, so the release deploy-key
  preflight cannot run gh
status: In Progress
assignee: []
created_date: '2026-08-31 10:20'
updated_date: '2026-08-31 10:50'
labels:
  - ci
dependencies: []
priority: high
type: bug
ordinal: 82000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
The release-package workflow's 'Verify private dependency deploy-key registrations' step calls `gh api` to list read-only deploy keys on brewmdm-protocol and brewmdm-agent-core. It fails with `gh: command not found`, exit 127, on the brewmdm-signing runners.

gh IS installed on mbp14 at /opt/homebrew/bin/gh. The cause is PATH: none of /opt/brewmdm-ci/runner-1/.env, runner-2/.env or runner-3/.env sets PATH, so the runner process inherits a launchd PATH that excludes /opt/homebrew/bin. Each .env currently carries only HOME and DEVELOPER_DIR.

Proven on run 33381728187, runner mbp14-1-1788171470, group macos-mbp14, 2026-08-31. The step immediately before it - Mint deploy-key preflight token - SUCCEEDED on that run, so this is the only thing now standing between a dispatch and a signed package. It blocks BMA-0073 AC4, BMC-0141 AC5 and BMA-0050 AC1.

Three candidate fixes, deliberately not chosen here because two of them touch shared or policy-gated surfaces and are Rob's call:

1. Add PATH to each runner .env. Smallest diff, but it is SHARED CI config on a host that runs every m7kni macOS job, and setting PATH in .env REPLACES the inherited value rather than extending it, so the full list must be written correctly or unrelated jobs break. If taken, append /opt/homebrew/bin rather than prepending it, so it cannot shadow the Xcode toolchain that DEVELOPER_DIR pins.
2. Export PATH inside the existing run: block of that one step. Scoped to the release workflow and to one step, changes no workflow structure, and is the least likely to disturb anything else - but release-package.yml is gated by Scripts/check-release-workflow-policy.sh, which asserts heavily on step ordering, permissions and secrets, so the gate must be re-run.
3. Replace `gh api` with `curl` against the REST API. Removes the host dependency entirely and is the most robust, but is the largest change to a policy-gated release workflow.

Recommendation is 3 long-term and 2 to unblock now, but this needs an explicit decision before any of them lands.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 The deploy-key preflight step resolves and executes gh (or its replacement) on a brewmdm-signing runner, proven by a dispatch reaching 'deploy-key preflight passed' for all three target/consumer pairs
- [x] #2 The chosen fix is stated with its reason, and if runner .env was changed, the full PATH written is recorded here and confirmed not to shadow the DEVELOPER_DIR toolchain
- [x] #3 Scripts/check-release-workflow-policy.sh passes if release-package.yml was modified
- [ ] #4 A dispatch proceeds past the preflight to a signed, notarised, stapled artifact
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 just check
- [ ] #2 just --fmt --check
<!-- DOD:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
FIXED 2026-08-31 at 2a4e3d3, root thread, on Rob's explicit authorisation.

Option 2 taken: export PATH inside the existing run: block of the 'Verify private dependency deploy-key registrations' step. Shared runner .env is UNTOUCHED.

Why this shape rather than the other two:
- It is the only `gh` use in release-package.yml, and `--jq` is gh's own, so no separate jq dependency exists and no other step needed the same fix. A per-step fix is therefore complete, not partial.
- PATH is APPENDED, not prepended, so nothing can shadow the Xcode toolchain that DEVELOPER_DIR pins.
- A `command -v gh` guard was added, so a future PATH regression reports a named cause instead of a bare exit 127. That is what made the original failure slow to attribute.
- Changing /opt/brewmdm-ci/runner-*/.env would have replaced the inherited PATH wholesale across all three runners and every m7kni macOS job on that host, and would have needed a runner restart.

All three policy suites pass: Scripts/check-release-workflow-policy.test.sh, check-ci-policy.test.sh, check-package-policy.test.sh, each exit 0. Note the bare scripts take three path arguments and exit 1 when called without them; run the .test.sh wrappers, not the scripts.

PROVEN on run 33383255112: step 3 'Mint deploy-key preflight token' success, step 4 'Verify private dependency deploy-key registrations' SUCCESS, then steps 5, 6 and 7 checked out the repository and BOTH private dependencies. Those checkouts are the substantive proof that the deploy keys the preflight verifies actually work.

AC4 stays open until a dispatch yields a signed, notarised, stapled artifact. The run is still executing the repository gate at time of writing. Option 3 - replacing `gh api` with curl to remove the host dependency entirely - remains the better long-term shape and is NOT done.

EVIDENCE BASIS for AC1, stated precisely. The three 'deploy-key preflight passed' lines were NOT read directly - GitHub does not serve job logs while a run is in progress, and run 33383255112 was still executing. AC1 is ticked on the step's terminal conclusion of success, which is sound: the run: block sets `set -euo pipefail` and require_pair exits 1 on any missing registration, so the step cannot conclude success unless all three target/consumer pairs matched. Steps 5, 6 and 7 then checked out the repository and both private dependencies, which independently corroborates it.

Re-read the log once the run completes and replace this with the three literal lines if any doubt remains.
<!-- SECTION:NOTES:END -->
