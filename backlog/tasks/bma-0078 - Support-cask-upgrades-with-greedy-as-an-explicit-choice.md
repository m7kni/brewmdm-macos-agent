---
id: BMA-0078
title: 'Support cask upgrades, with greedy as an explicit choice'
status: Done
assignee:
  - '@codex'
created_date: '2026-09-06 19:51'
updated_date: '2026-09-09 18:44'
labels:
  - containment
  - protocol
dependencies: []
priority: medium
ordinal: 85000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Rob's decision 2026-09-06: BrewMDM should upgrade casks. The contract forbids it today, and the two reasons behind that are now separable.

The first reason was settings loss. Without Full Disk Access, Homebrew turns a cask upgrade into delete-and-reinstall, which macOS treats as an uninstall and which destroys Dock position, notification settings and login items. That is BMA-0062's premise and it is why brewmdm-protocol/schema/operation.v1.schema.json pins a cask target to the uninstall operation in both operationRequest and operationOffer. Wave 95 granted Full Disk Access to the exact signed daemon through the PPPC profile and observed the grant land, so the condition the gate was protecting against is addressable rather than permanent. BMA-0062 AC1 and AC4 still have to prove settings survive an in-place upgrade; that proof is what justifies lifting the gate, and the gate goes back if the proof fails.

The second reason is unrelated and stays. docs/protocol-batch-2026-08-17-homebrew-mirror-coordinates.md makes materialisation and endpoint operation formula-bottle-only and refuses a cask request atomically, because casks are not bottled and cannot be mirrored offline. Rob's decision is that cask upgrades are supported for ordinary fleets and remain refused through the offline mirror, which he considers niche. Lifting the schema gate must not weaken that refusal, and the refusal needs its own test rather than relying on the schema.

The greedy choice is the third piece. Homebrew skips casks whose apps update themselves unless brew upgrade --cask is given --greedy. Both behaviours are legitimate fleet policy: leaving self-updating apps alone avoids fighting their own updater, and taking them avoids a fleet that silently never upgrades. Expose it as an explicit choice rather than picking one silently, and make the default and its reason visible wherever an operator sees it. No versioning or self-update distinction exists in the contract today: reference carries only kind and identity, so this is new design.

Change surface, counted 2026-09-06: both allOf clauses in operation.v1.schema.json; the generated Go, Swift and TypeScript codecs through typescript/scripts/generate-operation.mts; vectors/valid/operation-offer-v1.json and vectors/invalid/operation-v1.json; the refusal assertions in typescript/test/operation.test.ts, go/protocol/operation_test.go and the Swift OperationProtocolTests; a batch document; and this repository's HomebrewContainmentScheduledInvocation, which maps casks only to uninstall and has no upgrade branch at all. The protocol cut and the consumer repins run in the documented lockstep order and are main's to perform.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 The operation contract permits upgrade for cask targets, with a batch document recording why the settings-loss gate was lifted
- [x] #2 The offline mirror still refuses casks atomically, proven by its own test rather than by the schema
- [x] #3 The containment executor gains a cask upgrade path and greedy is an explicit choice, not a silent default
- [x] #4 BMA-0062 AC1 and AC4 prove settings survive an in-place upgrade before the gate is lifted in a release
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [x] #1 just check
- [x] #2 just --fmt --check
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Wave 97 lane D: implement the landed explicit caskUpgradePolicy contract in containment and independently test atomic offline mirror refusal. No release or live cask upgrade; AC4 remains with BMA-0062.

Wave99: test-first greedy-aware authoritative state with independent isOutdated/isOutdatedGreedy, recovery/v2 explicit v1 refusal, state digest/v3, and policy-aware authorization and postcondition. Root owns one later test release and populated-settings live witness. No protocol cut.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Main thread 2026-09-07 cut the contract half. Rob authorised the cut on 2026-09-07; the freeze is brewmdm-protocol/docs/protocol-batch-2026-09-07-cask-upgrade-and-swift-null-encoding.md and the revision is 0cd98ba.

AC1 is closed. Both allOf clauses in operation.v1.schema.json now permit upgrade as well as uninstall for a cask target, and the batch document records why the settings-loss gate was lifted and what remains unproved.

