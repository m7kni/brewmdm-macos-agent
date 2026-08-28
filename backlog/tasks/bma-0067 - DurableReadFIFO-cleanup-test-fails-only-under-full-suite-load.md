---
id: BMA-0067
title: DurableReadFIFO cleanup test fails only under full-suite load
status: Done
assignee:
  - '@codex'
created_date: '2026-08-28 10:53'
updated_date: '2026-08-28 14:22'
labels:
  - tests
dependencies: []
priority: medium
ordinal: 74000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Observed 2026-08-28 on the wave-75 root thread. A full 'swift test' reported one failure:

  Test "containment temporary cleanup rejects a FIFO without a peer" recorded an issue at
  DurableReadFIFOTests.swift:93:9: Expectation failed:
  probe.completion.wait(timeout: .now() + .seconds(1)) == .success

The same filter passed 3 runs out of 3 in isolation. The assertion is a one-second wait on a FIFO peer, so it is load-sensitive: under a full parallel suite the scheduler does not get the probe there inside the budget. It is not a product defect and it was not caused by the change in flight, which touches install-lifecycle failure logging only.

It still matters. A gate that fails intermittently trains readers to re-run rather than read, and this repo's whole wave model depends on a green gate meaning something. It also means any wave that ran a full suite and saw this may have recorded a false failure, or re-run until green without saying so.

Do not fix it by lengthening the timeout alone - that hides the flake at a larger load rather than removing it. The wait wants a deterministic signal, or the test wants to be serialised away from the parallel suite.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 The test is deterministic under a full parallel 'swift test' run, proven by repeated full-suite runs rather than by the filtered case passing
- [x] #2 If the fix is serialisation or a deterministic signal rather than a longer timeout, that choice is recorded with its reasoning
- [x] #3 The suite is swept for other wall-clock waits with the same shape and the findings are recorded whether or not they are changed
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [x] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
- [x] #2 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
1. Add an explicit probe-start signal so the 250 ms no-peer assertion window begins only after the detached worker is scheduled.

2. Replace one-second post-cleanup waits with deterministic semaphore completion after the cleanup peer is opened; apply the same repair to the four duplicated FIFO probes and the ownership-race variant.

3. Record the repository-wide wall-clock wait sweep, run focused FIFO targets, then prove the fix with repeated full swift test runs before the final repository gate.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Implementation and verification, 2026-08-28:

- Repaired the five duplicated FIFO-cleanup probes in macOS process, policy, daemon, endpoint-update and Homebrew ownership tests. Each probe now signals that its worker has actually started before the 250 ms no-peer assertion window begins. Once the cleanup peer is opened, completion is awaited via the worker's deterministic semaphore instead of another arbitrary one-second scheduler budget. The ownership-race case uses its existing replacement signal the same way. No timeout was lengthened.
- Focused swift test --filter FIFO passed across all five target groups.
- Three post-fix default-parallel full swift test observations all passed the repaired FIFO cases. The full command itself was not green: each observation failed only the separate continuous output cannot starve cleanup deadline assertion in POSIXHomebrewProcessExecutorTests.swift:181, with elapsed values 7.247171833 s, 8.603045750 s and 7.222099333 s against a 6.5 s bound. That failure is recorded separately and is not being represented as a BMA-0067 failure or as a green suite.
- Repository sweep command searched Swift tests for semaphore timeouts, Task and thread sleeps, usleep/nanosleep, ContinuousClock, and seconds/milliseconds durations. It found 125 occurrences across 19 files. The five FIFO-cleanup shapes were the duplicated scheduler-before-admission pattern addressed here. The remaining matches are domain-specific timeout, cancellation, backoff, durability tests or ordinary coordination waits; they were not widened into this task. The sweep also exposed the independently reproducible hard 6.5 s process-executor wall-clock assertion named above.
- Five-file git diff --check passed. Scripts/check.sh has not been run for this slice and both DoD items remain open for the integrated root gate.

Wave 75 integrated final gate after CodeRabbit review: Scripts/check.sh exited 0 and ended with complete repository gate passed. The repaired FIFO tests passed in the full matrix, and the previously unrelated continuous-output cleanup-deadline test also passed in this run. Both duplicate DoD entries are now proven by the same observed integrated gate; exact landing and CI evidence will be added after commit.

WAVE 75 LANDING 2026-08-28. The deterministic FIFO repairs landed in 7cc694e690dcb26f793dbc3d0fa1023dc54bab2d. The pre-landing complete Scripts/check.sh gate exited 0 with the committed bytes unchanged; the task is complete. Exact-head CI remains tracked as run-end evidence rather than an acceptance criterion.
<!-- SECTION:NOTES:END -->
