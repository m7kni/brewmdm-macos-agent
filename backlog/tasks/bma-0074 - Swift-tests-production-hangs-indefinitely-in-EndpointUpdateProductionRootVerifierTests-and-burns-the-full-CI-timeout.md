---
id: BMA-0074
title: >-
  Swift tests (production) hangs indefinitely in
  EndpointUpdateProductionRootVerifierTests and burns the full CI timeout
status: Parked
assignee:
  - '@codex'
created_date: '2026-08-30 22:30'
updated_date: '2026-09-19 22:54'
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

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
1. Reproduce the production rollback hang with a bounded targeted test and name the blocking call.
2. Establish source-versus-runner scope from exact CI and local evidence.
3. Add a failing regression that bounds completion, then implement the smallest fail-closed source repair.
4. Run focused Swift validation, the repository gate and formatting gate.
5. Obtain CodeRabbit review, commit explicit paths, push only when no Restricted package build is running, and verify exact-head CI in the normal duration.

Wave 86: bound BlockingContainmentWriteBoundary.waitUntilBlocked with a diagnostic failure that reports the observed write count; isolate containmentSlowProductionBoundaryLeavesDetectableGap; preserve the endpoint-update operation split as a separate diagnostic; capture process and flush-task evidence on first reproduction without raising the suite timeout.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Wave 83 partial evidence (2026-08-31): release run 33383255112 did not reproduce this hang; its repository gate reached the endpoint-update suite and later failed because VersionLockApplicationReceiptReporterTests could not find effective-policy-v2.json under the release mirror checkout. Exact-head CI run 33384198368 at 9a40eb6 reproduced the abnormal duration: Swift tests (production) job 99463010515 started at 11:03:09Z and was still running at 11:14:31Z, beyond the documented 5-11 minute normal range. Earlier evidence proves the same rollback test passed in 0.001s on mbp14-1, then hung on both mbp14-1 and mbp14-2; those are two runner slots on one physical host, so runner-2 specificity is disproven but physical-host specificity remains untested. Existing test/log structure cannot attribute the stop among fixture decoding, the direct production verifier, rollback transport decoding, and the second verifier call. Source inspection proves the production path contains no system trust evaluation, network fetch, or explicit lock and rejects the fixture test-only root before P-256 verification when it runs normally. Resume boundary: split those operations into separately named bounded diagnostic tests, run on a different physical runner, and capture a process stack if one exceeds the bound; only then repair the named blocking call. A generic Swift Testing time limit is diagnostic containment, not a source fix for a synchronous blocked call.

Wave 85 read-only diagnosis (2026-09-02):

CI evidence:
- CI run 33327104953 at head 23db7b5, attempt 1, job 99299084019: cancelled at the 30-minute job bound on mbp14-1 (machine mbp14). The rollback test started 18:22:22.288691Z after its manifest sibling passed in 0.008s. Cleanup terminated orphan swiftpm-testing pid 25665 and swift-package pid 1246.
- The same CI run, attempt 2, job 99303541996: cancelled at the 30-minute job bound on mbp14-2 (same physical machine). The manifest sibling passed in 0.001s at 18:48:24.079710Z; the rollback test started at 18:48:24.079768Z, remained live through the 705-second progress marker, and emitted no result. Cleanup terminated swiftpm-testing pid 22077 and swift-package pid 99363. This disproves runner-slot specificity, but not physical-host specificity.
- CI run 33384198368 at head 9a40eb6, attempt 1, job 99463010515: success on mbp14-1. The job lasted 12m58s, outside the historical 5-11 minute range, but the rollback test itself passed in 0.001s. It is abnormal-duration evidence, not a hang reproduction.
- CI run 33566855737 at head 5d2e841, attempt 1, job 100051909049: success on macmini. The production job lasted 4m18s and the rollback test passed in 0.001s. This demonstrates a clean execution on another physical machine, but an intermittent failure has not been reproduced there.

Source evidence:
- The production test still performs four synchronous operations in one body: fixture JSON decode, JSON encode, direct EndpointUpdateProtocolV1 rollback verification, and production transport verification. The latter decodes transport then invokes the production verifier.
- The relevant test, verifier, CI workflow, and Package.resolved bytes are identical at 23db7b5, 9a40eb6, and 5d2e841. No source or dependency revision change explains the different outcomes.
- The fixture rollback root is test-only. Production verification validates the directive, then rejects it when no production-eligible root matches; it does not reach P-256 verification. Source inspection found no system trust evaluation, network fetch, explicit lock, subprocess, or file access in this path. The remaining possible stop points are the fixture decoder, Foundation/StrictJSONPreflight transport parsing, or Swift runtime/test-process behavior.

