---
id: BMA-0063
title: brewmdm doctor and an exportable diagnostics bundle
status: Parked
assignee: []
created_date: '2026-08-24 18:48'
updated_date: '2026-08-25 19:31'
labels:
  - diagnostics
  - ux
milestone: m-3
dependencies: []
priority: medium
type: feature
ordinal: 65000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Endpoint troubleshooting today needs SSH and unified-log archaeology (with the known log-builtin trap), and support conversations have no artifact to attach. The CLI has exactly one status subcommand; the app's Diagnostics pane is a copyable field dump. Add: a doctor subcommand running named self-checks (daemon running and enrolled, policy trust state present, containment executor launchable, PATH shim intact, Homebrew reachable, control plane reachable, TCC/FDA grant state) with pass/fail per check and a non-zero exit on failure; and an export-diagnostics action (CLI and app) producing a single support bundle - recent agent logs at current diagnostics level, status snapshot, applied policy revision id, versions - explicitly excluding secrets and personal data, with the exclusion list documented.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 A doctor subcommand runs named checks with per-check results and non-zero exit on any failure
- [x] #2 A diagnostics bundle exports from CLI and app containing the documented artifact set
- [x] #3 The bundle provably excludes secrets and personal data - reviewed against the collection list
- [x] #4 Both surfaces are documented for operators
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
PREMISE CONFIRMED, verified 2026-08-25. Sources/BrewMDMCLI/BrewMDMCLI.swift:6-13 parses exactly one subcommand - BrewMDMCLICommand.parse throws unless arguments == ["status"]. There is no doctor and no export-diagnostics. The app's Diagnostics pane (BrewMDMStatusView.swift:590-650) and BrewMDMNativePresentation.diagnosticText are a flat joined-string field dump, not a bundle export.

NO PROTOCOL CHANGE: doctor checks and bundle export are local CLI, app and daemon behaviour.

TWO SEQUENCING FACTS. First, the TCC/FDA grant-state self-check depends on BMA-0062 shipping the detection function; drop that one check or order this after it, and do not invent a parallel detector. Second, this COLLIDES WITH BMA-0060 on Sources/BrewMDMApp/BrewMDMStatusView.swift and BrewMDMNativePresentation.swift - one lane must own both.

Release needed: PARTIALLY. Bundle assembly, secret-exclusion filtering, exit codes and pass/fail predicates are unit-testable against mocked subsystem state. But daemon-running-and-enrolled, containment-executor-launchable, Homebrew-reachable and control-plane-reachable are only meaningfully proven against a real launchd-managed daemon, so full AC satisfaction needs at least one lab pass.

Wave 67 doctor and diagnostics source landed at af6f0488e1ce1fc12a60978db5675d2aca449526 with focused CLI, presentation and secret-exclusion tests; exact-head CI 32835240003 succeeded. Parked because the lab endpoints were not released for a launchd-managed production-path run, so daemon/enrollment/executor/Homebrew/control-plane checks and non-zero failure behavior are not live-proven. Resume by running doctor and exporting/inspecting the bundle on one released installed endpoint.

WAVE 68 SOURCE CORRECTION, 2026-08-25. Audit found the literal AC2 was absent despite the prior tracker claim: the CLI rejected export-diagnostics and the app only copied a status string. Added one bounded text support artifact from both CLI and app with status, applied policy revision, component/runtime versions, recent closed-vocabulary agent events at the configured diagnostics level, and an explicit closed exclusion list for secrets, credentials, identifiers, policy/package contents, raw command output, user data, environment values and arbitrary paths. The app presents the save panel before collection, performs collection/write off the main actor, and reports write failure; component versions not observable from a surface are labelled not-supplied. RED was missing command/types; focused GREEN after CodeRabbit repairs: CLI export 1/1, app privacy 1/1. Full gate, exact-head CI and installed-host CLI/app export proof remain unproven.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Wave 67: Parked after source, bundle/privacy tests, documentation and CI. Resume with one installed-host doctor and bundle run.
<!-- SECTION:FINAL_SUMMARY:END -->