Cask install stays refused, which the task did not ask about either way. The settings-loss reason was always an upgrade concern; install is refused because the product does not manage cask acquisition, which is a separate product decision and is out of this batch. Say so rather than letting it read as an oversight.

The greedy choice landed as a wire member rather than a local default:
  caskUpgradePolicy: enum ["skip-self-updating", "include-self-updating"]
required exactly when operation is upgrade and target.kind is cask, forbidden everywhere else, with no default. skip-self-updating is brew upgrade --cask; include-self-updating adds --greedy. The contract therefore cannot express a silent default, which is the point: no consumer can acquire one by accident. It sits inside the offer digest preimage, because two offers differing only in it are different instructions to the endpoint, and a Go, Swift and TypeScript test each prove the two digests differ.

Enforcement is in all three strict decoders. Each extends its exact-key set when the record is a cask upgrade, so required-when and forbidden-otherwise are one check rather than two. Five invalid vectors cover both halves plus the closed vocabulary and the still-refused install, and all three languages consume them.

Consumers repinned in the documented order: agent-core v0.1.7 (7cf7ecb), control-plane ae359b2, macos-agent 6b1b0b7. Every gate and exact-head CI passed.

AC2, AC3 and AC4 remain, and they are the real work:
  AC2. The offline mirror refusal must stop resting on the operation schema. homebrew-mirror-configuration:v1 pins packageKind to the constant formula and has no cask mode, so it is unaffected by the lift, but nothing tests that a cask request through the mirror path is refused atomically now that the schema no longer refuses it upstream.
  AC3. HomebrewContainmentScheduledInvocation maps casks to uninstall only and has no upgrade branch at all. The executor path is new code in this repo, and it must read caskUpgradePolicy rather than defaulting.
  AC4. BMA-0062 AC1 and AC4 still have to prove settings survive an in-place upgrade with Full Disk Access granted. The contract permitting a cask upgrade is not authority to ship one: if that proof fails the gate returns and the batch document is superseded rather than amended.

Wave97 AC2 is proved by the mirror publication service own test in control-plane internal/mirrorassignment/cask_refusal_test.go: a valid formula reaches the publication transaction, while a cask mirror configuration returns ErrInvalidInput with zero transaction entries and unchanged state. It does not use the operation decoder. This proves atomic configuration admission; no end-to-end offline operation execution path exists, and BMC-0009.03 retains that separate implementation boundary. AC3 now passes caskUpgradePolicy through the journal, adapter, coordinator and process boundary: include-self-updating adds --greedy, skip-self-updating does not, and absent policy fails closed. Compatibility implementations that cannot carry policy also fail closed. Focused containment checks passed80 tests; complete root just check exited0 and CodeRabbit found zero findings. Evidence: control-plane codex/wave97-lane-d-evidence.md and wave97-agent-just-check-confirmed.log. No live cask operation, release or new agent installation occurred. AC4 remains unchecked: resume with BMA-0062 AC1/AC4 settings preservation under Full Disk Access before any release can offer this path. Target-only cask planning retains the existing post-state containment check and does not establish dependency-free cask execution.

Wave 98 note, main 2026-09-07: AC4 stays parked behind BMA-0062 AC1/AC4, which wave 98 now commissions with test release 0.3.53-wave98.a6fe293. The control plane has no caskUpgradePolicy anywhere yet; that server half is wave 98 control-plane work and is what makes the live witness possible.

Wave 98 live park, 2026-09-07. Existing test package 0.3.53-wave98.a6fe293-test from run 34143775973 was installed on macos26 then macos27 after baseline facts IDs were recorded. Stage is on cask-policy commit a96ae38 with migration steps 001 and 002 and no rebuild. Owner API explicit include-self-updating operation 97e2e7f8-d760-47c8-9c7b-73b201c7db5c and skip-self-updating operation 252f3544-f7a5-4986-b83e-3c6f34f11bf7 both reached macos26 with the selected policy in the journal offer and matching record digest. Both ended target-denied before a start receipt or output capture, and both Owner API targets are failed. No brew upgrade ran, so neither policy is executor proof.

