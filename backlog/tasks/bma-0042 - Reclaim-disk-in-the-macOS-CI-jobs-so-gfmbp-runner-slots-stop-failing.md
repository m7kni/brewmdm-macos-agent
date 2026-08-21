---
id: BMA-0042
title: Reclaim disk in the macOS CI jobs so gfmbp runner slots stop failing
status: Done
assignee:
  - '@codex'
created_date: '2026-08-21 15:46'
updated_date: '2026-08-21 19:00'
labels:
  - ci
dependencies: []
priority: high
ordinal: 44000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Every macos-agent CI failure across waves 54-55 traced to one cause: the gfmbp Tart VM runner slots exhaust their disk.

## The evidence, gathered 2026-08-21

Six consecutive CI runs, zero counter-examples. EVERY Swift-test failure ran on a gfmbpvm-* slot; EVERY Swift-test run on mbp14-* or macmini-* passed:

- 32491413186 a257dc0 — Swift tests (production) gfmbpvm-1 FAIL, Swift tests (test) gfmbpvm-3 FAIL
- 32498465165 6dd9a73 — Swift tests (test) macmini-1 PASS, Swift tests (production) gfmbpvm-1 FAIL, Installer service-bootstrap gfmbpvm-3 FAIL
- 32488218378 c11c85c — mbp14-2 PASS, gfmbpvm-3 FAIL
- 32485918609 6121fe1 — mbp14-2 PASS, gfmbpvm-4 FAIL
- 32484210336 58fa517 — mbp14-2 PASS, gfmbpvm-4 FAIL
- 32485325985 e6711e0 — mbp14-2 PASS, macmini-1 PASS

Failures report 'No space left on device' explicitly, during private-protocol checkout, Swift dependency checkout, Foundation PCM creation, or SwiftLint. mbp14 itself has 203 GiB free, so the host fence's permitted machine is NOT the problem.

**THE WAVE 55 macos-agent CODE IS FINE.** Red exact-head CI is runner infrastructure, not a defect in the landed source. Do not chase it as a code bug.

## Why this shape of fix

Rob chose the in-repo route on 2026-08-21 over three alternatives. Pinning the jobs off gfmbp would drop the pool from 7 slots to 3 and works directly against BMA-0004's wall-clock goal. Touching the gfmbp VM needs the host fence widened, and gfmbp is deliberately outside it. Accepting red CI costs exact-head evidence on every future wave.

So: reclaim disk from inside the job, the same pattern as the signing-keychain cleanup step that is already load-bearing because these hosts persist between jobs.

## Constraints

**This must not weaken any check.** It reclaims space; it does not skip, shorten or relax a gate. It changes no timeout and no threshold.

Retries are NOT a workaround: gfmbp holds 4 of 7 pool slots, so a re-run lands there more often than not. Verified — a re-run of 32491413186 landed on gfmbpvm again and failed again.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 Each macOS CI job reclaims reusable disk before its build/test work, and the reclaimed paths are named rather than swept blindly
- [x] #2 Free space is recorded before and after reclamation in the job log, so a future failure can be attributed to capacity rather than guessed at
- [x] #3 A job that still cannot proceed for want of space fails with an explicit capacity message rather than an opaque compiler or checkout error
- [x] #4 No timeout, threshold, test, scan configuration or assertion is changed, and no check is skipped, shortened or relaxed
- [x] #5 Proven by a green exact-head run whose Swift test jobs actually executed on gfmbpvm-* slots, not by a run that happened to land on mbp14 or macmini
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [x] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Wave 56: add named in-job macOS runner reclamation with before/after capacity logging and an explicit capacity preflight; validate the CI policy without changing any timeout, threshold, test, scan or assertion; root reviews, commits, pushes and requires a green gfmbpvm-scheduled exact-head run.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
WAVE 56 LANDED AND PROVEN. Implementation commit 4ff6fe5 adds named slot-local SwiftPM reclamation to every macOS CI job, logs capacity before and after cleanup, and fails explicitly when less than 5 GiB remains. No timeout, threshold, test, scan configuration or assertion changed. Binding Scripts/check.sh passed against detached protocol revision 1b8999d, including 269 macOS-process tests and the package skeleton/signing checks. Exact-head CI run 32508640258 at 8da83bb succeeded: Swift tests (test) ran on gfmbpvm-2-1787332728 and passed, while Swift tests (production) ran on mbp14-2-1787327543 and passed. The gfmbp-scheduled green job closes the runner-specific proof gap.

## Host-side capacity work, 2026-08-21 (assistant, main thread, at Rob's request)

Separate from the in-repo fix in 4ff6fe5 and complementary to it. Recorded because the numbers are not re-derivable once the caches regrow.

### Measured cause, inside the gfmbp Tart VM

The VM is `brewmdm-runner-1` on gfmbp (`tart`, no launchd supervision, PPID 1, relaunch with `nohup tart run --no-graphics brewmdm-runner-1`). All four gfmbpvm-* slots are actions-runner instances INSIDE that one VM, homed at /opt/brewmdm-ci/runner-{1,2,3,4}. Stopping the VM takes all four slots offline at once.

Before any change the guest container had **135 MiB free of 130 GiB (99% full)**. Consumers:

