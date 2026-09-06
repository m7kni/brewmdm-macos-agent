---
id: BMA-0078
title: 'Support cask upgrades, with greedy as an explicit choice'
status: To Do
assignee: []
created_date: '2026-09-06 19:51'
updated_date: '2026-09-06 19:52'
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
- [ ] #1 The operation contract permits upgrade for cask targets, with a batch document recording why the settings-loss gate was lifted
- [ ] #2 The offline mirror still refuses casks atomically, proven by its own test rather than by the schema
- [ ] #3 The containment executor gains a cask upgrade path and greedy is an explicit choice, not a silent default
- [ ] #4 BMA-0062 AC1 and AC4 prove settings survive an in-place upgrade before the gate is lifted in a release
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 just check
- [ ] #2 just --fmt --check
<!-- DOD:END -->