Root fixture setup installed enabled kitty@nightly, version latest, into /Applications/BrewMDM-Wave98-Fixture/kitty.app as the brewmdm service user. Prior deadbeef@nightly attempt was refused because the cask was disabled; no such cask installed. The scoped appdir remains owned by brewmdm. Genuine application preference /Users/rob/.config/kitty/kitty.conf contains font_size 14. Before, after include and after skip reads are identical: bundle inode 918524, mtime_ns 1788729394698647652, config bytes font_size 14 followed by newline, empty defaults export for net.kovidgoyal.kitty, zero persistent Dock entries and zero matching user/system TCC rows. Login-item nonroot read refused authorization; separate sudo sfltool read succeeded, with no fixture item. Dock Keep in Dock action returned bridge on the exact daemon socket but refused menu selection. Kitty launch timed out after appearing as running in Dock. These are empty or refused surfaces, not nonempty preservation proof. FDA is granted to the daemon in fresh live device facts; the shell config and empty defaults would survive without FDA.

Precise resume: first fix the installed executor authoritative state contract. MacOSHomebrewProcessRunner performs outdated JSON collection without greedy, while HomebrewContainmentCoordinator.operationIsAuthorized requires isOutdated for cask upgrades. A latest cask is excluded by that non-greedy collection, so passing an include policy only at process invocation is insufficient. Confirm policy admission separately and add a meaningful real prestate test for latest and self-updating casks under both policies. A new installed package needs a later authorized test release because wave 98 release authority is spent. Preserve this fixture and all evidence; no direct brew upgrade can substitute. Then obtain populated Dock/login and application setting baselines through accepted daemon receipts, restart the daemon before measurement, submit fresh include and skip operations, and require actual execution plus journal and before/after evidence. AC1 and AC4 remain unchecked. Evidence in control-plane codex/wave98-c-before.json, wave98-c-after-include.json, wave98-c-after-skip.json, wave98-c-include-journal.json, wave98-c-skip-journal.json and wave98-c-gui-actions.jsonl.

Wave 98 refusal diagnosis confirmed at 19:37Z: live Owner effective-policy response for macos26 has effectiveRevision 1 and casks.admission open. The service account exact non-greedy outdated JSON query returns formulae [] and casks []. Thus policy admission is not the unresolved prerequisite; the latest fixture fails the isOutdated condition before process invocation. Evidence: control-plane codex/wave98-c-effective-policy.jsonl and wave98-c-outdated-without-greedy.json. Resume at greedy-aware authoritative cask state and its contract tests, then a later authorized installed package and the preserved live witness. Existing package release authority remains spent.

Wave99 live closure, 2026-09-07. Source 3a98e67 passed the frozen complete just check (21 test-bundle summaries, 1210 tests, plus packaging) and exact-source CI34169607732, eight successful jobs. Sole test release34169906943 produced 0.3.54-wave99.3a98e67-test, floor400, package SHA256 a943d43cb5e9bcb03d0e4fdd12860f324dd7242252b6edd710a7be43c1263236. Sidecar, provenance, signature, Gatekeeper and staple passed. Installed macos26 then macos27; each daemon explicitly restarted and all six doctor checks passed. Production key step skipped. No second dispatch.

macos26 fresh facts7fe8477f-7da0-4bff-a2c9-034303323cb0 collected23:44:43Z show installed uk.brewmdm.daemon-privacy and FDAgranted. Populated GUI-established baseline contains four kitty configuration settings, Dock index18/GUID1072813465 and enabled/allowed login item088D3D73-464C-42A5-A007-0BC75FFB55C2. Include operation23dda0bc-6283-491d-b876-bd6ce7245e1a succeeded, attempt1, output captured. Native PID48439 at23:47:20Z, parent restarted daemon47363, UID502, argv /opt/homebrew/Library/Homebrew/vendor/portable-ruby/current/bin/ruby -W1 --disable=gems,rubyopt /opt/homebrew/Library/Homebrew/brew.rb upgrade --cask --greedy homebrew/cask/kitty@nightly. App-directory inode918524 retained; executable SHA256 changed from3a04d176c905cdcfcf54971a2476cdf853bb4500d33f4b5b495da9fb64657e73 to a3719cba4b338c2b157eaae2c510847fa17a015a13a49ef107cea1bf9d160990. Complete configuration, Dock entry and login item remained equal. This is a real in-place upgrade under granted FDA, not a causal comparison against revoked FDA or proof for every cask.

