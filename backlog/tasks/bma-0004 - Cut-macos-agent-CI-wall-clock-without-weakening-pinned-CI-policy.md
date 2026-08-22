---
id: BMA-0004
title: Cut macos-agent CI wall-clock without weakening pinned CI policy
status: Parked
assignee: []
created_date: '2026-08-14 15:44'
updated_date: '2026-08-22 08:21'
labels:
  - ci
  - performance
milestone: wave36
dependencies: []
references:
  - docs/history/issues/0044.md
ordinal: 4000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
## What this is

Cut wall-clock time for `macos-agent` CI on the `macos-mbp14`-labelled self-hosted runner pool, without weakening the supply-chain properties `Scripts/check-ci-policy.sh` byte-pins (`--no-parallel`, `--disable-dependency-cache`, exact action SHAs, `runs-on` counts, cache keys, the packaging build lines). No pinning relaxation is acceptable to make this easier.

## What's done

Baseline was exact-head run `31401477314` at `61eb423`, 7m19s (later re-baselined to `31650134614` at `9f2307977`, 7m48s, after `Scripts/check.sh` gained two more steps). Landed, in order:

- **Both Swift flags investigated and kept, with written findings** (Wave 25). `--no-parallel`: keep — original run `30816340027` showed real load-induced POSIX suite failures (25.13s against a 6.5s bound, etc.); Swift Testing's `.serialized` only serializes within its own suite recursively, so a split-filter gate would need a manually maintained exclusion list that could silently stop protecting a new timing-sensitive suite — no narrower construction preserves the proven property. `--disable-dependency-cache`: keep — a targeted invalidation was tried and reverted (`b1aa1fb`→`9703c37`); `f27d354` (control-plane#29) proved a complete exact protocol checkout alone doesn't repair SwiftPM's unreadable cached repository tree, and a stale cache here is a **correctness** boundary (it can substitute/corrupt the immutable pinned protocol dependency), not just a timing one.
- **Duplicate release compilation removed** (Wave 10 portable-check split `b456f39`, Wave 25 `4bd5fbf` removes the standalone release-build job; `packaging` is now the single release compile).
- **macOS-independent checks moved to `arc-arm64`** (`b456f39`), freeing whole Mac slot-turns.
- **`check-ci-policy.sh` kept in lockstep** with every workflow change throughout.
- Measured improvement, verified independently from run records: baseline `31650134614` (7m48s) → `31659425531` (6m25s), an **18% reduction**.

## What's still open, and why it's stuck

**`.build` cache incrementality (4.4).** Two cache redesigns landed — a run-unique key with exact restore prefix (Wave 25 `72d955e`), then persistent scratch state partitioned by trust namespace/slot/variant/manifest hash (Wave 26 `aa41dfd`) — but **no run has yet shown seconds-level incremental builds**, and the honest reason emerged over waves 26-30: `runs-on: macos-mbp14` matches **five online runners across two different physical machines** (`macmini-*` and `mbp14-*`), and a job cannot request a specific slot (`cache_slot=${RUNNER_NAME%-*}` is derived after scheduling, not chosen). Regrouping wave 26's own numbers by machine rather than by run showed every "fast" observation was a `macmini` (43-58s) and every "slow" one an `mbp14` (206-407s) — a **hardware difference, not a cache effect**, and any timing comparison that doesn't control for machine measures the wrong variable. Waves 27-30 instead instrumented ordinary CI runs to self-report slot name, whether the scratch path pre-existed, and its size/entry count — so a same-slot/same-variant/same-manifest warm/cold pair can be read from normal traffic without needing scheduling control. As of Wave 30, **no such comparable successful pair has yet appeared naturally** (two near-misses: one cold run failed compilation, its matching warm run was cancelled).

