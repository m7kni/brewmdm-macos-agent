---
id: BMA-0063
title: brewmdm doctor and an exportable diagnostics bundle
status: Parked
assignee: []
created_date: '2026-08-24 18:48'
updated_date: '2026-08-28 15:33'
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
- [x] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Wave 69 Lane Q source phase:
1. Trace the existing diagnostics bundle/status interfaces and define a doctor result model around observable local checks only; omit TCC/FDA until BMA-0062 ships a detector.
2. Add the doctor CLI parsing, named results, and non-zero failure behaviour with focused unit coverage.
3. Expose doctor results through the owned native/app diagnostics presentation where the existing bundle contract permits, without widening collection or privacy scope.
4. Run focused diagnostics tests; leave installed-host, two-host free-space, daemon proxy/PAC, and TCC/PPPC proof for post-Release-A activation.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
PREMISE CONFIRMED, verified 2026-08-25. Sources/BrewMDMCLI/BrewMDMCLI.swift:6-13 parses exactly one subcommand - BrewMDMCLICommand.parse throws unless arguments == ["status"]. There is no doctor and no export-diagnostics. The app's Diagnostics pane (BrewMDMStatusView.swift:590-650) and BrewMDMNativePresentation.diagnosticText are a flat joined-string field dump, not a bundle export.

NO PROTOCOL CHANGE: doctor checks and bundle export are local CLI, app and daemon behaviour.

TWO SEQUENCING FACTS. First, the TCC/FDA grant-state self-check depends on BMA-0062 shipping the detection function; drop that one check or order this after it, and do not invent a parallel detector. Second, this COLLIDES WITH BMA-0060 on Sources/BrewMDMApp/BrewMDMStatusView.swift and BrewMDMNativePresentation.swift - one lane must own both.

Release needed: PARTIALLY. Bundle assembly, secret-exclusion filtering, exit codes and pass/fail predicates are unit-testable against mocked subsystem state. But daemon-running-and-enrolled, containment-executor-launchable, Homebrew-reachable and control-plane-reachable are only meaningfully proven against a real launchd-managed daemon, so full AC satisfaction needs at least one lab pass.

Wave 67 doctor and diagnostics source landed at af6f0488e1ce1fc12a60978db5675d2aca449526 with focused CLI, presentation and secret-exclusion tests; exact-head CI 32835240003 succeeded. Parked because the lab endpoints were not released for a launchd-managed production-path run, so daemon/enrollment/executor/Homebrew/control-plane checks and non-zero failure behavior are not live-proven. Resume by running doctor and exporting/inspecting the bundle on one released installed endpoint.

WAVE 68 SOURCE CORRECTION, 2026-08-25. Audit found the literal AC2 was absent despite the prior tracker claim: the CLI rejected export-diagnostics and the app only copied a status string. Added one bounded text support artifact from both CLI and app with status, applied policy revision, component/runtime versions, recent closed-vocabulary agent events at the configured diagnostics level, and an explicit closed exclusion list for secrets, credentials, identifiers, policy/package contents, raw command output, user data, environment values and arbitrary paths. The app presents the save panel before collection, performs collection/write off the main actor, and reports write failure; component versions not observable from a surface are labelled not-supplied. RED was missing command/types; focused GREEN after CodeRabbit repairs: CLI export 1/1, app privacy 1/1. Full gate, exact-head CI and installed-host CLI/app export proof remain unproven.

WAVE 69 LANE Q SOURCE CONFIRMATION, 2026-08-26. Current main already contains AC1 source from 5c1129b: fixed `doctor` parsing and executable routing, six closed named checks (daemon/enrolment, policy trust, containment executable, PATH shim, Homebrew and control-plane check-in) and non-zero exit when any check fails. It deliberately omits the TCC/FDA check: BMA-0062 still owns and has not shipped the detector.

Focused validation observed: `swift test --filter BrewMDMCLITests --no-parallel` passed 11 tests, including fixed command parsing and `doctor reports every named check and exits non-zero on any failure`. No full gate or installed-host proof ran. Release A can carry the existing source; post-activation work remains the real installed-host doctor/bundle run.

Wave 70 installed-host partial proof on macos26: brewmdm doctor passed all six currently shipped checks and exited 0; CLI export-diagnostics exited 0 and produced the bounded sanitized bundle. The installed 0.3.38 bundle still rendered policy revision-id unavailable. Test-first source repair in BrewMDMCLI and BrewMDMApp now unwraps outer BMDMPTS2 framing, verifies the digest and record length, then reads inner BMDMPS02 tag 8 while rejecting trailing/malformed records. RED was captured in both focused suites; GREEN was CLI 12/12 and app 22/22 with git diff --check clean. No full Scripts/check.sh, CodeRabbit, commit, CI, release, app GUI export, or installed proof of the repaired reader yet. Resume by integrating/reviewing the four source/test files, include them in a permitted package release, and re-prove revision-id live; AC1 finalization also waits for the task DoD gate.