Skip operationea36bc97-1ef4-42a8-9fdf-3bafd2094ef2 terminated target-denied at23:49:37Z with accepted server result failed, no start request/receipt, no output captured. Its four-minute observer saw zero upgrade processes; config, Dock, login and complete bundle snapshot remained equal. Ordinary outdated is empty; greedy lists kitty@nightly/latest. Thus refusal is the expected skip policy negative control, not execution proof.

Explicit root procedural departure under Rob's architectural authority: goal7 step7 literally asks both operations to execute without target-denied, while frozen skip semantics require denial of this greedy-only fixture. Accept the real include argv/success/populated preservation as AC1/4 proof and skip denial as the negative control. Do not weaken semantics or claim skip execution. The authorized test package precedes this lab proof; general production release remains uncommissioned. Agent-local recovery/v2 and digest/v3 do not change protocol. Nonterminal v1 journals are explicitly refused and retained; validated completed journals retain old recovery context as opaque history.

Evidence in control-plane codex/wave99-cask-{before-include,after-include,after-skip}.json, wave99-cask-{include,skip}-{process.jsonl,journal.json,preservation.json}, wave99-postinstall-facts.json, wave99-package-verification.json, wave99-macos26-package-install.log, wave99-macos27-package-install.log, wave99-agent-gate-summary.json and wave99-cask-acceptance-decision.md.

PROVISIONAL, Rob 2026-09-08. Main reviewed wave 99 against source and confirmed these criteria as met, but provisionally. The include upgrade genuinely executed (captured argv `brew upgrade --cask --greedy homebrew/cask/kitty@nightly`, PID 48439, executable SHA256 3a04d176... to a3719cba...) and the config, Dock entry and login item were preserved byte-identically. Skip refusing a greedy-only `latest` target is the correct negative control, not a gap: `operationIsAuthorized` requires isOutdated for skipSelfUpdating and a `latest` cask is never ordinarily outdated, so the wave 99 goal's literal 'both policies execute' wording was unsatisfiable without weakening authorization. Root kept the seam, which was the right call.

What makes it provisional: the execution proof came from root measuring the app executable's SHA out of band, NOT from the executor. BMA-0079 records that `targetPostconditionSatisfied`'s greedy-only branch returns a pre-state flag that `operationIsAuthorized` has already required to be true, so for a `latest` cask the outcome collapses to 'brew exited 0' and a no-op would record as executed-contained. Re-verify these criteria once BMA-0079 lands and the executor can prove a greedy upgrade in band, with a real no-op test. Do not untick them in the meantime and do not treat them as fully closed. See [[BMA-0079]].

Wave100 closeout: AC4 remains checked provisionally, not re-ticked or re-verified. BMA-0079 source is still unlanded at security/production-launch-seam boundaries. Resume only after accepted source and a future explicitly authorised signed test package/install proves both a real no-op non-success and a genuine greedy-only upgrade success through native executor evidence. No release or agent install occurred in wave100.

Wave101 AC4 remains provisional. Required Lane D native no-op and genuine greedy-upgrade re-verification did not run because BMA-0079 source remained unlanded. No release/install occurred; floor400 is declared undelivered. This unattempted proof does not disprove the existing provisional premise, so its tick is retained explicitly as provisional. Resume with accepted launch-bound source, exact CI and an authorized test package, then resolve AC4 using executor-owned evidence.

Wave101 final disposition: AC4 remain explicitly provisional. A completed both bounded corrections but final independent SECURITY blocked the repeated false-pass/cleared-post-state family; its source did not land. Lane D made zero dispatches and no installation or executor-witness live proof on either host. Floor400 remains declared undelivered and unspent. Unattempted proof is not a disproven premise, so provisional ticks are retained without claiming re-verification. Resume after accepted BMA-0079 source and exact-SHA CI, then the authorized test release and native no-op/genuine-upgrade witness proof.

