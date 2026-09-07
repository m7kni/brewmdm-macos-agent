---
id: BMA-0062
title: 'In-place cask upgrades: TCC attribution and the FDA profile'
status: Parked
assignee:
  - '@codex'
created_date: '2026-08-24 18:48'
updated_date: '2026-09-07 19:38'
labels:
  - containment
  - docs
milestone: m-3
dependencies: []
priority: high
type: feature
ordinal: 64000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
macOS attributes an elevated file write to the elevation chain rather than to the requesting agent, so App Management permission does not carry across privilege boundaries; without Full Disk Access, Homebrew falls back to delete-and-reinstall for cask upgrades - which macOS treats as an uninstall, destroying the user's Dock position, notification settings and login items. Silent settings loss on every cask upgrade is a trust-destroying defect class. Investigate how our containment executor's cask upgrades behave under TCC on a real installed Mac (the executor runs unprivileged as the service account - the attribution question needs proving, not assuming), then: ship the PPPC configuration profile fleet operators deploy through their device management tooling (granting the necessary AllFiles/AppBundles permissions to the exact signed binary), document the requirement and its why as a public doc page, and surface the grant state as a device fact so the console can flag devices where cask upgrades will degrade.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 Cask-upgrade behaviour under TCC is proven on a real installed Mac and recorded, not inferred
- [x] #2 A PPPC profile scoped to our signed binaries ships with deployment documentation
- [x] #3 The permission state is collected as a device fact and visible in the console
- [ ] #4 An in-place cask upgrade preserving app settings is proven live on a lab endpoint with the profile installed
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Wave 71 Lane Q: perform the installed-host TCC/FDA investigation and prepare the PPPC artifact/documentation for AC1, AC2 and AC4; AC3 remains excluded pending a future protocol seam.

Wave 94: produce exact-daemon PPPC artifacts and safe privacy probes against the already pinned device-facts contract. Resolve root-only profile collection within an existing bounded privilege path before implementation; no signing-helper expansion. Root owns one signed test release, MDM PPPC delivery, TCC readback and settings-preserving cask upgrade after rebuilt stage and restored custody. Console half is on the control-plane board.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
SCOPE SPLIT REQUIRED, verified 2026-08-25. AC3 needs a protocol revision and is therefore EXCLUDED from any wave under a no-protocol constraint. DeviceFactsV1.security carries exactly six fields - systemIntegrityProtectionEnabled, fileVaultEnabled, gatekeeperEnabled, firewallEnabled, secureBoot, xprotectVersion (brewmdm-protocol/schema/device-facts.v1.schema.json, mirrored at Sources/BrewMDMInventoryCollector/MacOSDeviceFactsCollector.swift:134-138). None represents FDA or TCC grant state, and the schema's exactObject/inventoryExact validation enumerates the field set explicitly in every generated codec, so a new fact cannot be added without a schema plus codegen change across Go, TypeScript and Swift.

AC1, AC2 and AC4 need no protocol and can proceed: the live-Mac TCC investigation, the PPPC profile artifact and the documentation. Note the console-rendering half of AC3 lives in brewmdm-control-plane regardless; this repo only produces the fact once the protocol carries it.

Also verified: there is NO existing TCC, PPPC or FDA handling anywhere in Sources/ - a repo-wide search for TCC, PPPC, FDA and kTCCService returns only unrelated Keychain matches, and the containment executor's install/uninstall mapping has no TCC-aware branch. This is the most under-built of the current macOS queue and needs a real lab endpoint: TCC attribution across a privilege-elevation boundary is precisely what a mock cannot satisfy.

BMA-0063's TCC/FDA doctor self-check has a hard dependency on this task shipping the detection function first.

Wave 70 park: AC1, AC2 and AC4 were not started before the BMA-0056 strict-chain stop. AC3 also remains unavailable because all four Wave 70 protocol seams returned BLOCK and no device-fact seam was cut. Resume with an exclusive installed-host TCC/FDA investigation and PPPC artifact pass; keep AC3 separate until a future independently allowed protocol revision carries the fact.

Wave 71 read-only boundary: both hosts report no DEP/MDM enrollment. The installed CLI is signed uk.brewmdm.cli, Team ID YU65KTP3N8; any PPPC artifact must instead target the exact signed app.brewmdm.daemon binary inside its application bundle. Current protocol still has no FDA/TCC device fact, so AC3 remains excluded. No profile installation, TCC mutation, or cask upgrade was attempted. Resume with a commissioned signed-binary PPPC profile and exclusive installed-daemon TCC attribution proof.

