---
id: BMA-0042
title: Reclaim disk in the macOS CI jobs so gfmbp runner slots stop failing
status: Done
assignee:
  - '@codex'
created_date: '2026-08-21 15:46'
updated_date: '2026-08-21 17:40'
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
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Wave 56 landed the in-job disk reclamation at 4ff6fe5 and proved it in successful exact-head CI run 32508640258. The Swift tests (test) job passed on gfmbpvm-2-1787332728, so this is direct evidence on the formerly failing runner class rather than a run that avoided it.
<!-- SECTION:FINAL_SUMMARY:END -->