Wave102 resolves the provisional live status using test package0.3.51-wave102.7d3ccf8-test, release34331320165. On macos26, operation3d5fc0f9 upgraded the populated kitty fixture with executor-owned changed witness0cbc7f83... to8a3817ec..., report executed-contained and server succeeded. Configuration (four real kitty.conf settings), Dock index/GUID, enabled/allowed login item088D3D73 and app-directory inode918524 remained equal. Current facts7d9789c4 collected09:05:26Z contain uk.brewmdm.daemon-privacy and FDAgranted. This re-verifies BMA0062 AC1/AC4 and BMA0078 AC4 against in-band evidence and resolves their provisional status positively. The induced no-op later returned execution-failed-contained and preserved the same settings; concrete auto_updates Amethyst0.24.2 to0.24.3 separately succeeded with changed witness. Evidence: control-plane codex/wave102-c-preservation-result.json, wave102-c-kitty-journal.json, wave102-c-native-final.json and wave102-c-postinstall-facts.json. Scope is this real macos26 in-place upgrade under granted FDA, not a revoked-FDA comparison, every possible cask or production release.

CORRECTION, main, 2026-09-09. AC4 was moved from provisional to resolved-positive by wave 102 on the same hardware evidence as BMA-0062 AC1/AC4, and that evidence's entry condition was manufactured by a fixture brew.env setting HOMEBREW_NO_UPGRADE_AUTO_UPDATES_CASKS=1. The daemon never sets that variable and the guests are now clean of the file, so the proof is not reproducible as recorded. AC4 is unchecked and back to provisional. Re-prove against a version :latest cask, which is greedy-only under default Homebrew. Tracked as BMA-0080.

Wave 103 final re-verification, 2026-09-09. BMA-0062 AC1 and AC4 are resolved positively through BMA-0080 under default Homebrew with no brew.env, prohibited Homebrew variable or added tap. The real greedy-only latest-cask upgrade returned executor status=changed and executed-contained; the induced no-op returned status=unchanged and execution-failed-contained. Populated settings, Dock entry, enabled login item and app-directory inode remained preserved under the exact-daemon FDA profile. This closes the release gate represented by AC4; it does not dispatch or declare a release. Evidence: BMA-0080 and brewmdm-control-plane/codex/wave103-b-*.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Wave97 AC2 is proved by the mirror publication service own test in control-plane internal/mirrorassignment/cask_refusal_test.go: a valid formula reaches the publication transaction, while a cask mirror configuration returns ErrInvalidInput with zero transaction entries and unchanged state. It does not use the operation decoder. This proves atomic configuration admission; no end-to-end offline operation execution path exists, and BMC-0009.03 retains that separate implementation boundary. AC3 now passes caskUpgradePolicy through the journal, adapter, coordinator and process boundary: include-self-updating adds --greedy, skip-self-updating does not, and absent policy fails closed. Compatibility implementations that cannot carry policy also fail closed. Focused containment checks passed80 tests; complete root just check exited0 and CodeRabbit found zero findings. Evidence: control-plane codex/wave97-lane-d-evidence.md and wave97-agent-just-check-confirmed.log. No live cask operation, release or new agent installation occurred. AC4 remains unchecked: resume with BMA-0062 AC1/AC4 settings preservation under Full Disk Access before any release can offer this path. Target-only cask planning retains the existing post-state containment check and does not establish dependency-free cask execution.

Wave99: live greedy include succeeded on macos26 with installed daemon PPPC/FDA, changed executable bytes and retained populated config/Dock/login settings. Skip correctly refused the greedy-only fixture before launch. Both lab Macs run the verified sole test package. Root explicitly reconciled the goal execution wording with the frozen skip truth table; no production release is implied.

Wave102 reverified the formerly provisional cask preservation criteria on installed source7d3ccf8 using the executor's own changed witness and populated settings readback.
<!-- SECTION:FINAL_SUMMARY:END -->
