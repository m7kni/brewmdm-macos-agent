---
id: BMA-0067
title: DurableReadFIFO cleanup test fails only under full-suite load
status: To Do
assignee: []
created_date: '2026-08-28 10:53'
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
- [ ] #1 The test is deterministic under a full parallel 'swift test' run, proven by repeated full-suite runs rather than by the filtered case passing
- [ ] #2 If the fix is serialisation or a deterministic signal rather than a longer timeout, that choice is recorded with its reasoning
- [ ] #3 The suite is swept for other wall-clock waits with the same shape and the findings are recorded whether or not they are changed
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
- [ ] #2 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->