Wave 71 correction and TCC readback: both installed test daemons are launchd-managed as system/uk.brewmdm.daemon, running as brewmdm from the signed BrewMDMDaemon.app executable (Team ID YU65KTP3N8, version 0.3.38-wave69.1dc51a8-test). Read-only queries of each system TCC.db returned zero rows for client uk.brewmdm.daemon. This proves no recorded grant for that identifier, not cask behavior. A test PPPC artifact must target uk.brewmdm.daemon; production requires its distinct app.brewmdm.daemon identity. No profile or TCC mutation occurred.

Wave 71 installed-host read-only evidence: both test daemons run as system/uk.brewmdm.daemon from the signed BrewMDMDaemon.app, Team ID YU65KTP3N8, version 0.3.38-wave69.1dc51a8-test, root:wheel mode 0755. Corrected root-readable queries of both system TCC databases returned zero rows for client uk.brewmdm.daemon. This proves no recorded grant row, not TCC attribution or in-place cask preservation. No PPPC profile, TCC/profile mutation or cask upgrade occurred; AC3 remains excluded because the protocol seam was not chosen. Resume with an exact-identity PPPC artifact/review and authorized profile install, then a natural cask upgrade preserving settings on macos26 before macos27.

CROSS-REPO DEPENDENCY RECORDED 2026-09-05. Control-plane BMC-0131 AC2 now names this task's PPPC profile explicitly: 'BMA-0062's PPPC profile is delivered through this path and the resulting TCC grants are observed on the device'. It previously said 'the mode-1 kit's PPPC profile', which was wrong twice over. The mode-1 kit is deliberately formula-only and ships no PPPC payload, and wave 91 proved on macos26 that formula install, upgrade and containment need none, with zero TCC rows for the daemon identity before and after. That evidence retired the kit's PPPC payload; it never retired this task.

So this task is now on the critical path for two things, not one: in-place cask upgrades here, and the control plane's proof that raw profile delivery reaches a device and has an observable effect. AC2 there cannot close until AC2 here ships the artifact, and no lane may manufacture a PPPC profile in the control-plane repo to work around it.

Nothing else about this task changes. The exact identity to target is still the signed daemon, production app.brewmdm.daemon and test uk.brewmdm.daemon, Team ID YU65KTP3N8, and still not the CLI identity uk.brewmdm.cli.

Wave94 source ready: added exact-identity production/test PPPC Services payloads, daemon FDA probe with nonmutating App Management undetermined, root periodic bounded metadata snapshot and device-facts transport null preservation. Full just check exited 0; final diagnostic lint and 33 apply tests passed. CodeRabbit completed on source slice under m7kni plan: fixed both critical PPPC Services keys and minor bounded diagnostic; major capitalization rejected after fresh native profiles XML reported _computerlevel. No live PPPC/TCC/cask proof yet. Existing CI workflow core reference mismatch prevents release until the requested no-repin exception is resolved. No acceptance criteria checked from source-only evidence.

Wave94 resume boundary: source is on main at 5b267a. CI34035593918 failed only the packaging mirror gate: CI and release workflows still checkout core 3df9b81 while Package.resolved selects v0.1.6 at 23ab311. A concrete six-file alignment patch is prepared at control-plane codex/wave94-ci-core-alignment.patch and remains unapplied under the explicit no-repin instruction. After an authorized correction and exact-head green CI, use the one authorized signed test-variant release with existing floor 400, record its build in docs/endpoint-update-release.md, then complete the single stage rebuild and MDM re-enrolment before PPPC, TCC and cask proofs in goal section 6. No release or lab proof occurred. BMA-0077 tracks the generated nullable profile wire defect for a later authorized protocol cut.

Wave95 signed test release0.3.52-wave95.dd9cb4f (run34042974550, floor400) carries the shipped exact-daemon PPPC artifacts and deployment guide. After rebuilt-stage MDM enrollment, test PPPC delivery94090910-49fe-4309-aeb9-e25f3e2ff537 was acknowledged16:44:28.31724Z; native managed TCC overrides AllFiles/AppBundles Allowed=true foruk.brewmdm.daemon and fresh facts32c07891-2e32-4035-9baf-bf6f2200e1cb at16:44:53.167525Z show FDAgranted/AppManagementundetermined. AC2 checked. AC1/4 remain open at a newly measured protocol boundary: mountedhomebrew-upgrade of installedcaskfont-fira-code6.2 returns400 and createsnooperation because public API and pinned operation.v1 request/offer permit casks only forhomebrew-uninstall. No outdatedcask exists and no settings-preserving appupgrade occurred. An agent cask upgrade requires a later authorized protocol contract change and consumer cut; do not bypass this with directbrew and call it executor proof. AC3 waits for live console display.

Wave95 follow-through: installed agent privacy facts are live and PPPC effective. Console proof remains open: native uppercase profile UUID causes the server reader503 and root is fixing that boundary; Browserpluginconnection then becameunavailable despiteChrome/extension/nativehostchecks andanewwindowretry, withRobpingedforreconnection. Do notcheckAC3 fromAPIorfixtureevidence. Exactresume is correctedstageAPI thenliveconsole route/nav/link andFDAgranted withprofile sources; caskAC1/4stillrequireslaterauthorizedprotocolcontract.

