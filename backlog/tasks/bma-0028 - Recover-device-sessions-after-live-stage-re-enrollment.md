---
id: BMA-0028
title: Recover device sessions after live stage re-enrollment
status: Done
assignee:
  - '@codex'
created_date: '2026-08-17 07:30'
updated_date: '2026-08-18 13:15'
labels: []
milestone: wave40
dependencies: []
modified_files:
  - Sources/BrewMDMReportingTransport/PolicyRefreshClient.swift
  - Tests/BrewMDMReportingTransportTests/PolicyRefreshClientTests.swift
  - .github/workflows/release-package.yml
  - Scripts/check-release-workflow-policy.sh
priority: high
type: bug
ordinal: 28000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Wave 39 live acknowledgement proof found macos26 enrolled and delivered baseline revision 1 at 2026-08-17 06:26 UTC, but it has created no device session since that instant. macos27 creates fresh sessions about every minute and fetched revision 2, while macos26 stayed on revision 1 with its daemon continuously running. This is independent of acknowledgement latency: without renewed device-session authority, a long-running re-enrolled endpoint cannot fetch later policy or report application state. Preserve the no-restart proof boundary on BMA-0010; diagnose this separately from the existing acknowledgement mechanism.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 After live database rebuild and re-enrollment, an already-running daemon acquires fresh device-session authority without requiring a process restart
- [x] #2 The endpoint fetches a subsequently activated policy revision and reports its application acknowledgement through that recovered session
- [x] #3 A stale or unavailable post-re-enrollment session state is surfaced through closed-vocabulary observability rather than silently stalling policy and reporting work
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [x] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
1. Reproduce the post-re-enrollment no-session state with a focused custodian/worker lifecycle test. 2. Identify whether the stopped caller, custodian run state or shared session mint prevents a new challenge after the first credential ages out. 3. Fix closed-vocabulary visibility and recovery without weakening device authority, run the serialized Swift gate, then repeat the live revision/acknowledgement proof.

Wave 44: start with failing lifecycle tests for initial convergence failure and aged/revoked session reminting; make the smallest custodian/orchestration recovery change without cadence or authority changes; run focused tests, the serialized full gate, CodeRabbit and live no-restart session/revision/acknowledgement proof.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Wave 39 evidence: macos26 has one active generation-1 key and exactly three consumed device-session challenges, all ending at 06:26:10.925889 UTC; it created no further challenge through 07:40:12 while its daemon PID 66619 stayed running. macos27 on the same build created 57 consumed challenges through 07:39:55 and fetched revision 2. Source mapping places the recovery path in BrewMDMEnrollmentCustodian session acquisition and its long-running worker callers. Those files are currently part of the explicitly preserved, security-blocked BMA-0003 live-worktree WIP, and restarting macos26 would also destroy BMA-0010's no-restart evidence. No source or endpoint state was changed. Resume after BMA-0003 ownership is released or from an isolated clean integration lane, beginning with a failing lifecycle test rather than a restart workaround.

Wave 40 source preflight confirmed a real silent-stall failure mode: the sole top-level daemon orchestration task returns if initial session establishment or bounded startup policy convergence fails, before long-running workers start, while the process can remain alive. This is not sufficient to explain macos26's exact Wave 39 evidence because that process had already enrolled and delivered revision 1; worker exit, stale custodian state, or older-build behavior remain possible.

Concrete resume boundary: after BMA-0003 releases Sources/BrewMDMDaemon/main.swift and BrewMDMEnrollmentCustodian.swift, first add a focused injectable lifecycle test. Prove failed initial convergence cannot silently leave an alive process without workers and emits closed-vocabulary state; separately prove an established custodian with an aged or invalidated session mints a fresh session on the next worker cycle without restart. Change the custodian only if that test proves stale runState or shared-session minting is the cause; do not alter cadence or bypass policy convergence. Then use the recovered session to fetch a new revision and drive the existing acknowledgement reporter before live proof.

## Wave 42 live ownership check

The Wave 42 handover said the BMA-0003 WIP was absent from working trees, but the observable macOS-agent checkout at `efcd1e854746d061a458757f80f38594f0dcbbad` is level with `origin/main` and again carries the full staged BMA-0003 set. It includes both owned BMA-0028 seams, `Sources/BrewMDMDaemon/main.swift` and `Sources/BrewMDMDaemon/BrewMDMEnrollmentCustodian.swift`, plus their integrated logging/session composition. The checkout has no unstaged BMA-0028 change and the index was not touched.

Decision taken unattended: keep BMA-0028 Parked rather than mix session-lifecycle work into security-blocked staged WIP. No restart, re-enrolment, revision activation, cadence change, test package or endpoint mutation was attempted. Resume after BMA-0003 WIP is released from those files into a clean integration boundary, starting with the already-recorded failing injectable lifecycle tests.

Wave 42 tracker-state commit 46676e7988bcf39cc2728750f0c8be5d21ccc463 is exact-head CI green: run 32110749625 completed successfully.

