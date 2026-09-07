---
id: BMA-0078
title: 'Support cask upgrades, with greedy as an explicit choice'
status: Parked
assignee:
  - '@codex'
created_date: '2026-09-06 19:51'
updated_date: '2026-09-07 16:40'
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
- [ ] #4 BMA-0062 AC1 and AC4 prove settings survive an in-place upgrade before the gate is lifted in a release
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [x] #1 just check
- [x] #2 just --fmt --check
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Wave 97 lane D: implement the landed explicit caskUpgradePolicy contract in containment and independently test atomic offline mirror refusal. No release or live cask upgrade; AC4 remains with BMA-0062.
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
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Wave97 AC2 is proved by the mirror publication service own test in control-plane internal/mirrorassignment/cask_refusal_test.go: a valid formula reaches the publication transaction, while a cask mirror configuration returns ErrInvalidInput with zero transaction entries and unchanged state. It does not use the operation decoder. This proves atomic configuration admission; no end-to-end offline operation execution path exists, and BMC-0009.03 retains that separate implementation boundary. AC3 now passes caskUpgradePolicy through the journal, adapter, coordinator and process boundary: include-self-updating adds --greedy, skip-self-updating does not, and absent policy fails closed. Compatibility implementations that cannot carry policy also fail closed. Focused containment checks passed80 tests; complete root just check exited0 and CodeRabbit found zero findings. Evidence: control-plane codex/wave97-lane-d-evidence.md and wave97-agent-just-check-confirmed.log. No live cask operation, release or new agent installation occurred. AC4 remains unchecked: resume with BMA-0062 AC1/AC4 settings preservation under Full Disk Access before any release can offer this path. Target-only cask planning retains the existing post-state containment check and does not establish dependency-free cask execution.
<!-- SECTION:FINAL_SUMMARY:END -->