Verdict: high confidence that the blocked process is swiftpm-testing while the named rollback test is active; low confidence in any exact blocking call or resource. No source remedy is justified yet. Do not raise the 30-minute timeout.

Resume boundary: split the four operations into separately named diagnostic tests and apply a short Swift Testing time limit only as diagnostic containment (it cannot repair a synchronous blocked call). On the first timeout, capture the swift-package parent and swiftpm-testing child process tree and stacks, then run the targeted production diagnostic on a different physical machine. Repair only the operation named by that evidence.

Wave 85 live stack attribution from final documentation-head CI. Run 33604341805 at exact head 92d5ccf had seven green jobs, but Swift tests (production) job 100164809990 on mbp14-2 ran from 07:36:11Z until the existing 30-minute bound cancelled it at 08:06:36Z. At 17m55s elapsed, the live process tree was bash PID 13259 -> run-swift-test-with-progress PID 13260 -> swift-test PID 13267 -> swiftpm-testing-helper PID 38045. The helper was running BrewMDMEndpointLogStreamingTests, not the previously suspected endpoint-update rollback bundle. A three-second sample at 07:54:56Z succeeded and identified the active test as containmentSlowProductionBoundaryLeavesDetectableGap at ContainmentEndpointLogBufferTests.swift:474. Its task was repeatedly inside BlockingContainmentWriteBoundary.waitUntilBlocked at line 1048; the main thread was idle in the run loop and no flush-task stack appeared in the sample. Source at contract commit e78bbcd sets blocked only when the injected synchronous write count reaches ordinal 3, while waitUntilBlocked polls without a deadline. This proves a second production-suite hang class and disproves treating every timeout as the endpoint-update rollback test. It does not yet prove why the expected third write was not announced or why the flush task was absent. No timeout was increased, the run was not cancelled early, and the sample temp file was removed. Resume by bounding waitUntilBlocked as a diagnostic failure that reports the observed write count, isolating this named test, and capturing the flush task on first reproduction; keep the previously planned endpoint-update operation split as a separate diagnostic because the two hangs are not evidence of one cause.

Wave 86 second-hang containment. BlockingContainmentWriteBoundary.waitUntilBlocked now has a 250 ms diagnostic bound and throws a closed error naming the expected synchronous-write ordinal and observed write count. containmentSlowProductionBoundaryLeavesDetectableGap retains the flush Task, releases safely during unwind, and can no longer poll forever. A focused regression proved an unmet ordinal 3 reports observed count 0 within one second; the formerly hanging named test passed in 0.132 seconds and the regression in 0.021 seconds. The endpoint-update rollback path remains a separate diagnostic: fixture decode, JSON encode, direct protocol verification and production transport verification are now four independently named production tests, each passing in 0.001 seconds. CodeRabbit reported zero findings. The first just check attempt stopped at SwiftLint because the added diagnostic pushed ContainmentEndpointLogBufferTests.swift from 1096 to more than 1100 lines; moving the boundary helper and regression into BlockingContainmentWriteBoundaryTests.swift restored the exact 234-violation baseline, and the complete just check then passed. No task AC closes yet: why ordinal 3 was absent in CI, why the flush task was absent from the sampled stack, the first bounded CI reproduction, endpoint-update exact blocking call/root cause, and physical-host scope remain unproven. Resume on the first bounded diagnostic failure by retaining its observed write count and capturing the flush-task/process stacks; continue to treat endpoint-update as an independent four-operation diagnostic.

Wave 86 exact-head CI after diagnostic containment. Run 33657201352 at contract commit 70e2d0e185f835a175abd8401993ebf019727443 completed successfully with all eight jobs green. Swift tests (production) job 100338597886 ran on one signing runner from 16:48:47Z to 16:53:06Z; its Run Swift tests step completed in 3m59s and the existing 30-minute timeout was unchanged. Swift tests (test) also passed in 7m32s. This proves the bounded containment helper and four-way endpoint diagnostic split do not reproduce either hang on that exact-head execution. It is not the required first bounded failure: no timeout occurred, so there is still no observed missing-ordinal count or flush-task stack from a failing run, and the endpoint-update blocking call, root cause, and physical-host scope remain unproven. AC1-AC4 and AC6 remain open. AC5 is not checked because its literal normal-duration contract says 5-11 minutes while this production job was faster, and a green non-reproduction does not establish the hang's repair.