Main thread 2026-09-06, cask upgrade restriction traced for Rob. The protocol rule is deliberate and has two independent reasons. First, this task's own premise: without Full Disk Access Homebrew falls back to delete-and-reinstall for a cask upgrade, which macOS treats as an uninstall and which destroys Dock position, notification settings and login items. The schema encodes that as a gate: brewmdm-protocol/schema/operation.v1.schema.json pins target.kind cask to operation uninstall in both operationRequest and operationOffer. Second and separately, docs/protocol-batch-2026-08-17-homebrew-mirror-coordinates.md makes materialisation and endpoint operation formula-bottle-only and refuses a cask request atomically, because casks are not bottled and cannot be mirrored offline. Lifting the schema rule does not lift the mirror rule. The change surface if it is ever authorised: both allOf clauses in operation.v1.schema.json; the generated Go, Swift and TypeScript codecs via typescript/scripts/generate-operation.mts; vectors/valid/operation-offer-v1.json and vectors/invalid/operation-v1.json; the refusal assertions in typescript/test/operation.test.ts, go/protocol/operation_test.go and swift OperationProtocolTests.swift; a batch document; and this agent's HomebrewContainmentScheduledInvocation, which maps casks only to uninstall and has no upgrade branch at all. Rob's distinction between casks with real versioning and apps that self-update does not exist anywhere in the schema today: reference carries only kind and identity, so that policy would be new design work rather than a relaxation.

Rob's decision 2026-09-06, after main traced the restriction. BrewMDM should support cask upgrades. The settings-loss reason behind the schema gate is addressable now that wave 95 granted Full Disk Access to the exact signed daemon through the PPPC profile, so AC1 and AC4 become the proof that justifies lifting the gate rather than work blocked by it; if the proof fails, the gate stays. The offline-mirror refusal is a separate reason and stays refused, which Rob considers acceptable because the offline mirror is niche. Homebrew's --greedy flag is how self-updating casks are handled, and both behaviours are legitimate fleet policy, so it becomes an explicit choice rather than a silent default. BMA-0078 carries the contract change, the mirror refusal test and the greedy option; this task keeps the live TCC and settings-preservation proof.

Wave 96 live console proof on unchanged stage 849c257. Root signed in through Chrome using the current host-bind-mount development credential by clipboard only, cleared after submission. Browser plugin selected Chrome but tab discovery twice failed with Codex auth token is unavailable. Fallback used Peekaboo daemon for all navigation and keyboard actions; local classic Peekaboo capture supplied screenshots because daemon capture refused its older process-lifetime capability. Indeterminate action receipts were checked visually rather than blindly retried.

Route proof: dashboard -> Fleet sidebar -> /fleet -> macos26 device link -> /fleet/devices/b32fb6dd-5196-426f-8987-c95cecab62c6?tab=diagnostics. Exact endpoint ID and agent 0.3.52-wave95.dd9cb4f are visible. That one device renders MDM provider, High-confidence correlation and confidence high. MDM-reported installed profiles show BrewMDM daemon privacy as Raw upload / Managed, BrewMDM enrolment as Enrolment / Managed, and VM optimisation as Other / Unmanaged. The independently endpoint-attributed installed-profile section shows those same three entries as Raw upload, Enrolment and Other. Daemon privacy grants show Full Disk Access Granted and App Management Undetermined. The Review uncorrelated enrolments link reaches /fleet/mdm-enrolments and visibly says No uncorrelated MDM enrolments yet and No MDM device channels currently need correlation review. This is a rendered empty result, not unavailable.

Evidence: codex/wave96-console-evidence.json lists SHA-256 and capture times for wave96-console-dashboard.png, fleet-nav.png, fleet-list.png, device.png, dual-source.png and uncorrelated.png. No existing enrolment was changed before capture. Custody remains exactly 3d35f4a7-a491-4387-bc6d-c5ae89e14732 with its certificate, original topic and zero onboarding sessions. Fresh DeviceInformation a1596411-910e-4a13-b724-aa76e798e1fb produced APNs delivered at 20:02:52.960516845Z, sent 20:02:53.203791Z, Acknowledged 20:02:53.437792Z on attempt 1. Both agent last_seen_at values were current at 20:02:35Z.

AC3 is satisfied by the collected device fact and live console rendering. AC1 and AC4 remain reserved for BMA-0078 and the main-owned protocol cut; neither VM bootstrap token nor cask upgrade is retried in this wave.

