---
id: BMA-0046
title: >-
  Give the native brew collision probe an isolated HOME and commission PATH-shim
  activation
status: Done
assignee: []
created_date: '2026-08-23 21:44'
updated_date: '2026-08-27 07:09'
labels:
  - path-shim
  - security
dependencies:
  - BMA-0045
references:
  - BMA-0044
  - BMA-0005
  - 'https://github.com/m7kni/brewmdm-macos-agent/actions/runs/32913188713'
priority: high
type: task
ordinal: 48000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
DarwinBrewCommandPathShimProbe invokes fixed native brew --version with an empty environment, so Homebrew refuses because HOME is unset. Supplying /var/root allows the probe but grants persistent root-account configuration and credential authority and can activate the PATH shim for the first time. Give the probe a minimal allowlisted environment with an owner-verified empty authority HOME. Task creation does not grant first-live activation authority.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 Fixed native /opt/homebrew/bin/brew --version succeeds on a stock lab Mac with Homebrew present and no collision, using a non-empty HOME that points to an initially empty owner-verified authority directory
- [x] #2 The probe HOME is not /var/root, /var/db/brewmdm, any login user home, or an inherited value; its parent, owner, mode, descriptor identity, cleanup, and residue behavior are frozen and tested
- [x] #3 The probe environment is an explicit allowlist and supplies no ambient credential helper, Git, SSH, netrc, askpass, keychain selector, XDG configuration, or interactive input authority
- [x] #4 Probe failure, timeout, oversized output, malformed version output, signing-verification failure, or HOME provisioning failure produces unavailable status and cannot fail package installation
- [x] #5 Existing external-manager collision detection remains unchanged and prevents activation when detected
- [x] #6 Activation is impossible unless BMA-0045 is complete and runtime-directory readback succeeds before paths.d activation
- [x] #7 A signed lab hand-install proves package installation succeeds, the expected shim availability transition occurs, native brew argv, stdio, and exit behavior remain failure-open, and the observation socket works at the new fixed path
- [x] #8 Package-operation HOME, cache and log continuity, endpoint-secret protection, cask refusal, protocol, root-helper, and signing authority remain unchanged
- [x] #9 Focused probe and lifecycle coverage plus the complete repository gate pass, and exact-head CI is green
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [x] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
ROB DECISION 2026-08-24: FIRST-LIVE PATH-SHIM ACTIVATION AUTHORISED on macos26 AND macos27 for wave 63, against the recommendation to defer it. This is the explicit commissioning AC6 and the task description require - BrewMDM's brew may go ahead of Homebrew in PATH for the first time on any endpoint, on those two hosts only. Preconditions are unchanged and binding: BMA-0045 must be complete and its runtime-directory readback must succeed before paths.d activation, external-manager collision detection must still prevent activation when it fires, and native brew argv/stdio/exit behaviour must remain failure-open. No other host is in scope; the standing fence is macos26, macos27, the staging host and mbp14.

Wave 64 dependency park: BMA-0045 did not reach Done or a live runtime-directory readback, so the authorised first-live PATH-shim activation was not started. Release A remains unused. Resume only after BMA-0045 lands, exact-head CI is green, and live runtime-directory readback succeeds on the allowlisted endpoints.

WAVE 65 DEPENDENCY PARK, 2026-08-24. BMA-0045 parked before mutation because its required security regression tests conflict with wave-65 exclusive Tests/ ownership. No activation, release dispatch, endpoint mutation, or stash application occurred. Resume only after BMA-0045 lands, its exact-head CI is green, and live runtime-directory readback succeeds; then begin the isolated-HOME repair and first-live activation exactly as commissioned.