Wave 86 first bounded CI reproduction. Exact-head CI run 33658302883 at contract commit 519a1c0da4272cf9c117632249be501d9e94eaa7 failed only in Swift tests (test), job 100342301211 on mbp14-2. containmentSlowProductionBoundaryLeavesDetectableGap failed diagnostically after 0.254 seconds: expected synchronous write ordinal 3, observed write count 2. The production-variant Swift job and the other six jobs passed; the same named test then passed locally in 0.137 seconds. Source now narrows the missing ordinal: write 2 is the durable marker preparation, and recordContainment checks task cancellation before starting write 3. The test uses a 35 ms attempt timeout, so a contended marker write can be cancelled after write 2 and before write 3; that also explains why the prior live sample showed no flush-task stack while the test task waited forever. This is the best current root-cause account for the second hang class, but the completed CI run left no live flush task to sample retroactively. Resume by making the pre-blocking persistence path deterministic without weakening the product deadline, retain the bounded observed-count diagnostic, then prove exact-head CI. The endpoint-update rollback hang remains independent.

Wave 86 second-hang root cause and fix-forward. The bounded run at 519a1c0 established observed write count 2. The test double performed real fsync calls after that write while its flush attempt had only a 35 ms timeout; under runner I/O contention, cancellation was checked after the marker write and before write ordinal 3. The flush task therefore completed with the durable marker while the old unbounded waiter remained forever, explaining both the missing third write and the absent flush-task stack in the prior sample. Contract commit a079fccaf64409a1b83c32cca5ea34266e9848b0 keeps the product deadlines unchanged, makes non-target fsync deterministic in the injected write-boundary test, exercises the named case with the production 250 ms wall and 75 ms attempt bounds, and leaves the diagnostic waiter bounded at one second. The named test passed once through just, then 20 consecutive skip-build repetitions, and the observed-count regression passed in 0.022 seconds. The full just check passed. CodeRabbit completed on the m7kni plan with one minor tracker-only suggestion to abbreviate the immutable evidence SHA; it was left because this task records the exact contract-bearing revision. Exact-head CI run 33661054467 passed all eight jobs: Swift tests (production) completed in 6m42s and Swift tests (test) in 7m14s. This fixes the containment-test hang class and closes no BMA-0074 AC because the task acceptance contract is still the independent endpoint-update rollback hang: its exact blocking call, root cause, bounded source remedy and physical-host scope remain unproven.

Wave 87 bounded physical-mbp14 diagnostic (2026-09-03): first rechecked CI/release and SwiftPM mutexes. Exact-head CI 33758441900 at 23a237a completed all eight jobs successfully before the host run; no Restricted package build was queued or active. An isolated _ghrunner checkout at exact macOS-agent 23a237a, protocol 16a4bfb and agent-core e034045 used local immutable mirrors and a unique /private/tmp scratch path. The first human-readable filter selected zero tests and is NOT evidence. `swift test list` then supplied the four fully qualified identifiers. Each was run separately under BREWMDM_BUILD_VARIANT=production; the log confirmed the suite and named test started, and decode, encode, direct verification and transport verification each passed in 0.001 seconds. No test exceeded the post-start sampling trigger, so no process stack was captured. One initial clone attempt failed before build because _ghrunner inherited an inaccessible working directory; a second preparation command also confirmed the known absent /usr/bin/test path but continued safely. One local bundle directory and one remote diagnostic directory were created and explicitly destroyed; no installed-agent, service-store, release or endpoint state changed. This is clean non-reproduction on the same physical host that historically hung, not closure: the exact blocking call, root cause and physical-host scope remain unproven. Resume on the first fully qualified named-test overrun by capturing the wrapper-descendant process tree and /usr/bin/sample stacks before cleanup; do not raise the timeout.

