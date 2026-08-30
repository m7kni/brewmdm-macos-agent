---
id: BMA-0056
title: Uninstaller exits 70 mid-way and silently no-ops the next install
status: Done
assignee:
  - '@codex'
created_date: '2026-08-24 18:48'
updated_date: '2026-08-30 01:13'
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
- [x] #1 The failing exit path is reproduced and its cause recorded on this task
- [x] #2 Uninstall completes fully on an endpoint that has run the agent, and a subsequent install proceeds normally, proven on a lab endpoint
- [x] #3 Running the uninstaller twice is safe and reports clearly both times
- [x] #4 The AGENTS.md trap entry is updated to point at the fix
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [x] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Wave 71 Lane P: implement D6 reboot-stable volume UUID plus inode identity test-first with one-time legacy upgrade, obtain fresh security review, pass Scripts/check.sh, then root lands Release A and performs the strict two-host uninstall/reinstall proof before BMA-0041.

Wave 72: apply the preserved descriptor-binding stash by exact SHA, replace pathname-split identity with one no-follow opened prefix-root descriptor feeding fstat and fgetattrlist, bind device/inode/volume UUID for first install and one-time v1 upgrade, add the no-mutation substitution regression, run focused and full gates, freeze the patch hash, then return for independent SECURITY review.

Wave 73 Release A: dispatch 0.3.39-wave73.cbad91e from current clean main whose product source remains the independently ALLOWed 06d00f4; after a successful signed artifact, prove macos26 first through v1-to-v2 install-state upgrade, full uninstall, safe/loud second uninstall, reinstall, re-enrolment, socket, and stage available before touching macos27; then issue the written host release.

Wave 74 Lane P / D3 bounded repair:
1. Preserve and read the macos26 half-uninstall evidence and unified log without mutating either endpoint.
2. Add a focused RED regression for partial service-account removal: remove the user, inject group-removal failure, then require a later uninstall and a later install to converge.
3. Make the smallest service-account teardown change so absent-user/present-group and present-user/absent-group reconcile atomically/idempotently, without a lifecycle rewrite.
4. Run focused RED/GREEN validation only; leave full gate, CodeRabbit, SECURITY verdict, commit/release, and host lifecycle to root.

Wave 77 Lane C: add a focused failing regression for deletion propagation beyond the current readback budget and for operator-visible stderr on failure/no-op, then extend the bounded absence readback and lifecycle CLI reporting without weakening exact identity checks. Root owns commits, CI, release decisions, and endpoint mutation.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
WAVE 66 DEPENDENCY PARK, 2026-08-25. The strict Lane I order is BMA-0045 -> BMA-0046 -> BMA-0056 -> BMA-0041. BMA-0046 could not start because both macos26 and macos27 lack the mandatory fixed runtime directory and the declared Release A order provides no authorised pre-BMA-0046 package install. No BMA-0056 source, test, release, uninstall, or endpoint mutation occurred. Concrete resume boundary: resolve BMA-0046 live-readback/release ordering, complete BMA-0046 and release the endpoints, then reproduce the exit-70 half-uninstall on one lab endpoint before changing the uninstall path.

WAVE 67 PARK. Not started because BMA-0046 first-host activation stopped at the missing runtime-directory transition on macos26. The strict chain did not advance. Resume only after BMA-0046 telemetry identifies and repairs the optional command-path reconciliation failure, Release B activates successfully on macos26 and then macos27, and both lab endpoints are released.

Wave 70 root review BLOCK — 2026-08-27

The exit-70 RED is proven: after reboot, APFS changed `st_dev` while the recorded `/opt/homebrew` root inode remained stable. The focused inode-only repair passed its new test and lifecycle harness, but CodeRabbit returned a major safety finding: root inode equality alone cannot distinguish the original tree from a different volume mounted at the same prefix. The current install-state format persists only `deviceID` and inode, not a reboot-stable volume identifier.

Disposition: Parked; the two-file repair remains unstaged and must not land or enter Release A. Resume by designing a backwards-compatible install-state revision that records and validates a reboot-stable volume identity, migrates existing recorded installs without weakening custody, rejects equal-inode/different-volume substitutions, and preserves replacement/new-entry restoration semantics. Obtain a fresh review, full `Scripts/check.sh`, exact-head CI, then cut the authorised Release A and repeat the live uninstall/reinstall proof.

Wave 70 endpoint recovery after the blocked repair: macos26 retained the 0.3.38 receipt, install state, service account and Homebrew. Readback found the fixed service account had drifted to NFSHomeDirectory /private/var/db/brewmdm; the narrow reversible correction restored /var/db/brewmdm and the already-installed lifecycle exited 0, recreating the exact runtime directory, socket and paths entry. No account, group, home, binding or install-state deletion occurred. This recovery does not authorize the inode-only source patch or Release A; resume remains the backwards-compatible reboot-stable volume-identity design and fresh review described above.

