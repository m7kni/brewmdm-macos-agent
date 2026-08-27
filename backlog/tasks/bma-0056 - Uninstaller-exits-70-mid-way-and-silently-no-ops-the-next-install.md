---
id: BMA-0056
title: Uninstaller exits 70 mid-way and silently no-ops the next install
status: Parked
assignee:
  - '@codex'
created_date: '2026-08-24 18:48'
updated_date: '2026-08-27 21:15'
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
- [ ] #2 Uninstall completes fully on an endpoint that has run the agent, and a subsequent install proceeds normally, proven on a lab endpoint
- [ ] #3 Running the uninstaller twice is safe and reports clearly both times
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
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Wave 66: Parked before implementation behind the strict BMA-0046 predecessor. Resume only after BMA-0046 completes and releases a lab endpoint; first action is the live exit-70 reproduction required by AC1.

Wave 67: Parked unstarted behind BMA-0046 first-host live failure; no source, package or uninstall mutation occurred.

Wave 71: Parked at a fresh SECURITY BLOCK before landing. Resume only with descriptor-bound UUID/inode attestation and the specified substitution regression, then a new independent ALLOW. Release A and all host lifecycle proof remain unrun.
<!-- SECTION:FINAL_SUMMARY:END -->