WAVE 66 DEPENDENCY PARK, 2026-08-25. BMA-0045 landed at f17b9588a51154e273c3a4a6984b9fead6c443e7 and exact-head CI run 32791238084 succeeded, but the mandatory live runtime-directory readback failed on both authorised endpoints: /private/var/db/brewmdm-runtime is absent on macos26 and macos27. Both remain in the verified inert starting state: marker collision-check-unavailable, root:wheel 0644, mtimes 2026-08-23 15:37:45 -0700 and 15:37:44 -0700 respectively; zero BrewMDM paths.d entries; /opt/brewmdm absent; installed receipt 0.3.35-wave62.df602bc-test. The goal authorises Release A only after both BMA-0045 and BMA-0046 source plus exact-head CI land, so a BMA-0045-only package cut or manual directory creation is not authorised and cannot be used to satisfy this prerequisite. No BMA-0046 code, release, activation, or endpoint mutation occurred. Concrete resume boundary: supply authority for a BMA-0045-only test package/install, or amend the circular gate so Release A can provide the runtime readback before activation; then re-read both hosts and begin the isolated-HOME repair only if both fixed directories are exact root:brewmdm 0771 and the shim remains inert.

CIRCULAR GATE DISSOLVED 2026-08-25 - it was a misreading, not a missing authority.

AC6 ('activation is impossible unless BMA-0045 is complete and runtime-directory readback succeeds before paths.d activation') is a RUNTIME GUARD INSIDE THE SHIPPED DAEMON. It is not a precondition for writing BMA-0046 source. Successive park notes (waves 64, 65, 66) inherited the phrase 'resume only after ... live runtime-directory readback succeeds' and progressively hardened it into a start gate that the acceptance criterion never stated.

The installed package creates the directory itself. Verified in source: BrewMDMInstallLifecycle.swift:382 does mkdirat(parent, leaf, 0o771), and BrewMDMInstallLifecycleTests.swift:385-387 and 458-460 assert mode 0771 and the expected owner and group on private/var/db/brewmdm-runtime. BMA-0045 landed at f17b9588a51154e273c3a4a6984b9fead6c443e7 with exact-head CI 32791238084 green.

So the correct order has no circularity in it: write BMA-0046 source, land it with a green exact-head CI, cut Release A carrying BOTH BMA-0045 and BMA-0046, install it on macos26, and the install itself creates /private/var/db/brewmdm-runtime. Readback then succeeds and AC6's guard is satisfied at runtime, which is exactly what AC6 asks for. If the directory is somehow absent the guard refuses to activate, which is the designed failure-open behaviour and is a PASS for AC6, not a blocker.

The first-live PATH-shim activation authorisation on macos26 and macos27 from 2026-08-24 stands unchanged. Standing test-variant release and lab hand-install authority also stands. Do not park this task on 'readback has not happened yet' again.

WAVE 67 RELEASE A LIVE RESULT, 2026-08-25. Source landed at bb426f9c3dc5e281b5617593f0aab8f53f848e3b; exact-head CI run 32825944467 succeeded. Release run 32826422888 produced notarised test package 0.3.36-wave67.bb426f9-test, SHA-256 3cf6068cb3d13d501efc7c5a77ca4542bf4ef83158630d6288871ed5e1b2bd3b. On macos26 the local, declared and remote hashes matched and PackageKit succeeded; receipt advanced from 0.3.35-wave62.df602bc-test. The required first-host activation did not occur: /private/var/db/brewmdm-runtime, /private/etc/paths.d/00-brewmdm and /opt/brewmdm remained absent, while the marker was republished collision-check-unavailable. A login-shell native brew remained /opt/homebrew/bin/brew and Homebrew 6.0.17 executed successfully; the temporary package was removed. Per the first-host failure rule macos27 was not touched and no Phase-2 endpoint lane started. Read-only follow-up proved the new signed lifecycle and observer payloads were installed, the brewmdm user/group resolve to uid 502/gid 702, every fixed parent has the required root-owned non-writable metadata, the isolated probe HOME was cleaned, and the lifecycle reached signature verification before its optional boundary returned. The exact runtime-directory reconciliation error is swallowed by design and could not be recovered from unified logs. Release B was not spent on an unproven fix. Concrete resume boundary: add bounded stage/error telemetry around optional command-path reconciliation or reproduce its Darwin filesystem error in a production-root diagnostic, repair only the proven cause, then re-cut Release B and retry macos26 before considering macos27.