Wave 98 commissioned by Rob 2026-09-07 for AC1 and AC4. Main dispatched the standing-authorised test release 0.3.53-wave98.a6fe293 (run 34143775973, floor 400) from the head that carries the explicit cask upgrade policy. Prerequisite found on main: the control plane never emits caskUpgradePolicy, so the wave lands that first (persisted per operation through the BMC-0186 migration ledger, Owner API and console) before any live cask operation. The witness is on macos26, which already holds the PPPC profile with effective Full Disk Access: a manually installed fixture cask with a defaults domain, a Dock entry and a login item recorded before; an agent-delivered homebrew-upgrade with include-self-updating that the containment journal shows as brew upgrade --cask --greedy; the same settings read back identical after; and a skip-self-updating control on the same cask that leaves it untouched. Cask INSTALL stays refused, so the fixture is installed by the root over ssh and that is recorded as fixture setup, not executor proof.

Wave 98 live park, 2026-09-07. Existing test package 0.3.53-wave98.a6fe293-test from run 34143775973 was installed on macos26 then macos27 after baseline facts IDs were recorded. Stage is on cask-policy commit a96ae38 with migration steps 001 and 002 and no rebuild. Owner API explicit include-self-updating operation 97e2e7f8-d760-47c8-9c7b-73b201c7db5c and skip-self-updating operation 252f3544-f7a5-4986-b83e-3c6f34f11bf7 both reached macos26 with the selected policy in the journal offer and matching record digest. Both ended target-denied before a start receipt or output capture, and both Owner API targets are failed. No brew upgrade ran, so neither policy is executor proof.

Root fixture setup installed enabled kitty@nightly, version latest, into /Applications/BrewMDM-Wave98-Fixture/kitty.app as the brewmdm service user. Prior deadbeef@nightly attempt was refused because the cask was disabled; no such cask installed. The scoped appdir remains owned by brewmdm. Genuine application preference /Users/rob/.config/kitty/kitty.conf contains font_size 14. Before, after include and after skip reads are identical: bundle inode 918524, mtime_ns 1788729394698647652, config bytes font_size 14 followed by newline, empty defaults export for net.kovidgoyal.kitty, zero persistent Dock entries and zero matching user/system TCC rows. Login-item nonroot read refused authorization; separate sudo sfltool read succeeded, with no fixture item. Dock Keep in Dock action returned bridge on the exact daemon socket but refused menu selection. Kitty launch timed out after appearing as running in Dock. These are empty or refused surfaces, not nonempty preservation proof. FDA is granted to the daemon in fresh live device facts; the shell config and empty defaults would survive without FDA.

Precise resume: first fix the installed executor authoritative state contract. MacOSHomebrewProcessRunner performs outdated JSON collection without greedy, while HomebrewContainmentCoordinator.operationIsAuthorized requires isOutdated for cask upgrades. A latest cask is excluded by that non-greedy collection, so passing an include policy only at process invocation is insufficient. Confirm policy admission separately and add a meaningful real prestate test for latest and self-updating casks under both policies. A new installed package needs a later authorized test release because wave 98 release authority is spent. Preserve this fixture and all evidence; no direct brew upgrade can substitute. Then obtain populated Dock/login and application setting baselines through accepted daemon receipts, restart the daemon before measurement, submit fresh include and skip operations, and require actual execution plus journal and before/after evidence. AC1 and AC4 remain unchecked. Evidence in control-plane codex/wave98-c-before.json, wave98-c-after-include.json, wave98-c-after-skip.json, wave98-c-include-journal.json, wave98-c-skip-journal.json and wave98-c-gui-actions.jsonl.

Wave 98 refusal diagnosis confirmed at 19:37Z: live Owner effective-policy response for macos26 has effectiveRevision 1 and casks.admission open. The service account exact non-greedy outdated JSON query returns formulae [] and casks []. Thus policy admission is not the unresolved prerequisite; the latest fixture fails the isOutdated condition before process invocation. Evidence: control-plane codex/wave98-c-effective-policy.jsonl and wave98-c-outdated-without-greedy.json. Resume at greedy-aware authoritative cask state and its contract tests, then a later authorized installed package and the preserved live witness. Existing package release authority remains spent.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Wave 71: Parked after exact signed-identity and zero-TCC-row readback; PPPC and live cask behavior remain unproven.

Wave 96 supersedes the AC3 console park. The live macos26 device reached through Fleet and its actual device link showed daemon privacy Full Disk Access Granted and App Management Undetermined, together with MDM and endpoint source attribution. The judgement preceded any guest reenrolment. Evidence is control-plane codex/wave96-console-evidence.json and wave96-console-dual-source.png. AC1 and AC4 remain outside this wave: BMA-0078 carries the authorised cask-upgrade contract change, which requires the separately owned protocol cut and greedy decision. No cask-upgrade proof or protocol repin occurred.
<!-- SECTION:FINAL_SUMMARY:END -->
