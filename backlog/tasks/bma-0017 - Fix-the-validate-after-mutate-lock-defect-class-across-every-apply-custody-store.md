---
id: BMA-0017
title: >-
  Fix the validate-after-mutate lock defect class across every apply custody
  store
status: Done
assignee: []
created_date: '2026-08-14 15:50'
labels:
  - historical
dependencies: []
ordinal: 17000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
## What and why

Adversarial hardening of every on-disk custody store in the endpoint-update apply path. In the course of adding adversarial regression coverage, the same defect was found independently in three lock-bearing stores, plus a related unchecked-hard-link variant in a fourth store.

## Recurring defect class — read this before touching any new lock/receipt store

This is one defect, found independently three times: a pre-existing lock inode was silently "repaired" — its owner/mode unconditionally normalized via `fchown`/`fchmod` — *before* the code validated whether that pre-existing state was safe, so the store accepted unsafe filesystem state (a group-writable lock, or a hard-linked lock with shared metadata) instead of failing closed. It hit the apply-failure store (#21), the apply-attempt store (#29, gating the only authorised installer spawn — live-reachable, not theoretical), and the root apply-system lock (#30). A fourth store (#32) carried the same root problem in a different shape: a durable receipt read validated file type, owner/group, mode, and size, but omitted checking link count, so a hard-link alias could retain a stale canonical receipt after the named slot advanced, and `compareAndSet` trusted that unchecked read. **Treat this as a defect class, not four unrelated bugs: any new lock or receipt store added to this codebase must be checked against this pattern proactively — do not assume a new store is safe by analogy to an already-fixed one.**

## The fix pattern (applied identically at #21, #29, #30; adapted at #32)

Use exclusive creation (`O_CREAT|O_EXCL`) for a new lock, and initialize it only after this process creates the inode. Open a pre-existing lock without mutating its owner or mode, and require it to have the exact expected owner/group, mode `0600`, link count 1, and empty size before taking `flock`. Unsafe or ambiguous state fails closed with the existing persistence error rather than being silently normalized into acceptance. For the receipt store, both the public read path and the internal compare-and-set read path independently reject `st_nlink != 1` before decode or mutation — a single shared guard was not assumed sufficient without proving both call sites separately.

## Corrections (framing intact)

- The apply-failure store's pre-existing lock handling was believed safe — this was WRONG. A pre-existing group-writable lock was silently tightened via `fchmod` before validation, so the store accepted unsafe filesystem state instead of failing closed.
- The apply-attempt store opened its lock with `O_CREAT` but not `O_EXCL`, then unconditionally ran `fchown`/`fchmod` before validating the inode — a pre-existing permissive lock was silently normalized and accepted, and a hard-linked lock had its shared metadata mutated *before* link-count rejection could catch it.

## Traps and false-pass mechanisms

The first version of the receipt-store regression test (#32) only proved inode, link count, and bytes were preserved across the fix — which could false-pass a metadata normalization performed just before rejection. It had to be strengthened to also snapshot and compare exact file type/permission bits, owner, group, and size on *both* hard-link aliases before the fix could be trusted.

## Non-guessable specifics

- Root apply-system lock file is named `.endpoint-update-apply-v1.lock`.
- Standing decision, apply-failure store: deliberately IPC-less, carries only one canonical manifest ID; a substituted temporary path must never be followed or overwritten; concurrent writers serialize to exactly one complete, never-torn submitted drop.

Condensed from GitHub issues #21, #29, #30, #32; originals at docs/history/issues/NNNN.md.
<!-- SECTION:DESCRIPTION:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Found and fixed one recurring defect class — validate-after-mutate on a pre-existing lock inode — independently across three apply-path lock stores (apply-failure, apply-attempt, root apply-system lock) plus its hard-link variant in the durable receipt store, with adversarial regression coverage for all four. From GitHub issues #21, #29, #30, #32.
<!-- SECTION:FINAL_SUMMARY:END -->