ROOT CAUSE FOUND 2026-08-25 (assistant, re-derived against source + live macos26; supersedes the wave 67 resume boundary — no telemetry lane is needed to find it).

The probe did NOT fail. Unified log shows brewmdm-install-lifecycle[3746] alive 01:45:26.358-26.744 PDT with bash[3748] (the /opt/homebrew/bin/brew wrapper) spawned at 26.704; reproduced live as root with env HOME-only, cwd=HOME under "/Library/Application Support/BrewMDM/<0700 leaf>": prints "Homebrew 6.0.17", exit 0, 22 ms. Both signed identities verify against the exact designated requirement the code builds (identifier uk.brewmdm.install-lifecycle / uk.brewmdm.command-observer, team YU65KTP3N8; test-variant prefix is uk.brewmdm so the bundle-id guard matches). Root can mkdir/chown 0:702 in /private/var/db. So collision() returned .absent and reconcile() entered the .available branch.

The .available branch throws on its FIRST statement. BrewMDMInstallLifecycle.swift:553 validateObserverAndTemplate() calls validatedBytes(at: ".../brewmdm-command-observer", mode: 0o755), which readAll()s the file; readAll (:1034-1049) throws BrewCommandPathShimFileSystemError.invalidMetadata once result.count exceeds maximumAssetBytes = 1024*1024 (:498). The installed observer is 7,036,048 bytes. The catch at :1122 then deactivates and republishes collision-check-unavailable, and reconcileHandoffRuntimeDirectory() is never called on that path (it runs only under the non-available guard at :1106), which is why the runtime directory, /opt/brewmdm and paths.d were all absent while the marker mtime advanced. /opt mtime unchanged since 12 Aug confirms atomicallyInstallLauncher never ran. The observer bytes are discarded (`_ =`); only the 172-byte launcher template's bytes are used. Focused tests pass because their observer fixtures are tiny.

Fix (small, no protocol, no release-input change): validate the observer by metadata only (fstat: regular file, root:wheel, 0755, no setuid/setgid) without reading its contents, keep validatedBytes for the launcher template, add a regression with an observer fixture larger than maximumAssetBytes, and log the swallowed error class at the optional boundary (:1549-1556) so the next failure is not invisible. Then Release B on macos26 first.

Historical note: the 2026-08-23 `install-lifecycle-failed stage=command-path-shim-reconciliation` line is the earlier wave-62 hard failure, not this one.

WAVE 68 D6 REPAIR, 2026-08-25. Implemented the frozen root-cause fix without re-derivation: the packaged observer is now opened no-follow and validated by fstat metadata only (regular file, expected uid/gid, 0755, no set-ID bits), while the launcher template still uses the bounded byte read because its bytes are installed. A regression observer fixture of 1,048,577 bytes produced the intended RED invalidMetadata before the repair and passed after it; set-ID refusal and optional failure containment also pass. The optional install boundary now emits only event=command-path-shim-reconciliation-failed plus the swallowed error type. Focused GREEN: 3/3 lifecycle tests. BrewMDMDaemon target build passed. CodeRabbit used the m7kni plan; its diagnostics-lane major findings were repaired before integration, with no finding against the D6 path. Full repository gate, exact-head CI, Release B and first-host activation remain unproven and must run in that order.

WAVE 68 RELEASE B LIVE RESULT, 2026-08-25. D6 source landed at 5c1129bca02c38f1acb0e0abb6757a2b743392c3; SwiftLint-baseline repair landed at f0c74625603a8cf5264041aba2e576ac585585b5; exact-head CI 32892761191 succeeded. Restricted package build 32893911605 succeeded from that exact head with version 0.3.37-wave68.f0c7462-test and rollback_floor 400; local package sha256 09b2b58cb1cd5e2e6b7d541612ea89b23f27ae8e934dca06c277f8e887963b12, signed, notarised and stapled. macos26 installer exit 0. Receipt advanced to 0.3.37-wave68.f0c7462-test; marker became available; runtime directory was exact root:brewmdm 0771; launcher root:wheel 0755; paths.d root:wheel 0644. Native-versus-shim --prefix and intentional invalid-command probes matched stdout, stderr and exit codes byte-for-byte. The required observation socket was absent even though uk.brewmdm.daemon pid 12127 and gui/501/uk.brewmdm.user-agent pid 12139 were running. Filed BMA-0046.01. Per the first-host rule, removed and synced /private/etc/paths.d/00-brewmdm; a fresh login shell again resolved /opt/homebrew/bin/brew and Homebrew 6.0.17. macos27 was not installed. Resume only after BMA-0046.01 proves a typed socket-bind cause and repair; then cut a newly authorised package and retry macos26 before macos27.