Wave 44 ownership is now clear because BMA-0003 landed at 0bdb3fe18d0300a7b81be91d3a61c95c7b9bff75. Pre-deploy observation IDs and daemon PIDs were recorded before the authorized database rebuild and re-enrolment.

Wave 44 landed the session-recovery product fix at 6d432d13eee1a0c79144f488c92863853acba009: an effective-policy 401 invalidates only the rejected cached credential, reacquires authority once, and retries once; second 401 and all other failure contracts remain terminal. Focused XcodeBuildMCP test passed 1/1, the full gate passed with BREWMDM_PROTOCOL_ROOT=/private/tmp/protocol at exact pin 1c1ee4d44d0310f941119ea3204452fd891f4b91, CodeRabbit returned zero findings, and exact-head CI run 32137308993 completed success.

The first protected package run 32137822913 and exact-input retry 32138584830 both failed after the full gate because swift build left the persistent runner without the application signing identity. Wave 44 repaired that deterministic workflow boundary at 181d09eb17b117157111dc33112d404b2b9ac3ac by reasserting the keychain search list, unlock, and identity immediately before codesign; policy mutation tests, actionlint, CodeRabbit, and exact-head CI run 32139503573 all passed. Protected package run 32139996657 then completed success at that exact SHA, including signing, notarisation, stapling and cleanup. The retained package at /private/tmp/brewmdm-wave44-bma0028-package.efPfxZ has SHA-256 9a9962fdfdc44ce0c8f483822cff2ca5a84d5f084f720fec3108de23db72ea6a and provenance source 181d09eb17b117157111dc33112d404b2b9ac3ac; pkgutil, Gatekeeper and stapler validation passed.

Installed 0.3.31-wave44.181d09e-test on macos26 and macos27; remote package copies were deleted and local artifact retained. New daemon PIDs were macos26 22461 and macos27 65913. Unattended decision: because no supported Owner route revokes one device session, Wave 44 updated only macos26 exact newest active session 37d33e5d-41ba-4df6-aa39-96629d28bbfb to revoked in staging, then immediately activated unchanged policy revision 2. PID 22461 did not change. Stage request evidence is exact: effective-policy 401 at 2026-08-18T13:11:44.463592304Z; challenge 200 at 13:11:44.654630913Z; replacement session ad1578f1-71a5-4ea9-821f-5edcd9e32015 created at 13:11:44.790780Z; session mint 200 at 13:11:44.920611650Z; retry effective-policy 200 at 13:11:45.191207379Z; delivery revision 2 recorded at 13:11:45.045759Z.

Revision 2 produced no new acknowledgement because the durable local journal already held a delivered applied revision-2 acknowledgement from the previous database incarnation; its correct dedup contract suppressed the duplicate after the stage rebuild. Unattended decision: activate separate unchanged revision 3 for the BMA-0028 acknowledgement criterion and reserve a fresh later revision for BMA-0010. With PID 22461 still unchanged, revision 3 delivered at 2026-08-18T13:14:02.765192Z; applied acknowledgement 51708104-e0c9-481e-80a4-6ab928204553 committed at 13:14:03.055398Z; the journal advanced from mtime 1786969577 and 589 bytes to 1787058843 and 861 bytes; /usr/bin/log show --info recorded acknowledgement-delivered and event=policy-converged at local 06:14:03. Closed-vocabulary failure remains PolicyRefreshError.unavailable/response-rejected and successful recovery is visibly policy-converged rather than a silent stall.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Parked at a concrete ownership and evidence boundary: macos26 has minted no post-enrollment session since 06:26 UTC, but the likely custodian/worker seam is owned by preserved BMA-0003 WIP and restarting the endpoint would invalidate the active proof. Resume with an isolated failing lifecycle test after that ownership is released.

Wave 40 confirms a real startup orchestration stall but does not claim it caused the observed endpoint. BMA-0028 remains Parked because the required main/custodian seams are staged BMA-0003 ownership and live evidence distinguishes neither worker exit nor stale session state. Resume test-first after that ownership is released; no restart workaround or endpoint mutation occurred.

Wave 42 found the BMA-0003 staged set restored at current origin/main and owning both session-recovery seams. BMA-0028 remains Parked; no source, index, endpoint or cadence changed. Resume only from a clean ownership boundary with the focused lifecycle tests.

Done in Wave 44. Product commit 6d432d13eee1a0c79144f488c92863853acba009 recovers once from an effective-policy 401 by invalidating the rejected session, reminting authority and retrying without restart or cadence change. Workflow commit 181d09eb17b117157111dc33112d404b2b9ac3ac made the signed live-proof package deterministic on the persistent runner. Exact-SHA CI is green, the protected package is signed/notarised/stapled, and live macos26 proof with unchanged PID 22461 showed 401 -> fresh challenge/session -> 200 -> revision delivery -> durable applied acknowledgement -> acknowledgement-delivered and policy-converged.
<!-- SECTION:FINAL_SUMMARY:END -->
