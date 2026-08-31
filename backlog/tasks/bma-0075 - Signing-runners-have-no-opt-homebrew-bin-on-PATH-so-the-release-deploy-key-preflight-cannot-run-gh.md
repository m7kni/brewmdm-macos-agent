---
id: BMA-0075
title: >-
  Signing runners have no /opt/homebrew/bin on PATH, so the release deploy-key
  preflight cannot run gh
status: To Do
assignee: []
created_date: '2026-08-31 10:20'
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
- [ ] #1 The deploy-key preflight step resolves and executes gh (or its replacement) on a brewmdm-signing runner, proven by a dispatch reaching 'deploy-key preflight passed' for all three target/consumer pairs
- [ ] #2 The chosen fix is stated with its reason, and if runner .env was changed, the full PATH written is recorded here and confirmed not to shadow the DEVELOPER_DIR toolchain
- [ ] #3 Scripts/check-release-workflow-policy.sh passes if release-package.yml was modified
- [ ] #4 A dispatch proceeds past the preflight to a signed, notarised, stapled artifact
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 just check
- [ ] #2 just --fmt --check
<!-- DOD:END -->