Wave 70 macos27 advance and endpoint release (2026-08-26T18:46:33Z): verified the existing 0.3.38-wave69.1dc51a8-test artifact on-host at SHA-256 61df6ebd...b925f, archived the dead v4 binding to enrollment-binding.v4.bak-20260826184233, installed successfully, and approved newest proof-verified claim 1817d2d9-8a98-43c4-b569-f76651060476 through the host-local D1 development-session fallback (201 session, 200 approval). This is not BMC-0154 SSO proof. macos27 converged with observation socket brewmdm:brewmdm 0666, stage user-origin status available at 2026-08-26T18:44:31Z, and a real shim brew --version datagram recorded in its user-origin telemetry counter. macos26 remained available. First-host ordering is satisfied and both endpoints are RELEASED IN WRITING to Lanes Q and S from 2026-08-26T18:46:33Z for the authorized two-host work. BMC-0154 must use a fresh post-ALLOW/post-deploy claim fixture.

Wave 70 artifact-evidence correction — 2026-08-27

The macos27 0.3.38 artifact verification is anchored to immutable restricted-release workflow run 32913188713 and its retained `BrewMDM-0.3.38-wave69.1dc51a8-test.pkg` artifact. The abbreviated digest in the earlier live note is only a display abbreviation; the complete verification result is retained with that run and was matched locally and on-host before installation.

Wave 70 closeout: macos26 and macos27 both run the signed 0.3.38 test artifact with active PATH shims, exact observation sockets, accepted datagrams and stage available status. macos26 recovery after the BMA-0056 RED changed only the drifted fixed OpenDirectory home attribute back to /var/db/brewmdm; the installed lifecycle then exited 0 and recreated root:brewmdm 0771 runtime, brewmdm:brewmdm 0666 socket and root:wheel paths.d state without deleting the account, home, binding or install state. Complete Scripts/check.sh passed, and final integration head f38f303534b7523d022be3eb2998b69bd66dbc40 is green in CI 33048239118.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Wave 66: still Parked before implementation and activation. BMA-0045 source and CI are complete, but both live fixed runtime directories are absent and the declared release order provides no authorised way to install the relocation before BMA-0046 starts.

Wave 67: Release A reached macos26, but first-host activation failed: the fixed runtime directory, paths.d entry and launcher remained absent while native brew stayed failure-open. macos27 and Phase 2 were not started. Resume Release B only after adding bounded optional-reconciliation telemetry or reproducing the Darwin filesystem error, then repair the proven cause and retry macos26 first.

Wave 67: Parked after source bb426f9, exact-head CI 32825944467 and Release A 32826422888. macos26 install succeeded but did not create the runtime directory or activate the shim; native brew remained functional, macos27 was untouched, and Release B remains available.

Wave 68: D6 repair, full gate, exact-head CI and Release B all succeeded. macos26 activated and stayed failure-open, but the required observation socket was absent; activation was immediately deactivated, BMA-0046.01 filed, and macos27 remained untouched.

Wave 70 completed the commissioning contract on both allowlisted Macs. Native/shim success and deliberate-failure behavior matched byte-for-byte, observer failure remained failure-open, both sockets accepted real datagrams, and stage reported available. Full repository gate passed and exact-head CI 33048239118 succeeded at f38f303534b7523d022be3eb2998b69bd66dbc40.
<!-- SECTION:FINAL_SUMMARY:END -->
