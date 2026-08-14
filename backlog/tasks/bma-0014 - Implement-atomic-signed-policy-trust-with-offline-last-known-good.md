---
id: BMA-0014
title: Implement atomic signed-policy trust with offline last-known-good
status: Done
assignee: []
created_date: '2026-08-14 15:50'
labels:
  - historical
dependencies: []
ordinal: 14000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
## What and why

Shipped `BrewMDMPolicy`: enrollment-bound policy-root bootstrap, verified root transition, atomic last-known-good policy acceptance with rollback/equivocation denial, and a pure offline formula/cask admission evaluator. Library-only in this slice — no HTTP fetch, daemon, UI, or Homebrew mutation.

## Architectural decisions (with reasons)

- The durable state has exactly two valid closed variants: `trustOnly` (pinned org/device/root/fingerprint plus highest pinned key epoch, no policy bytes) and `lastKnownGood` (adds cached signing epoch, independent baseline/effective revisions, and exact envelope+payload bytes plus digests). Bootstrap persists only `trustOnly`, never an invented empty-bundle sentinel, so malformed/corrupt state stays distinct from legitimately-absent state and can never enter bootstrap.
- `pinnedRootEpoch` and `cachedPolicySigningEpoch` are kept as separate fields; after a verified N-to-N+1 root transition, every N-only bundle is rejected going forward even though the retained N-signed last-known-good policy remains valid for offline evaluation.
- Same-coordinate retry is idempotent only when the exact authenticated envelope bytes AND the exact canonical payload bytes are byte-identical — digest equality alone is insufficient, closing a hash-collision-class equivocation gap.
- `PolicyTrustStore` exposes one atomic compare-and-swap/transaction over the sole record, never separate load/save calls; bootstrap, transition, and bundle-acceptance all re-read within that one mutation.
- The offline evaluator never resolves taps, aliases, dependencies, or versions; never invokes Homebrew; never removes software; and always denies local paths.

## Negative results / scope boundaries

- Bootstrap authority is deliberately not caller-constructible from current runtime targets — the existing enrollment/device-identity public APIs don't expose the active-key fingerprint plus device-authority version needed to authorize bootstrap, so bootstrap stays uncallable except through a future verified enrollment/re-enrollment adapter. A public protocol context alone never authorizes trust creation.
- No production file-backed `PolicyTrustStore` was built in this child, deliberately — the repository has no installed service identity or fixed administrator-owned state directory yet against which path ownership/durability could be proven. Only the codec/CAS seam and an in-memory conformance store shipped; a future daemon/install child owns the production adapter (fixed owner/path/mode, traversal/symlink denial, stable lock inode, mode-0600 exclusive temp, fsync, atomic same-directory rename, directory-sync).

## Non-guessable specifics

Protocol pinned at exact revision `2de877d63d181319781532299f51084d3b33323e`.

Condensed from GitHub issue #7; originals at docs/history/issues/NNNN.md.
<!-- SECTION:DESCRIPTION:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Shipped `BrewMDMPolicy` — enrollment-bound policy-root bootstrap, atomic root transition, last-known-good policy acceptance with rollback/equivocation denial, and a pure offline formula/cask admission evaluator. From GitHub issue #7.
<!-- SECTION:FINAL_SUMMARY:END -->