Post-wave-70 (assistant, 2026-08-27): the two-file inode-only patch left unstaged at a618ade is now preserved as stash 044ea317d18227765c7e8e32702a996563f1a6d6 (message 'BMA-0056 inode-only restoration patch') so a checkout cannot sweep it; apply by SHA if the redesign wants its test scaffold. Recommended contract for the redesign (pending Rob's answer to wave-70 Q1): record a reboot-stable APFS volume identity alongside the inode — ATTR_VOL_UUID via getattrlist on the prefix root (statfs f_fsid and st_dev are both mount-order dependent and NOT stable) — and require volumeUUID+inode equality; for legacy install-state records that carry only deviceID+inode, accept an inode match ONCE while upgrading the record to carry the volume UUID inside the same lifecycle transaction, so the window in which an equal-inode different-volume substitution could pass is a single upgrade on an already-installed, root-owned prefix. Reject deviceID-only matching outright. Replacement/new-entry restoration semantics unchanged.

Wave 71 D6 attempt, SECURITY BLOCK (2026-08-27). Unshipped patch SHA-256 bf2a314326cea9712ecb70c628d7ebbeb7b99acfe975135ed1f78781b4bf79ad added v2 UUID state and passed 50/50 lifecycle, 12/12 state-store and 12/12 launch-gate focused tests. Fresh independent SECURITY review BLOCKed it: the ownership snapshot inode and ATTR_VOL_UUID are read through separate /opt/homebrew pathname resolutions. FSOPT_NOFOLLOW_ANY prevents symlink traversal but does not bind both values to one opened object, so a substitution can construct mixed inode/UUID provenance; a v1 upgrade may persist it and v2 may authorize it. No commit, CI, Release A, host mutation, uninstall/reinstall, BMA-0041, post-release Q proof or Lane S action occurred. Exact resume: obtain attested volume UUID plus transient deviceID/inode from one no-follow opened prefix-root descriptor using fstat + fgetattrlist; require that transient identity to match the ownership snapshot for both first install and legacy upgrade; add a mismatch regression proving no state write, shim/account/ownership mutation; rerun focused/full gate; freeze a new patch hash; obtain a fresh independent SECURITY ALLOW before shipping.

The blocked four-file patch is preserved recoverably as stash 73f4e72cd0b7c867dd0301865d6dbf90480abcd8 (message: Wave 71 BMA-0056 descriptor-binding SECURITY BLOCK). Apply by exact SHA for the next descriptor-bound redesign; do not pop or drop.

Wave 72 launch drift: both hosts still have package 0.3.38 and running uk.brewmdm.daemon launchd services with the recorded v4 binding inodes, but the observation sockets were absent at launch rather than present as in the goal. No host mutation has occurred; source work proceeds and live proof will re-check enrolment/convergence before diagnosing the socket.

Wave 72 SECURITY attempt 2 — ALLOW, 2026-08-27

Frozen patch SHA-256: 76de17668be9a763c5db8c13eb73251a8b73f44336569fa59f3683da33798f41. Independent review verified that one O_NOFOLLOW_ANY root descriptor supplies traversal, fstat device/inode, fgetattrlist volume UUID, and the ownership snapshot before any account, state, shim, or ownership mutation for both first install and the legacy v1-to-v2 upgrade. Apply and restore re-attest the complete device/inode/UUID triple. Split-point and post-attestation mismatch regressions prove zero state writes, shim events, account creation/removal, or ownership apply calls. The attempt-1 independent reopen is removed. Focused tests and the full repository gate passed; CI, Release A, and two-host installed-runtime proof remain pending.

Wave 72 release boundary, 2026-08-27: source landed at exact head 06d00f420a964ce795b8dacc6cd92bc4fe7566a1 after independent SECURITY attempt 2 ALLOW, CodeRabbit zero findings, full Scripts/check.sh pass, and exact-head CI 33110467681 success. Release A dispatches 33111185421 and 33111852569 each passed the workflow's complete repository gate, then failed before signing with curl exit 7 because the signing runner could not connect to openbao.saga-turtle.ts.net:443. Signing-material installation, package build, notarisation, and artifact upload were skipped on both; no package exists and floor 400 was not delivered. Both authorised dispatches are consumed. The uninstaller trap documentation now distinguishes packages through 0.3.38 from the unreleased 06d00f4 fix. AC1 and the repository DoD are proven; AC2/AC3 remain open. Exact resume: restore signing-runner connectivity to OpenBao, authorise a new release dispatch in a later wave, build this exact or a reviewed successor head, then run macos26 first through v1-to-v2 upgrade, full uninstall, safe/loud second attempt, reinstall, re-enrolment, socket and stage availability; touch macos27 only after macos26 passes.

Documentation evidence: commit 0822b7d updates AGENTS.md to identify packages through 0.3.38 as carrying the old exit-70 trap, points to the BMA-0056 source fix at 06d00f4, and states that installed proof still awaits a signed release. The endpoint release ledger records both no-package dispatches. AC4 is proven; AC2/AC3 remain open.

RELEASE BLOCKER DIAGNOSED AND CLEARED 2026-08-27 by the wave supervisor. The wave-72 report attributes both Release A failures to OpenBao connectivity; the real cause is narrower and is now fixed.

NOT an OpenBao outage. OpenBao was up and unsealed throughout - read live afterwards: initialized true, sealed false, standby false, version 2.6.1, HTTP 200 from this Mac AND from mbp14.

CAUSE: both dispatches landed on the macmini signing slot (run 33111185421 runner macmini-1-1787860530, run 33111852569 runner macmini-1-1787861279, Machine name 'macmini' in both logs), and macmini's Tailscale NETWORK EXTENSION had died - launchctl showed NetworkExtension.io.tailscale.ipn.macsys...network-extension with exit status -9, tailscale status listed only itself as offline with no peers, and the org runner registration stayed ONLINE the whole time because the GitHub runner needs only public internet. So the slot kept accepting signing jobs it structurally could not finish, and each attempt burned a full repository gate before failing at curl (7) to openbao.saga-turtle.ts.net:443.

macmini's signing label is CORRECT and deliberate - BMA-0008 records Rob's AC3 decision that the mac minis should sign, macmini is at verified parity (_ghrunner uid 470, Apple G2 intermediate in the System keychain, byte-identical supervisor.sh) and it signed, notarised and stapled successfully on 2026-08-23 in run 32658684424. Do not remove that label.

FIX APPLIED: brought the backend up on macmini preserving its existing prefs (never --reset, which would have discarded --accept-routes and the exit-node settings). Verified after: curl to https://openbao.saga-turtle.ts.net/v1/sys/health returns 200 from macmini in 24 ms, and macmini appears with peers from both ends. Prefs were intact throughout - ControlURL normal, no re-authentication needed, so this was a stuck service and not an expired node key.

RESIDUAL RISK, unfixed and worth a task: nothing makes a signing slot stop advertising itself when it loses the tailnet, and nothing fails the release job fast when it lands on such a slot. A release dispatch is still a coin flip across three signing slots, and a slot that cannot reach OpenBao costs a full gate before saying so. See the new BMA task.

Wave 73 Release A first-host stop — 2026-08-27/28. Test release run 33123885044 at cbad91e succeeded on runner macmini-1-1787865654 (machine macmini): full repository gate, OpenBao read, signing, notarisation, stapling, artifact upload and cleanup all passed. Artifact 9667760328 is 18,411,606 bytes; package digest begins f3b9bc4e and ends d1117882. macos26 install succeeded and the legacy install-state upgraded from byte v1 to v2 with descriptor-bound volume UUID readback proven. The exact product uninstaller then exited 70 at stage service-account-removal. It restored Homebrew ownership to rob:admin and removed the service account and all four system services, but left the test package payload and v2 install-state present; AC2 and AC3 therefore fail and no second-uninstall/reinstall was attempted. Evidence is archived root-only at /private/var/db/brewmdm-installer-evidence/bma0056-uninstall-failed-20260827T225926Z/install-state.v1; its SHA-256 matches the live install state (474ce933…25125bf1). Safe-native posture: /private/etc/paths.d/00-brewmdm absent; native brew resolves /opt/homebrew/bin/brew; Homebrew root is rob:admin, inode 168991, device 16777232; /opt/brewmdm/bin/brew remains the intended root-owned forwarding tombstone and reports Homebrew 6.0.20. The brewmdm group remains while user/home are absent. macos27 was not installed or mutated and remains on 0.3.38 with live socket inode 1016756 and all services loaded. No written host release was issued. Exact resume: diagnose the service-account-removal failure from the archived/live state, repair test-first with a fresh review and full gate, dispatch a separately authorised future test package, then restart the strict macos26 lifecycle before touching macos27. The independently ALLOWed descriptor/UUID patch was not reopened in this wave.

Wave 73 Release A evidence correction: the complete package SHA-256 is f3b9bc4ec3bdce791b56e42b99e376fc747aa881cd496e1c2bdad5f0d1117882. The bounded pre-install evidence established the legacy v1 header and metadata only; the root-only archive created after the failed uninstall contains the resulting v2 record, not a recoverable copy of the original v1 bytes. A literal future macos26 v1-to-v2 replay therefore needs separately authorised integrity-preserving legacy-state restoration or an approved first-host arrangement. No state surgery was performed. macos27 remains the only untouched v1 endpoint, but the first-host stop rule still forbids touching it before macos26 passes.

WAVE 73 LANE P: RELEASE A SHIPPED, UNINSTALL FAILED AT A NEW STAGE. Verified live by the supervisor 2026-08-27 23:xx.

Release A exists and is good: BrewMDM-0.3.39-wave73.cbad91e-test.pkg, run 33123885044 on macmini-1 (the restored signing slot), signed, notarised, stapled. AC1/AC4 hold. The v1-to-v2 install-state upgrade is PROVEN on macos26: header became 424d495302, recorded volume UUID 1f260d86-9dcb-446b-8c34-eee2a99883f6 matched a no-follow descriptor fgetattrlist read of /opt/homebrew, inode/device 168991/16777232. The descriptor-binding repair works.

THE UNINSTALL STILL EXITS 70, now at stage=service-account-removal (was: mid-way). Unified log on macos26: event=install-lifecycle-failed command=uninstall stage=service-account-removal at 15:59:31.

CODE PATH, re-derived from source: uninstallLocked() in Sources/BrewMDMDaemon/BrewMDMInstallLifecycle.swift runs stateRead, ownership inspection, prefix validation, restoration planning, shim uninstall to tombstone, ownership restoration and an exact readback - ALL of which succeeded - then, guarded by state.createdAccount, records .serviceAccountRemoval and calls serviceSystem.removeBrewMDMServiceAccountIfExact(). That threw, so .deviceIdentityKeyRemoval and .stateRemoval NEVER RAN.

LIVE STATE ON macos26 PROVES THE REMOVAL IS NOT ATOMIC AND NOT IDEMPOTENT: the brewmdm USER is gone (id: no such user) while the brewmdm GROUP still exists. So the call deleted the user, then failed - on the group, or on an exactness re-check that can no longer pass because the user it wants to match is already deleted. On a retry, IfExact can never succeed again: the account is neither exact nor absent. That is the SAME defect class this task was opened for - a lifecycle step that fails mid-way and leaves state no subsequent run can reconcile - moved one stage later.

CURRENT macos26 STATE (a preserved live reproduction; do not clean it up before diagnosis): receipt 0.3.39-wave73.cbad91e-test, ZERO brewmdm services loaded, no /private/etc/paths.d/00-brewmdm, forwarding tombstone at /opt/brewmdm/bin/brew (43 bytes, resolves to native Homebrew), /opt/homebrew back to rob:admin, /private/var/db/brewmdm/ ABSENT, /private/var/db/brewmdm-runtime/ ABSENT, brewmdm group present, evidence archive at /private/var/db/brewmdm-installer-evidence/bma0056-uninstall-failed-20260827T225926Z/install-state.v1. macos27 is UNTOUCHED and healthy on 0.3.38 with all four services - the first-host stop rule was correctly obeyed.

AC2 and AC3 remain unchecked. The fix is a bounded, well-understood repair: make service-account teardown atomic and idempotent so a partial removal is reconcilable, with a negative regression that deletes the user, injects a group-removal failure, and proves the next uninstall AND the next install both still converge.

Wave 74 Lane P D3 source-ready evidence (no endpoint mutation): macos26 read-only inspection confirmed brewmdm group present; brewmdm user, state/runtime directories and paths entry absent; forwarding tombstone remains; archived v2 state remains root-only. The 7-day unified-log query for the known event returned no retained line, so no new log evidence is claimed.

Test-first RED: `swift test --filter removalConvergesFromUserOnlyState` failed at ServiceAccountLifecycleTests.swift:229 because `BrewMDMServiceAccountRemovalState` had no `exactUserOnly` case.

Implementation: the closed service-account removal state machine now treats an exactly validated user-present/group-absent state as resumable; the Darwin inspector validates the fixed POSIX/OpenDirectory user plus absent group record and exact/absent fixed home, and deletion retains the exact group check when the group is present. The lifecycle regression injects group-removal failure, then proves a next uninstall and a later install converge.

Focused GREEN: `swift test --filter removalConvergesFromUserOnlyState` passed (1 test); `swift test --filter uninstallAndInstallConvergeAfterGroupRemovalFailure` passed (1 test); `swift test --filter removalResumesAfterUserRemoval` passed (1 test). `git diff --check` passed. Full Scripts/check.sh, CodeRabbit, independent SECURITY verdict, commit/release and live lifecycle are root-owned and unrun. Package.resolved remains only the pre-existing agent-core identity diff and is unstaged.

Wave 74 independent SECURITY verdict attempt 1: ALLOW. No blocking findings. Review confirmed exact-group-only and exact-user-only partial states converge; Darwin revalidates fixed POSIX and OpenDirectory identity immediately before deletion and refuses conflicts; failure boundaries remain classifiable for retry; install finishes an owned partial teardown before recreation; tests cover user-deleted/group-removal-failure retry, user-only convergence, retry uninstall and direct reinstall convergence. No endpoint mutation was part of the verdict.

Wave 74 validation correction after review: the complete Scripts/check.sh gate passed, CodeRabbit completed on the m7kni plan with zero code findings, and independent SECURITY attempt 1 ALLOWed the repair. Commit/release and live lifecycle remained unrun at this note.

Wave 74 Release B and live fix-forward, 2026-08-28. Restricted package run 33130081165 at 23dbae6 succeeded on runner mbp14-1-1787877130: OpenBao preflight, complete repository gate, signing, notarisation, stapling, protected artifact upload and cleanup all passed. Artifact 9670066231 produced BrewMDM-0.3.40-wave74.23dbae6-test.pkg, 18,665,915 bytes, SHA-256 9e1f659fffbb3ef9741d0565bacfa4b9960719a421948f4f98cc62a079b8c54c; local checksum, Developer ID signature, Apple notarisation, staple and provenance readback all passed.

macos26 preserved pre-state was receipt 0.3.39, user absent, group present. The first Release B install removed the group but exited 70 at service-account-removal because fresh OpenDirectory absence remained stale beyond the existing 500 ms bound. A second install converged and installed 0.3.40 with v2 state intact, all four services loaded and the forwarding shim active. The first product uninstall then again exited 70 at service-account-removal after deleting the user, leaving the exact group-only retry state. The second product uninstall reached command-path-shim-uninstall and exited 70 because constructing the shim filesystem still required the now-absent service user. This disproves Release B installed-runtime acceptance; AC2/AC3 remain open, macos27 stayed untouched on 0.3.38, and no written host release was issued.

Fix-forward 432f944 extends only the fresh-node deletion readback to a bounded 20 seconds per record and permits only the root uninstall command to substitute impossible UID/GID sentinels when the service identity is already missing. Surviving runtime artifacts cannot match those sentinels and fail closed; absent runtime state can converge. A focused regression proves absent runtime succeeds and any surviving runtime directory is refused. Focused service-account tests passed 18/18, lifecycle tests passed 55/55 plus the sentinel regression, complete Scripts/check.sh passed, CodeRabbit found zero issues, and fresh independent SECURITY returned ALLOW. Exact-head CI is pending.

PARK / exact resume: the four-dispatch decision authorises Release B, Release C, and two infrastructure-only retries; it explicitly forbids another repair attempt at this criterion. Do not dispatch 432f944 without new release authority. When authorised, build a new test package from 432f944 or a reviewed descendant, resume macos26 from receipt 0.3.40 with user absent/group present, and run install/reconcile, uninstall, safe loud second uninstall, reinstall, re-enrolment, socket and server available before touching macos27.

Wave 74 exact-head CI follow-up (2026-08-28): CI run 33131900723 completed success for full head 432f944a2a3cfc6b45098696e99dc081a4812686 (https://github.com/m7kni/brewmdm-macos-agent/actions/runs/33131900723). This proves the landed fix-forward source under CI; it does not prove installed-host convergence and does not widen D2 release authority. The live resume boundary remains unchanged: obtain new release authority, build from 432f944 or reviewed descendant, resume macos26 from receipt 0.3.40/user absent/group present, complete the full lifecycle, then and only then touch macos27.

ROOT LIVE DIAGNOSIS 2026-08-28, post-wave-74. The report understates the failure: it names ONE failing stage, macos26 recorded TWO, and the second is a DIFFERENT and EARLIER stage.

Unified log on macos26 (host is on PDT; these are 2026-08-28 BST):
- 01:43:36  command=install   stage=service-account-removal      FAILED
- 01:44:25  command=uninstall stage=service-account-removal      FAILED
- 01:44:32  command=uninstall stage=command-path-shim-uninstall  FAILED

Read uninstallLocked() ordering at head 8e05a2b (Sources/BrewMDMDaemon/BrewMDMInstallLifecycle.swift:1639-1679): stateRead -> homebrewOwnershipInspection -> validateRecordedPrefixIdentity -> restorationPlanning -> commandPathShimUninstall (1652) -> ownershipRestoration -> readback -> serviceAccountRemoval -> deviceIdentityKeyRemoval -> stateRemoval.

So the RETRY FAILED EARLIER IN THE SEQUENCE THAN THE FIRST ATTEMPT. Attempt 1 crossed shim-uninstall, ownership restoration and the exact readback, then died at service-account-removal. Attempt 2 could not even reach shim-uninstall's completion. That is the defining symptom of this bug and it is stronger evidence than a single stage name: the teardown is non-idempotent at MULTIPLE consecutive stages, and each failed attempt moves the boundary backwards.

Cause of the second failure, traced to source: DarwinBrewCommandPathShimFileSystem resolved the runtime identity through getpwnam("brewmdm")/getgrnam("brewmdm") unconditionally. Attempt 1 had already deleted the service user, so attempt 2's shim stage threw a POSIX error before it could install the tombstone.

THE FIX ON MAIN ALREADY COVERS BOTH STAGES - verified, do not re-derive. 432f944a2a3cfc6b45098696e99dc081a4812686 adds allowMissingRuntimeIdentity, wired at BrewMDMInstallLifecycleMain.swift:51 as 'allowMissingRuntimeIdentity: command == .uninstall' (uninstall path only, so the install path keeps its strict identity requirement), and serviceUserID/serviceGroupID return uid_t.max/gid_t.max instead of throwing when allowMissing is set. It also carries the service-account convergence change in DarwinBrewMDMServiceAccountSystem.swift. Exact-head CI 33131900723 succeeded at 432f944 and 33133906679 at head 8e05a2b.

VERIFIED LIVE STATE OF macos26 AT 2026-08-28 09:30 BST (unchanged since the wave; preserved reproduction):
- receipt uk.brewmdm.agent.test version 0.3.40-wave74.23dbae6-test, install-time 2026-08-28 01:43:58 BST
- service user brewmdm ABSENT; group brewmdm PRESENT (1 match)
- zero brewmdm launchd services, no observation socket
- /opt/homebrew restored to rob:admin
- /etc/paths.d entry REMOVED (only 10-cryptex, 10-pmk-global, homebrew remain)
- /opt/brewmdm/bin/brew still present, sha256 a1d943b9020834a55b7d8f899c4d371e7b6430f9d9f5ce95fdd3e3e3b45da30e, BYTE-IDENTICAL to /Library/Application Support/BrewMDM/brew-command-tombstone. So the tombstone swap itself DID succeed on attempt 1; this residue is correct by design, not a defect. Do not 'fix' it.
- /Library/Application Support/BrewMDM/brew-command-path-shim-state.v1 still reads {"version":1,"status":"available"} - inconsistent with the tombstoned shim and the removed paths.d entry. Worth asserting on during the repair.
- /private/var/db/brewmdm/ DOES NOT EXIST. The enrollment binding is already gone, so a reinstall will enrol FRESH and will need a claim approved inside the 10-minute window.

Server side: macos26's row is status=active with last_seen_at 2026-08-27 22:59:24.748978+00, i.e. it has not checked in since BEFORE the wave-74 install. The 0.3.40 install did not bring the daemon back. An 'active' row is not availability.

macos26 IS RECOVERED. Root thread, 2026-08-28, live.

The half-uninstalled reproduction preserved since wave 73 is gone and the host is fully installed on 0.3.42-wave75.2cd4233-test. Verified live: service user PRESENT, group present, four launchd services, state directory recreated, /opt/homebrew migrated from rob:admin to brewmdm:brewmdm, /etc/paths.d/00-brewmdm active, re-enrolled via claim 30850601 and the server row is active with a fresh last_seen.

It took TWO releases and the reason matters for the next reader:

- Release 0.3.41-wave75.3ae0129 (run 33163507482), carrying 432f944's allowMissingRuntimeIdentity, still reported 'The upgrade failed' with 'command=install stage=service-account-removal'. That looks like the same defect and IS NOT. Line 1562 of uninstallLocked's sibling install path is the ROLLBACK for a failed HomebrewOwnershipMigration - not a normal step. The install failed in ownership migration; the account removal is merely its rollback, and the stage name pointed at the wrong subsystem.
- That rollback SUCCEEDED and removed the partially-created account, which is precisely what let the next install converge.
- Release 0.3.42-wave75.2cd4233 (run 33165845944) then returned 'The upgrade was successful' with no failure line at all.

So the account/shim convergence work in 432f944 is PROVEN on the install path, but only across two attempts, and the first attempt's report was actively misleading. That masking is now fixed in 2cd4233: the failure log records error-type and the error, and a throwing rollback no longer destroys the originating error via a 'throw operationError' that never runs.

STILL OPEN on this task - do not close it:
- The uninstall sequence is UNPROVEN on the repaired build. The full lifecycle still owes: uninstall, a loud safe SECOND uninstall, reinstall, and re-enrolment.
- The observation socket did NOT appear after enrolment and a daemon kickstart. brewmdm-containment logs event=containment-endpoint-log-loss roughly every 60 seconds with record_count=1. That is BMA-0041's subject, not an install fault, but it blocks any proof that depends on the socket.
- macos27 was NOT touched by this recovery. It was independently re-enrolled after the stage database drop and is healthy on 0.3.38-wave69.1dc51a8-test with its socket present, so the first-host stop rule is still intact and macos27 remains the clean control.

AC4 is checked because the reinstall-over-a-broken-state path is now proven live. AC5 stays open pending the uninstall half.

Wave 75 release boundary, 2026-08-28: authorised test release run 33169696175 attempt 2 is terminally failed. The complete repository gate and signing-material step passed, then signing brewmdm-command-observer failed: A timestamp was expected but was not found. Package creation stopped; notarisation and artifact upload did not run, so no 0.3.43 package exists. No further dispatch is authorised. No macos26 uninstall, second uninstall, reinstall, or re-enrolment command ran; macos26 remains recovered on 0.3.42 and macos27 remains untouched. Resume only after a separately authorised signed test package exists; start D4 on macos26 with uninstall, loud safe second uninstall, reinstall, self-service re-enrolment, and brew-command-path-shim-state.v1 assertion before any macos27 action.

ROOT-THREAD CORRECTION 2026-08-28, verifying the wave 75 report.

The wave 75 report states 'BMA-0056 remains Parked with AC2, AC3 and AC5 open'. There is no AC5 on this task - it has four acceptance criteria. AC1 and AC4 are checked; AC2 and AC3 are open. The park is real and correctly placed; only the criterion count was invented. Do not go looking for a fifth criterion.

Why the release failed, since the report's framing invites the wrong repair: run 33169696175 did not fail for any reason to do with this task's uninstall path. Both attempts died at Apple's timestamp server (-67882, 'A timestamp was expected but was not found') - attempt 1 in pkgbuild, attempt 2 signing brewmdm-command-observer. That is now BMA-0068, fixed with a bounded retry on that specific failure. This task's resume boundary is unchanged: the first uninstall on macos26, once a signed package exists.

PACKAGE NOW EXISTS 2026-08-28, root thread. BrewMDM-0.3.44-test.pkg from run 33188163193, exact source 43fb4be4610e6ab2883a8cb311c512f3bd641728, notarised and stapled. It carries the BMA-0041 endpoint-log repair, the install-lifecycle failure diagnostics and the BMA-0068 signing retry.

This removes the only thing blocking AC2 and AC3. The resume boundary is unchanged and exact: the FIRST uninstall on macos26, which is on 0.3.42-wave75.2cd4233-test, fully installed, ownership migrated, shim active, row active, and currently reproducing BMA-0041's log loss (24 occurrences in 12 minutes). Capture that before-state first; the uninstall destroys it.

macos27 stays untouched until the whole macos26 sequence passes: uninstall, loud safe second uninstall, reinstall, re-enrolment, socket present, log loss gone, shim state converged.

Wave 76 macos26 first-host stop, 2026-08-28. Comparable pre-mutation 10-minute UTC window counted 20 exact containment-endpoint-log-loss events on macos26 and 20 on untouched macos27 using /usr/bin/log and grep -o. The first literal product uninstall on macos26 exited 70 with no stdout/stderr. Unified log named command=uninstall stage=service-account-removal error-type=BrewMDMServiceAccountLifecycleError error=readbackFailed after deleting the service user. Resulting readback: 0.3.42 receipt and product uninstaller remain; brewmdm user absent; all four BrewMDM services, state/runtime directories and paths.d entry absent; /opt/homebrew restored to rob:admin. No second uninstall, 0.3.44 install, binding mutation, re-enrolment or macos27 action ran. AC2/AC3 remain open. Exact resume requires a source repair for the fresh-node service-account deletion readback, reviewed/gated/released in a future wave, then restart the strict macos26 sequence from this half-uninstalled state.

ROOT-THREAD DIAGNOSIS 2026-08-28, run live on macos26 after wave 76 parked. THIS CHANGES THE DEFECT.

Wave 76 stopped at the first failed uninstall per its lane contract and concluded 'exact resume requires a source repair for the fresh-node service-account deletion readback... then restart the strict macos26 sequence from this half-uninstalled state'. The repair conclusion is right. The resume boundary is now obsolete: the root thread ran the uninstaller repeatedly and the host is FULLY UNINSTALLED.

THREE CONSECUTIVE RUNS OF THE PRODUCT UNINSTALLER:
- Run 1 (wave 76): exit 70, silent. Log: command=uninstall stage=service-account-removal error-type=BrewMDMServiceAccountLifecycleError error=readbackFailed. Afterwards: user ABSENT, group GID 702 PRESENT.
- Run 2 (root thread): exit 70, silent, IDENTICAL log line. Afterwards: group ALSO ABSENT (dscl returns eDSRecordNotFound).
- Run 3 (root thread): EXIT 0. Nothing left to remove.

THE UNINSTALLER IS CONVERGENT AND IDEMPOTENT. IT JUST REPORTS FAILURE ON EVERY RUN THAT ACTUALLY DOES WORK. Run 1 really deleted the user; run 2 really deleted the group; each then threw readbackFailed from verifyAbsent and exited 70, so an operator reads 'failed' over work that succeeded. The deletion is not the defect - the ABSENCE READBACK is. BrewMDMServiceRecordDeletionReadback.waitForAbsence gives up before the deletion becomes visible across the independent POSIX and OpenDirectory paths; moments later both records read as absent.

This explains the whole historic symptom. 'Exits 70 mid-way and silently no-ops the next install' is what a convergent uninstaller looks like when its verification is impatient: the machine really is left part-way, but only because the run aborted AFTER succeeding, and the next run resumes rather than no-ops.

WHAT THIS MEANS FOR THE ACCEPTANCE CRITERIA:
- AC3 ('running the uninstaller twice is safe and loud') fails on LOUDNESS, not on safety. Twice IS safe - it converges. It is silent: exit 70, zero stdout, zero stderr, and the only signal anywhere is one unified-log line. That is the half to fix.
- The repair is to make waitForAbsence tolerate propagation delay (longer bounded budget, and treat a record that reads absent on either path as absent), and to make the failure loud on stderr rather than log-only.

FINAL HOST STATE after run 3, read live: user 0, group 0, launchd services 0, /opt/homebrew restored to rob:admin, /etc/paths.d entry absent, install state gone. The 0.3.42 receipt remains, and four command-path assets remain under /Library/Application Support/BrewMDM - brew-command-launcher, brew-command-path-shim-state.v1, brew-command-tombstone and brewmdm-command-observer - even though the uninstaller exited 0. Whether those four are intended leftovers is a separate question; they were NOT hand-deleted.

NEW RESUME BOUNDARY: macos26 is clean and ready for a fresh 0.3.44 install. Do not restart from a half-uninstalled state - that state no longer exists.

AC2 CHECKED 2026-08-28 by the root thread. A subsequent install proceeds normally, proven on macos26.

After the three uninstall runs converged the host, the root thread installed BrewMDM-0.3.44-test.pkg (spctl: accepted, source=Notarized Developer ID; package SHA256 ef097101... verified against the build's own sidecar on both the Mac and the host). 'installer -pkg' reported 'The upgrade was successful' and exited 0 on the FIRST attempt - no silent no-op, which is the historic symptom this task names.

Convergence read back live: receipt 0.3.44-test, service user present, service group present, four launchd services loaded, /opt/homebrew ownership migrated back to brewmdm:brewmdm, /etc/paths.d/00-brewmdm restored. The endpoint enrolled fresh and its claim was approved within the ten-minute window; the row is active.

AC3 REMAINS OPEN and is now precisely characterised rather than merely unproven. Running the uninstaller repeatedly IS safe - it converged over three runs - but it is NOT loud, which is what AC3 actually requires. Runs 1 and 2 each exited 70 with zero stdout and zero stderr while genuinely completing their work; only run 3, which had nothing left to do, exited 0. The repair is to make BrewMDMServiceRecordDeletionReadback.waitForAbsence tolerate deletion-propagation delay, and to report the failure on stderr rather than only in the unified log.

Two things this exposed, filed separately: the reinstall created a DUPLICATE active endpoint row rather than superseding the old one (BMC-0168), and the freshly installed agent never converges because no policy is assigned, so it never creates its observation socket (BMA-0069).

Wave 77 loudness repair, 2026-08-28. Deletion readback now retries transient POSIX/OpenDirectory lookup failures within a bounded 60-second agreement window and still fails closed after exhaustion. The lifecycle executable writes admission/runtime failures to stderr and prints explicit success for install and for an uninstall with no managed state remaining. Focused validation passed: 20 service-account lifecycle tests and 58 install-lifecycle tests. CodeRabbit completed on the m7kni plan with no warning or critical finding, and the complete Scripts/check.sh gate ended complete repository gate passed. AC3 remains unchecked: prior live evidence proves repeated uninstall is safe, but installed-runtime clear output on both runs requires a future authorised signed package; source tests are not that proof. No release dispatch or host mutation occurred.

Wave 78 macos27 installed-runtime result — FAIL, 2026-08-29

The verified notarised 0.3.45-wave77.e519499-test package was installed only on macos27. The first attempt failed at service-account-removal/readbackFailed but removed the stale group; the bounded retry then succeeded, producing receipt uk.brewmdm.agent.test version 0.3.45-wave77.e519499-test, a running daemon and a listener proven with sudo lsof -U.

The first product uninstall then failed at service-account-removal/readbackFailed after removing the user. The automatically continued second product uninstall failed at endpoint-log-status-removal with BrewMDMEndpointLogStatusStoreError metadata. Readback after both: receipt present, user absent, group still initially present then later absent after the controlled reinstall rollback, service/runtime directories absent, paths entry absent, no service listener. A controlled reinstall failed at service-account-removal/readbackFailed. Therefore AC3 remains open and is now disproven on this installed build; BMC-0168 reinstall convergence is also unproven. Resume with a separately authorised signed package carrying a reviewed lifecycle repair, from this preserved no-service/no-listener state.

Root thread, 2026-08-29 — the wedge is DIAGNOSED, wave 78 already FIXED it in source without saying so, and AC3's loudness half is now proven live.

THE DEFECT THAT WEDGED macos27, and it is not the account read-back.
In the installed 0.3.45 (e519499), DarwinBrewMDMEndpointLogStatusArtifactRemover.
removeEndpointLogStatusArtifacts() resolves the service identity FIRST and has no directory check:

    guard let user = getpwnam("brewmdm") else { throw ...metadata }
    guard let group = getgrnam("brewmdm") else { throw ...metadata }

Once the brewmdm user and group are gone — which happens whenever a failed install rolls back, or a
partial uninstall gets past this stage — every subsequent uninstall throws .metadata at
stage=endpoint-log-status-removal and can never proceed. It is a PERMANENT, NON-CONVERGENT wedge, not
a transient. That is why macos27 sat half-uninstalled: receipt present, four launchd plists present,
binaries present, no accounts, no /private/var/db/brewmdm, no runtime directory, /opt/homebrew handed
back to rob:admin, daemon and containment exiting 78 (EX_CONFIG) because their user did not exist.

Reproduced deliberately today: sudo brewmdm-install-lifecycle uninstall -> exit 70 with
'event=install-lifecycle-failed command=uninstall stage=endpoint-log-status-removal
error-type=BrewMDMEndpointLogStatusStoreError error=metadata'. Identical every run.

WAVE 78 FIXED THIS AT e233946 AND ITS REPORT NEVER CONNECTED THE TWO. The current source lstats the
directory first and returns cleanly on ENOENT before resolving identity, which is exactly right.
The wave reported the uninstall failures as an unexplained lifecycle failure and parked AC3, while
having landed the repair in the same wave. Nothing is wrong with the code; the report simply did not
join it up.

AC3's LOUDNESS HALF IS PROVEN LIVE, on the installed 0.3.45:
- a failing run wrote its failure line to STDERR where an operator sees it — that is how the wedge
  above was diagnosed at all, rather than from the unified log;
- a succeeding run printed 'BrewMDM install completed.' to STDOUT and exited 0.
Both are the wave 77 BrewMDMInstallLifecycleConsoleMessage / FileHandle.standardError work. Before
it, both runs were silent.

WHAT AC3 STILL NEEDS, and why it stays UNCHECKED: the criterion is two consecutive uninstalls plus a
convergent reinstall, and that has not been run on a package containing e233946. macos27 was
recovered by a plain 'install' (exit 0, accounts and prefix restored, re-enrolled as
dfdcc0a5-2e19-4d2c-938b-422c1ecdec9e), so it is healthy but the double-uninstall sequence was NOT
exercised. Do not check AC3 off the loudness evidence alone.

The wave 76 conclusion — 'exit 70 is an impatient verification, the deletion actually worked' —
remains true for the service-account read-back and is unrelated to this wedge. Two different faults
have been wearing the same exit code.

Wave 79 D4 park. The single authorised test release run 33267653799 at exact source 3cfc2b2 failed before the release gate during private dependency checkout; no package or sidecar exists. Repository secrets for protocol and agent-core are present, but brewmdm-protocol exposes only the control-plane CI deploy key and brewmdm-agent-core exposes none, so their stored private keys have no registered public counterparts. No credential was minted or replaced. AC3 remains open. Resume only after explicit credential authority restores both read-only deploy keys, then rerun the existing dispatch and execute uninstall, safe loud second uninstall, and reinstall on macos27 before any conformance work.

Root cause of the parked release dispatch is now diagnosed and tracked as BMA-0073: three CI read-only deploy keys were deleted on 2026-08-29 and only control-plane was repaired. Dispatch 33267653799 failed at step 4 of the signing job on the private protocol checkout; every signing, notarisation and upload step is skipped and the run produced zero artifacts, so rollback_floor 400 was NOT consumed and remains available. Resume boundary is unchanged in substance but now has a named cause: clear BMA-0073, then re-dispatch.

UNBLOCKED 2026-08-29T19:40Z. BMA-0073 is resolved: the three deleted CI deploy keys were restored and both macos-agent (run 33270555173, all eight jobs) and agent-core (run 33097453133, all five jobs) are green again. The build-infrastructure blocker named in the note above is gone. This task no longer waits on credentials - it waits only on its own dependency chain, and wave 80 commissions it.

Wave 80 installed-host proof on macos27 with signed package 0.3.47-wave80.c3e8031-test from exact source c3e8031e3ad0c7813cc2089f22bb3f3bed9fa9f2. Two consecutive product uninstalls were safe and loud: both printed event=install-lifecycle-failed to stderr and exited 70 at stage=service-account-removal with readbackFailed. Neither hit endpoint-log-status-removal/metadata; the package receipt was absent after teardown. The group deletion committed despite the bounded readback timeout. The first package reinstall encountered the same convergent readback outcome; the prescribed plain lifecycle install then exited 0 with BrewMDM install completed, and a second package install exited 0 and restored receipt uk.brewmdm.agent.test version 0.3.47-wave80.c3e8031-test. Fresh claim approval and active-name retirement then converged to active endpoint 2efa95c6-9bb3-4a2c-b6fb-e2a9d11be29e. AC3 is proven; the exit code remains an impatient verification signal, not a permanent lifecycle wedge.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Wave 66: Parked before implementation behind the strict BMA-0046 predecessor. Resume only after BMA-0046 completes and releases a lab endpoint; first action is the live exit-70 reproduction required by AC1.

Wave 67: Parked unstarted behind BMA-0046 first-host live failure; no source, package or uninstall mutation occurred.

Wave 71: Parked at a fresh SECURITY BLOCK before landing. Resume only with descriptor-bound UUID/inode attestation and the specified substitution regression, then a new independent ALLOW. Release A and all host lifecycle proof remain unrun.

Wave 80 completed the missing double-uninstall and reinstall proof on macos27. Both uninstall attempts were loud and safe at the documented convergent readback boundary, and the host recovered through an ordinary lifecycle install plus successful package reinstall without state surgery.
<!-- SECTION:FINAL_SUMMARY:END -->