**Resume for this box: keep reading ordinary CI runs for a same-slot/same-variant/same-manifest-hash pair where both builds actually completed**, per the wave 27-30 method (`swiftpm_scratch cache_slot=… scratch_path_preexisted=… scratch_path_entry_count=… scratch_path_disk_size_kib=…` log lines) — do not spend a dispatch trying to force one; the alternative (giving each physical machine its own runner label so `runs-on` could pin one) is Rob's runner-configuration to make, not this task's (see macos-agent#61, the same shared-label problem in the signing workflow).

**`mediaanalysisd` suppression on mbp14 (4.5).** Host mutation on mbp14 — explicitly forbidden to agent lanes by a standing fence (an earlier wave was blocked entirely by this before the fence was clarified to mean "reading CI/runner state is fine, mutating the runner host is not"). Rob's call, 2026-08-13: leave mbp14 unchanged and finish the repo-owned work first. **This item stays Rob-owned; do not attempt it from an agent lane.** The UTM VMs (`macOS26.utm`, `macOS27.utm`) stay regardless — Rob's decision, recorded so their ~1 core of ambient cost is not re-investigated as an anomaly.

**Before/after uncontended and contended CI wall-clock pair (last item).** Same runner-topology problem as the cache box — a genuinely controlled pair needs a chosen slot, which isn't available. The 18% figure above is the best evidence obtained; a stricter controlled pair may simply not be obtainable without the Rob-owned runner-label change noted for #61.

Migrated from GitHub issue #44; full original at docs/history/issues/0044.md.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 .build cache demonstrably incremental, with a before/after build duration recorded on the task (4.4).
- [ ] #2 mediaanalysisd suppressed on mbp14 (4.5).
- [ ] #3 Before/after CI wall-clock recorded on this task for both an uncontended and a contended run, against the 3m50s / 8m32s baseline in the original investigation.
<!-- AC:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Wave 36 natural-run observation (no dispatch): a qualifying same-slot, same-variant, same-manifest-hash cold/warm pair completed successfully on mbp14-3. Cold run 31757351150 at 5d06102906db3b4f328adfed9f881ff1047f4afc, job 94635940776: scratch_path_preexisted=false, entry_count=0, disk_size_kib=0; Run Swift tests 310 s. Warm run 31786504319 at b03a84e5640c58dd579a8992ac24195ce35a264d, job 94723497405: scratch_path_preexisted=true, entry_count=10, disk_size_kib=901928; Run Swift tests 153 s. Both independently recompute to manifest hash 6b580bb6b5db9380c75d82f9980f0d1855612910fa56c083ad600c9d6916496e. Observed improvement: 157 s for the combined build-and-test step. This proves the requested natural warm/cold incrementality observation. It does not isolate build-only time or prove causality independent of source changes.

Cross-repository dependency reconciliation: environments BME-0004 owns the multi-machine runner-label topology that this CI wall-clock task requires. Backlog cannot encode the cross-board edge; BME-0004 records the reciprocal note.

WAVE 59 FIFO PROMPTNESS REPAIR. Exact-head green baseline run 32520320571: Swift test slots were 195s on gfmbpvm-4 and 189s on gfmbpvm-2; packaging was 160s and installer 12s. Run 32519418667 attempt 1 failed both Swift jobs at 0.336s/0.333s because the 100ms test timer began before the operation task was admitted. The test-local repair starts the unchanged 100ms clock only after the operation task signals that it is about to invoke the FIFO operation; all four FIFO cases, expected persistence result, threshold and postconditions remain unchanged. Focused EndpointUpdateApplyCompositionTests passed 32/32. CodeRabbit completed with no finding on the repair. Landed at 1ba7d42; exact-head CI pending. Original mediaanalysisd and controlled-slot criteria remain Rob-owned/topology-parked.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Wave 36 found the previously missing natural same-slot/same-variant/same-manifest cold/warm pair and recorded a 310 s to 153 s improvement without dispatching CI. Parked because mediaanalysisd suppression is Rob-owned host mutation and the controlled uncontended/contended wall-clock pairs still require runner labels that can select one physical slot. Resume after that runner-topology boundary changes; do not force a dispatch.

Wave 59 removed the FIFO false timing failure without widening its 100ms threshold and recorded real per-slot baselines. Focused validation passed 32/32 and CodeRabbit found no issue in the repair at 1ba7d42. The task remains Parked on its original Rob-owned host mutation and controlled-slot topology criteria.
<!-- SECTION:FINAL_SUMMARY:END -->