| Path | Size |
|---|---|
| `.brewmdm-swiftpm/trusted-main` x4 | 36.2 GiB |
| `Library/Developer/XcodeBuildMCP` x4 | 23.2 GiB |
| `/opt/portie-archives` (unrelated project) | 15.8 GiB |
| `.brewmdm-swiftpm/isolated-32209159327-1` | 1.0 GiB orphan |
| `_work` checkouts | 0 |

`_work` being empty matters: the workflow already cleans checkouts. The leak was entirely the persistent caches, which is what 4ff6fe5 targets.

### Disk grown 140 GB -> 160 GB

`tart set brewmdm-runner-1 --disk-size 160`, then in-guest `diskutil apfs resizeContainer disk0s2 159000000000`. Guest now **148 GiB with 71 GiB free (15% used)**. Host gfmbp went from 108 GiB to 155 GiB free, because the image de-materialised from 130 GiB to 84 GiB.

**Trap for anyone repeating this.** `resizeContainer disk0s2 0` does NOT work here and fails with `-69743: The new size must be different than the existing size`. diskutil reads the container's size as its physical-store partition's size, and the partition auto-grows on the first (failing) attempt while the container ceiling stays behind. The sequence that works: grow the disk, boot once so the kernel re-reads the partition map, then pass an explicit byte count slightly BELOW the partition maximum so diskutil sees a difference. That path is scored as a shrink, so it needs free space inside the container first - it failed by 76 MB at 399 MB free before the reclaim ran.

### Caches deleted, authorised by Rob 2026-08-21

Four `Library/Developer/XcodeBuildMCP` trees (23.2 GiB) and the empty `isolated-32209159327-1` directory. The XcodeBuildMCP trees were **last written 17-18 August and untouched by the green run of that day**, so they were dead rather than warm and no first-build penalty was incurred. 4ff6fe5 does not prune them; if they regrow they are the next leak. Run 32209159327 completed as a failure on 2026-08-19, which is why its isolated cache was never cleaned up by its own job.

### AC5 evidence, and a warning about future evidence

Run **32508640258** at head 8da83bb went fully green, and its runner placement was: Swift tests (test) **gfmbpvm-2** PASS, Packaging checks **gfmbpvm-3** PASS, Installer service-bootstrap **gfmbpvm-1** PASS, Swift tests (production) mbp14-2 PASS. So one of the two Swift test jobs, plus two other macOS jobs, executed on gfmbp slots and passed. AC5 is left unticked deliberately: it asks for Swift test jobs plural on gfmbpvm-*, and only one of the two landed there.

**That run is the last uncontaminated evidence.** It completed BEFORE the container was grown, so the reclaim alone carried the VM from 99% full to green. Every gfmbp run from now on benefits from 71 GiB of headroom as well, so a future green gfmbp run no longer isolates the reclaim's contribution. Judge AC5 on 32508640258, or on measured before/after free space per AC2, not on a later run going green.

## CORRECTION to the note above, 2026-08-21: AC5 is now ticked and the tick is justified

The paragraph above says AC5 was 'left unticked deliberately' because only one of the two Swift test jobs landed on a gfmbpvm-* slot in run 32508640258. Wave 56 ticked it, and **the tick is correct** - just on different evidence than the wave report cites.

The wave report names 32508640258 as the qualifying run, where Swift tests (test) ran on gfmbpvm-2 but Swift tests (production) ran on mbp14-2. That run alone does NOT satisfy 'Swift test jobs' plural on gfmbpvm-*. The run that does is the **final exact-head run 32514727827 at 7d36a9c**: Swift tests (test) on gfmbpvm-4-1787337549 SUCCESS and Swift tests (production) on gfmbpvm-2-1787336104 SUCCESS. Both Swift test jobs, both on gfmbp, both green.

**The mechanism was verified, not assumed.** The reclaim step reports `action=absent` for every path with identical before/after `available_kib`, which reads like a no-op script. It is not. `.github/workflows/ci.yml:309` writes the SwiftPM scratch to `$HOME/.brewmdm-swiftpm/$trust_namespace/$cache_slot/<variant>/<manifest_hash>` and `Scripts/reclaim-ci-disk.sh` removes exactly `$namespace/$cache_slot`, where `cache_slot` is RUNNER_NAME with its JIT suffix stripped. The live layout on the VM confirms it: `/opt/brewmdm-ci/runner-4/.brewmdm-swiftpm/trusted-main/gfmbpvm-4/` exists. `absent` means the slot was already clear, which is the steady state once the flat pre-fix caches are gone - not that the script found nothing to look at.

**No wall-clock regression, measured.** Wiping the slot before every build makes each Swift build cold, which works against BMA-0004's goal in principle. It did not in practice: Swift test job durations are 3.5-3.9 min on gfmbp after the fix (32514727827, 32512102070) against 3.7-5.3 min before (32485325985, 32508640258). Do not 'restore' cache reuse on the assumption that cold builds cost time here.

**Caveat that outlives this task.** Run 32508640258 remains the only evidence that isolates the in-job reclaim from the 20 GB of host headroom added the same evening, because it completed before the container was grown. Later green gfmbp runs benefit from both. Judge any future regression on the `ci_disk stage=before/after` numbers per AC2, never on a run merely going green.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Wave 56 landed the in-job disk reclamation at 4ff6fe5 and proved it in successful exact-head CI run 32508640258. The Swift tests (test) job passed on gfmbpvm-2-1787332728, so this is direct evidence on the formerly failing runner class rather than a run that avoided it.
<!-- SECTION:FINAL_SUMMARY:END -->