Wave 88 bounded diagnostic park, 2026-09-03. The first pass correctly made no changes after noticing the harness itself was MBP16; the resumed pass used ssh mbp14. Remote contention was initially clear: no queued/in-progress BrewMDM Actions run and no SwiftPM process. Immediately before test listing, an unrelated Xcode package-resolution build became active, so no diagnostic test was started. The attempted production swift test list also stopped before compile or enumeration because the disposable bundle did not have credentialed resolution for the immutable protocol dependency. No fully qualified identifier was obtained and no named test ran; this is neither reproduction nor non-reproduction and no AC closes. The lane created /private/tmp/bma0074-wave88.FwBVUM on mbp14, removed it, confirmed no failed SwiftPM cache remained, and left no process. No source, service, release or installed-agent state changed. Exact resume: wait for an uncontended mbp14 window, supply the already-authorised immutable local protocol and agent-core mirrors to the disposable bundle before resolution, run swift test list and prove each fully qualified identifier starts, then run the four production diagnostics separately with bounded stack capture on the first overrun. Do not raise the 30-minute timeout.

ALTERNATIVE EXPLANATION, main thread 2026-09-04, and it is not a small one. Read BMA-0076 before the next attempt.

Both BrewMDM signing Macs were measured under extreme load while a dispatched release sat queued: mbp14 at load 273 on 10 cores, macmini at 284 on 8. On macmini the load is an entire booted iOS 27 simulator runtime under _ghrunner - m7kni/backlog.md-iOS CI sharing the macOS runner pool - plus diskimagesiod at 197%. Active, not leaked.

A timing-sensitive test on a host at load 285 does not hang because the code is wrong. It hangs because nothing schedules it. That explains the whole observed pattern of this task: reproduces sometimes, on one physical host, and never in a bounded quiet window - which is exactly what wave 87 found when its four fully qualified rollback tests each passed in 0.001s.

This does NOT prove there is no code defect. It proves the evidence gathered so far cannot distinguish a code defect from runner contention, which is a more useful and more honest statement than "did not reproduce". Three investigations have now produced a non-reproduction without recording what else the host was doing at the time.

The next attempt must capture host load before and during the run and report it with the result. A non-reproduction on an unmeasured host is not evidence and should not be recorded as one. The standing constraint on the 30-minute timeout is unchanged - do not raise it.

Wave 89 contention park, 2026-09-04. No diagnostic test was started because both signing Macs were saturated by unrelated repository workloads. mbp14 had 10 CPUs and load 292.26/356.13/221.77 with active iOS simulator/xcodebuild work plus deliberate long-lived VMs. macmini had 8 CPUs and load 114.14/158.39/126.01 with active unrelated simulator and Swift compilation. Zero temporary directories were created or destroyed. This is neither reproduction nor non-reproduction, and no code-defect conclusion or acceptance criterion is claimed. Resume only when one signing Mac has no other repository workload and 1-minute load below its core count; then use immutable mirrors, prove named-test discovery, record load before and during, and sample the first overrun without raising the timeout.

Decision Q (Rob, 2026-09-19, wave129) commissions a bounded reproduction and repair without raising the 30-minute timeout. M1 attempt 1 made two measured bounded runs on macmini; both named tests passed in 0.002 seconds and did not reproduce. mbp14 load exceeded its core count in both available windows, so runner specificity and the blocking call remain unresolved. No timeout or source change was justified. AC1-AC6 and both DoD items remain unchecked. Resume in an uncontended mbp14 window with load below core count, record load before and during, then reproduce and name the blocking call before any repair.

Wave130 decision U (Rob, 2026-09-19): at most two test-variant release dispatches are declared. BMA-0074 uses the uncontended overnight mbp14 window, records host load at every reproduction, and never raises the 30-minute timeout.

Wave130 final diagnostic disposition, 2026-09-19. Attempts 2-4 of 4 used three measured uncontended mbp14 runs. With no competing runner, Swift/Xcode, signing process or occupied runner worktree, the focused transport rollback case passed in 0.001s twice and all five split EndpointUpdateProductionRootVerifierTests passed in 0.002s total. Exact pinned source shows synchronous JSON preflight/decoding and validation followed by production-root lookup; the test-only rollback root is rejected before P-256 verification. No blocking call was evidenced, so adding a timeout would be speculative and was refused. No source changed. Resume on the first measured split-diagnostic overrun: capture the Swift process tree and stack samples before termination, with host load and runner inventory. Never raise the 30-minute CI timeout.
<!-- SECTION:NOTES:END -->
