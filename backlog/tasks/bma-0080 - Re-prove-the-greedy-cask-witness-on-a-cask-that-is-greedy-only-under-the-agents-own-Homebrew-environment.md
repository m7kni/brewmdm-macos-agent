---
id: BMA-0080
title: >-
  Re-prove the greedy cask witness on a cask that is greedy-only under the
  agent's own Homebrew environment
status: Done
assignee: []
created_date: '2026-09-09 16:57'
updated_date: '2026-09-09 18:44'
labels: []
dependencies: []
priority: high
type: bug
ordinal: 87000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Wave 102's positive hardware proof reached the greedy branch only because a fixture brew.env set HOMEBREW_NO_UPGRADE_AUTO_UPDATES_CASKS=1 on the guest. The daemon never sets that variable: MacOSHomebrewProcessRunner.swift:297-325 builds the Homebrew environment and it is absent, and the ordinary inventory query at line 122 is a bare brew outdated --json=v2.

Consequence, from source. requiresGreedyCaskArtifactEvidence at HomebrewContainmentCoordinator.swift:2805 gates on !preEntry.isOutdated && preEntry.isOutdatedGreedy. Under Homebrew 6.0.22 defaults an auto_updates cask carrying a concrete version IS in the ordinary outdated list, so preEntry.isOutdated is true, the .includeSelfUpdating branch short-circuits at line 2781 into ordinaryUpgradeCompleted, and the repaired greedy branch is never entered for that class at all. Wave 102's own native readback records exactly this: the ordinary query initially included the fixture cask, and only after setting the variable did ordinary output become "casks": [].

So the Amethyst 0.24.2 to 0.24.3 proof exercised the code path correctly but under an entry condition production does not produce. Both guests have since been confirmed clean of brew.env at /opt/homebrew/etc/homebrew, ~/.homebrew and ~/.config/homebrew, so the proof is not reproducible as recorded.

The branch's real production input is a version :latest cask - uncomparable, therefore never ordinarily outdated and permanently greedily outdated, which is precisely !isOutdated && isOutdatedGreedy. For that shape isOutdatedGreedy never clears, so the postcondition at line 2784 is always true and the launch-bound witness alone decides the outcome. That is the contract BMA-0079 asserts, and it is provable without any fixture configuration.

Rob's decision 2026-09-09: keep BMA-0079 Done, re-open BMA-0062 AC1/AC4 and BMA-0078 AC4 as provisional and re-prove against a cask that is greedy-only under DEFAULT Homebrew.

No release dispatch is needed. macos26 already carries the installed 0.3.51-wave102.7d3ccf8-test build that produced the original evidence.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 The set of cask shapes that actually satisfy !isOutdated && isOutdatedGreedy under the daemon's own Homebrew environment is determined empirically and written down, with the queries and their raw output
- [x] #2 A genuine upgrade of such a cask produces status=changed from the executor's own launch-bound witness and outcome executed-contained, with no brew.env, no HOMEBREW_NO_UPGRADE_AUTO_UPDATES_CASKS and no added tap in place
- [x] #3 An induced no-op on the same cask produces status=unchanged and a non-success outcome, from the same witness
- [x] #4 BMA-0062 AC1/AC4 and BMA-0078 AC4 are resolved in one direction against that evidence, or explicitly left provisional because the check was not attempted
- [ ] #5 If no cask shape reaches the branch under default Homebrew, that is reported as the finding and the branch's reachability is raised as a design question rather than worked around with a fixture
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [x] #1 just check
- [x] #2 just --fmt --check
<!-- DOD:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Wave 103 live closure, 2026-09-09. On macos26, installed agent 0.3.51-wave102.7d3ccf8-test and Homebrew 6.0.22 ran with empty managed Homebrew settings, no brew.env at any prohibited location, no HOMEBREW_NO_UPGRADE_AUTO_UPDATES_CASKS, and no added tap. Raw default-environment inventory was version latest, ordinary casks [], greedy casks [kitty@nightly], proving the production shape !isOutdated && isOutdatedGreedy.

Genuine operation 46029840-afa3-4b09-9dec-fd47ff7ec976 returned executor witness status=changed, pre SHA-256 64978a8f9e0ba72cc9191a75cfdecd8136402ab1a12ea85e8e2527f983f77aa7, post SHA-256 8a3817ec7c2e64a211334f496e4df0eea73163ec1f4390c9871e0592b1072823, outcome executed-contained, and server target succeeded. Induced no-op 8b4af1f5-4102-46e3-9410-7b4061ceab9b returned status=unchanged with identical pre/post 8a3817ec7c2e64a211334f496e4df0eea73163ec1f4390c9871e0592b1072823, outcome execution-failed-contained, and server target failed.

Final host readback restored kitty 0.48.2 at inode 918524 with marker 0d2009f766b04cec4388f891d85995813191c5d578da7c42b85a70ded274c802; populated application settings, Dock entry, login item and granted daemon FDA remained preserved. The daemon was restarted and running. Full just check and just --fmt --check passed on unchanged source. AC5 is inapplicable because the default-environment cask shape exists. Evidence: brewmdm-control-plane/codex/wave103-b-* and wave103-authority-ledger.jsonl.
<!-- SECTION:NOTES:END -->