Wave 70 integration landed the framed policy-trust reader repair at f38f303534b7523d022be3eb2998b69bd66dbc40; complete Scripts/check.sh passed and exact-head CI 33048239118 succeeded. CodeRabbit had no diagnostics finding. No authorized package remains to install this repair because BMA-0056 blocked Release A and Release B remains reserved. Resume with a later authorized package, then re-prove the repaired revision-id on an installed host and exercise the app GUI export; AC1 also remains incomplete until the BMA-0062 TCC/FDA detector exists.

Wave 71 post-release proof did not run. Both hosts remain on 0.3.38-wave69.1dc51a8-test, whose installed diagnostics report revision-id: unavailable. Release A carrying f38f303 was prohibited by BMA-0056 SECURITY BLOCK. Resume only after an independently ALLOWed Release A is installed, then run doctor and bundle on both hosts and record the revision-id parser readback.

Wave 72 post-release proof parked: Release A runs 33111185421 and 33111852569 both failed before signing/artifact creation because the signing runner could not connect to OpenBao. No 0.3.39 package exists, so neither host could run the installed repaired revision reader, doctor, or diagnostics bundle. Resume after a later authorised signed package carrying f38f303/its successor is installed; run doctor and CLI bundle on both hosts and record a non-unavailable policy revision ID. The TCC/FDA doctor check still depends on BMA-0062.

Wave 73 dependency park: Release A installed on macos26 but its first product uninstall exited 70 at service-account-removal. Per the first-host stop rule, doctor and diagnostics-bundle proof ran on neither host; macos27 was untouched. Resume only after BMA-0056 is repaired, a separately authorised package completes the strict macos26 lifecycle and then macos27, and the written host release is issued. Then run doctor and export/inspect the diagnostics bundle on both released hosts.

Wave 73: skipped again on both hosts. macos26 has no services loaded after the failed uninstall and macos27 was deliberately untouched under the first-host stop rule, so neither could run doctor or a diagnostics bundle. Depends on BMA-0056 completing a full host lifecycle first.

Wave 75 installed-host read-only proof on macos26 (0.3.42-wave75.2cd4233-test): /usr/local/bin/brewmdm doctor emitted all six shipped named checks and exited 1. FAIL daemon-running-and-enrolled (daemon did not reply enrolled); FAIL policy-trust-state-present (trusted policy unavailable); PASS containment-executor-launchable, path-shim-intact, homebrew-reachable, and control-plane-reachable. This proves per-check output and non-zero failure behavior; it is not a green doctor result. /usr/local/bin/brewmdm export-diagnostics exited 0 and exposed status, applied-policy, versions, recent-agent-logs, and the full closed exclusion list. The live bundle reported connection connected, state enrolled-not-converging, revision-id unavailable, and test build variant. No host mutation, app GUI export, or TCC/FDA detector proof occurred. Keep parked: BMA-0062 is still required for the TCC/FDA check, and the policy revision remains unavailable while the endpoint is not converging.

Wave 75 CodeRabbit evidence correction: AC1 was checked although the required TCC/FDA grant-state check is deliberately absent pending BMA-0062’s detector. The macos26 doctor run proved the six shipped named checks and non-zero failure behaviour only; it did not prove the required seventh check. AC1 is therefore unchecked. Keep the task Parked: resume after BMA-0062 supplies the detector, then prove the TCC/FDA result and the complete doctor contract on an installed endpoint.

ROOT-THREAD NOTE 2026-08-28. The wave 75 report describes this as receiving 'partial read-only evidence' and remaining Parked, which the tracker confirms (3/4, AC1 open). Recording the blocker plainly so it is not re-derived: the doctor contract cannot be completed until BMA-0062 supplies the TCC/FDA grant-state detector. The live doctor run exiting 1 on an installed host is evidence that per-check output and non-zero failure behaviour work; it is not a green doctor result and must not be recorded as one.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Wave 67: Parked after source, bundle/privacy tests, documentation and CI. Resume with one installed-host doctor and bundle run.

Wave 70 proved the shipped six-check doctor and CLI bundle live on macos26 and landed the framed revision reader at f38f303 (CI 33048239118). Parked before installed repaired-reader and app GUI proof because no authorized release remained; the TCC/FDA doctor check still depends on BMA-0062.

Wave 71: Parked behind the uncut Release A; installed-runtime doctor/bundle proof remains unproven.
<!-- SECTION:FINAL_SUMMARY:END -->
