---
id: BMA-0074
title: >-
  Swift tests (production) hangs indefinitely in
  EndpointUpdateProductionRootVerifierTests and burns the full CI timeout
status: To Do
assignee: []
created_date: '2026-08-30 22:30'
labels:
  - ci
dependencies: []
priority: high
type: bug
ordinal: 81000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
The 'Swift tests (production)' CI job hangs and is killed at its 30-minute bound, so brewmdm-macos-agent currently has NO green exact-head CI. Reproduced twice on the same commit: run 33327104953 attempt 1 and attempt 2, both on docs-only commit 23db7b5.

NOT a capacity problem, and the timeout must NOT be raised again. Wave 81 already raised it from 20 to 30 minutes at 0607921. Normal duration for this job is 5-11 minutes (fbc6ea7 5m17s, 0607921 7m38s, da6464f 11m03s). A jump from 11 minutes to a 30-minute wall on a commit that changed only markdown is a hang, not a slow suite.

EXACT HANG POINT, from the attempt-2 log:

- Suite 'Endpoint update production-root verification'.
- Test 'rejects the signed test rollback without linking the test verifier' started 18:48:24.0797680Z and never emitted a result line.
- Its sibling in the same suite, 'rejects the signed test vector without linking the test verifier', passed 0.001s earlier at 18:48:24.0797100Z. So the manifest path returns instantly and only the ROLLBACK path hangs. That asymmetry is the lead.
- The [swift-test-progress] ticker then logged 'still running (pid 99363)' every 15s from 390s through to the 30-minute bound.
- Post-job cleanup reported 'Terminate orphan process: pid (22077) (swiftpm-testing)' and 'pid (99363) (swift-package)' - the test process does not exit on its own.

SOURCE COORDINATES:

- Test: Tests/BrewMDMEndpointUpdateTests/EndpointUpdateTestRootVerifierTests.swift:184, in the #else (production-variant) branch.
- The test body is trivial: decode a fixture, then #expect two negative verifications. It performs no I/O of its own.
- Path under test: EndpointUpdateProductionRootVerifier.verifyRollbackDirectiveTransport -> EndpointUpdateProductionRootSignatureVerifier().verifyRollbackDirectiveTransport (Sources/BrewMDMEndpointUpdate/EndpointUpdateTestRootVerifier.swift:187 and :150), which is decodeRollbackDirective then verifyRollbackDirective.
- The blocking call is therefore inside decodeRollbackDirective or the production verifyRollbackDirective, not in the test.

Ran on self-hosted runner-2 (/opt/brewmdm-ci/runner-2/_work). Rule out a runner-local cause before changing source: if it reproduces on a different runner it is source, if only on runner-2 it is the host.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 The hang is reproduced deliberately - either locally or in CI - and the exact blocking call inside the rollback verification path is named, with evidence rather than inference
- [ ] #2 The root cause is stated: whether the production rollback verifier blocks on a system trust evaluation, a network fetch, a lock, or something else, and why the manifest path returns instantly while the rollback path does not
- [ ] #3 The hang is fixed at source, or the blocking operation is given a bounded timeout that fails closed - a hung verification must never be indistinguishable from a slow one
- [ ] #4 A regression proves the rollback verification path completes within a bounded time and returns nil for the test vector
- [ ] #5 Swift tests (production) completes in its normal 5-11 minute range on an exact-head run, and the 30-minute timeout is NOT raised
- [ ] #6 Whether the failure is runner-2-specific or reproduces on any runner is stated explicitly, with the evidence for that conclusion
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 just check
- [ ] #2 just --fmt --check
<!-- DOD:END -->
