---
id: BMA-0041
title: >-
  Make endpoint-log recorder failures visible instead of silently meaning
  policy-disabled
status: Done
assignee:
  - '@codex'
created_date: '2026-08-20 07:06'
updated_date: '2026-08-28 19:03'
labels:
  - endpoint
  - containment
  - security
dependencies: []
priority: high
type: bug
ordinal: 43000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Three defects found by the wave 51 SECURITY verdict against 7e6173d. They are NOT continuations of BMA-0003.02, which is permanently parked at its sixth BLOCK/PARK, and they must not be worked as one. BMA-0003.02's park exists because its CRITERIA were defective twice over - they named an implementation mechanism where they meant a property, first for marker conservation and then for the sequence allocator. These three findings survived the amended contract and were confirmed against landed source, so they are real defects in shipped code rather than artefacts of a retired contract.

This task is deliberately written as properties, not mechanisms. A criterion here says what must be observably true, never which structure achieves it. If a reviewer finds a criterion that names a data structure, that is a spec defect to report, not a design to implement.

**FINDING 1 (High) - production nil means two different things and one of them is a lie.** `endpointLogRecorder()` converts ANY eager outbox-construction failure to `nil`. A startup lock refusal, a persistence failure and a corrupt state file all become indistinguishable from the control plane having disabled streaming by policy. Nothing retries the real constructor, so an endpoint that failed to build its outbox at boot reports itself as policy-disabled for the rest of the process lifetime and the control plane sees an expected absence rather than a fault. This is the most serious of the three: it is a permanent silent failure in production that is INVISIBLE by construction, and it defeats the second detection channel the Seam 1 ruling explicitly relied on.

**FINDING 2 (High) - a one-shot operation loses every window but the first.** A production-shaped one-shot operation whose started and terminal records are more than 250 ms apart flushes only the first window, then exits with the already-present terminal record still in memory and no marker. The terminal record is exactly the one an operator most needs, and a containment operation that spans more than 250 ms is the normal case, not the edge case.

**FINDING 3 (Medium) - an emitted window can be mutated after emission.** Overflow arriving while a selected window persists can mutate that window and reuse its interval on the next flush, so two flushes can claim the same observation interval with different contents.

FROZEN, and a lane proposing any of these has misread the task: do NOT add a counter, sidecar, ledger, queue, second allocator or retained retry owner. The Seam 1 ruling of 2026-08-20 prohibits external ownership machinery and that prohibition is unchanged here. Do NOT reopen marker conservation or exactly-once for records or markers. Do NOT reopen the accepted unattributable residual on the lock-refused discard path - that is BMA-0003.02 criterion #10 and it is settled. Finding 1 is about correctly REPORTING a failure, not about recovering the lost records.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 A caller can distinguish verified policy disablement, a never-yet-configured endpoint, and a local failure to construct the outbox, without reading logs and without a first run being reported as disablement; proven against the production path rather than a seam, an injected reply or a cooperative sleep
- [x] #2 A daemon-side construction failure caused by a transient condition is retried within named attempt and wall-clock bounds, and the bounds are stated in the source rather than implied
- [x] #3 A construction failure that persists past those bounds is discoverable by the control plane rather than presenting as expected absence, using a channel that already reaches it; where no existing channel carries daemon health, the residual is documented with its compensating detection named, as criterion 4 already does for the executor; proven against the production path rather than a seam, an injected reply or a cooperative sleep
- [x] #4 The CONTAINMENT EXECUTOR residual is documented, not implemented: its construction failure is recorded as structurally unreportable from that process, with the reason and the compensating detection channel named
- [x] #5 Every window opened within one operation deadline is represented in the flushed output, including the terminal record, whatever the wall-clock span between first and last record
- [x] #6 A window that has been selected for emission cannot subsequently change its contents or reuse its observation interval
- [x] #7 Scripts/check.sh passes at the landing bytes with its exit status quoted, and the endpoint-log aggregate target reports its full pass count
- [x] #8 A fresh independent SECURITY verdict is obtained against the landed source, by a reviewer given this task and NOT given BMA-0003.02 review history
- [x] #9 Exact-head CI is green at the landing commit with the run id quoted
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [x] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Wave 52: add witnessed-RED tests for all five observable properties, implement bounded construction retry and fault reporting plus complete deadline flushing and immutable emitted windows within the owned endpoint-log files, run focused aggregate and Scripts/check.sh, then root reviews, lands, and requests an independent SECURITY verdict.

Wave 53: own all four verified production surfaces together; add witnessed-RED tests for criteria 1-5; implement bounded construction retry and control-plane-visible fault reporting without external ownership machinery; make operation-deadline flushes complete and selected windows immutable; run focused aggregate plus Scripts/check.sh; root reviews, commits, pushes, and requests a fresh independent SECURITY verdict.

Wave 54: implement the daemon-scoped criteria 1-3 plus endpoint-log criteria 5-6 with witnessed-RED tests, document rather than implement the containment-executor residual for criterion 4, run the focused aggregate and Scripts/check.sh under the single SwiftPM build mutex, then land only after CodeRabbit and a fresh independent SECURITY verdict.

Wave 55 third attempt: witness the three named landed defects RED first (non-cooperative late construction, aggregate multi-window wall time, and cutoff/overflow race); repair only daemon construction/XPC cancellation and endpoint-log buffer deadline/cutoff behavior within the frozen no-protocol/no-new-XPC/no-privilege boundary; run the endpoint-log aggregate and Scripts/check.sh under the SwiftPM mutex; root reviews and lands before a fresh independent SECURITY verdict.

Wave 59: enumerate criterion 1 histories against every representable local state before repair; return one of the three frozen satisfiability outcomes; independently fix only the Low production-witness defect in the granted test file; run the focused 2 → 1 → 7 mutex-first validation; no sixth repair.

Wave 60: write docs/endpoint-log-status-persistence-design.md for the authorised new state and durable endpoint artefact; obtain a fresh independent SECURITY review; land no implementation.

Wave 62: implement the security-reviewed durable endpoint-log status design with P fixed as 0.3.35-wave62.<landing-sha> and F held at 400; prove AC1 and AC3 on production-wired paths, then obtain a fresh independent SECURITY verdict without BMA-0003.02 history.

Wave 63 commissioned repair: use rejected wave 62 stash 78335ea6 as read-only context, re-derive all four BLOCK findings against the clean landed production composition, witness each RED, repair them together without protocol/pin/privilege changes, run the four focused suites and repository gate, then obtain one fresh independent security verdict before landing.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Wave 52 lane 1 parked before mutation. The goal freezes implementation ownership to EndpointLogStreaming.swift, ContainmentEndpointLogBuffer.swift, and their tests, but current landed source catches every recorder-construction error in Sources/BrewMDMContainmentExecutor/main.swift:51-61 and returns nil before those owned types can distinguish failure from policy disablement. Persistent construction failure also has no current control-plane-visible delivery-health representation within the owned surface. No source file changed, no RED test or Swift build ran, and CodeRabbit was not invoked. Resume only after a new goal explicitly owns the containment-executor construction call site and the status/XPC publication vocabulary (plus a protocol revision if the chosen contract requires it); then witness all five criteria RED before repair.

Fresh independent SECURITY verdict against landed f94a3fc: PARK, Critical 0 / High 2 / Medium 1 / Low 0. High: criteria 1-3 need containment-executor construction ownership and a named control-plane-visible fault-publication vocabulary; no retry bounds exist and nil remains ambiguous. High: one production flush selects only the first 250 ms window, so criterion 4 fails. Medium: the selected loss window remains mutable and can reuse its interval, so criterion 5 fails. The review was read-only and ran no tests.

WAVE 52 PARK CAUSE AND WAVE 53 RE-SCOPE, 2026-08-20. Lane 1 parked without changing any source because its frozen ownership excluded the sites the findings are actually about. The goal file gave it `Sources/BrewMDMEndpointLogStreaming/` only, while finding 1 — the one that matters — is about a construction call site in a different target entirely. Authoring defect in the goal file, not a lane failure. Lane 2's independent verdict against unchanged source f94a3fc was PARK C0/H2/M1/L0, which is consistent with no source having changed.

SURFACES VERIFIED TO EXIST, 2026-08-20 — every path below was checked on disk and for the symbol named:
- `Sources/BrewMDMContainmentExecutor/main.swift` — `endpointLogRecorder()` is DEFINED at :51 and called at :21. **This is finding 1's actual home and it was never owned by any lane.**
- `Sources/BrewMDMDaemon/BrewMDMDaemonEndpointLogStreamComposition.swift:195` — `package final class BrewMDMEndpointLogStreamRecorderCell`, the daemon-side composition and status-publication surface.
- `Sources/BrewMDMDaemon/main.swift` — constructs the cell at :45 and passes it at :52 and :256.
- `Sources/BrewMDMEndpointLogStreaming/` — findings 2 and 3.

All four are owned together in wave 53. A lane owning only the streaming module cannot satisfy criterion #1 or #3 no matter how it is routed.

Still frozen and unchanged: no counter, sidecar, ledger, queue, second allocator or retained retry owner; no reopening marker conservation or exactly-once; the unattributable residual on the lock-refused path stays settled. The next reviewer gets this task and the diff, and NOT BMA-0003.02's history.

Wave 53 parked before source mutation on a frozen architecture conflict, not file ownership. The containment executor is a separate process: recorder construction errors become nil at Sources/BrewMDMContainmentExecutor/main.swift:51-61, while the only endpoint-log health publisher is daemon-local and the typed containment report has no endpoint-log fault field. Lane 1 requested the existing daemon-status XPC/status files, tests, and Package.swift; root denied that request because authorizing containment as a status mutator would add the privilege path Wave 53 explicitly forbids. Existing transportRetrying/terminalRefusal vocabulary does not create a legal process-to-daemon channel. No RED test, Swift build, Scripts/check.sh, or CodeRabbit review ran; owned source diff is empty. Fresh independent SECURITY verdict at landed 8b0f0b1: PARK, C0/H4/M1/L0, with High findings against criteria 1-4 and Medium against criterion 5. Resume only after architecture selects an authorized control-plane-visible reporting contract for containment recorder-construction failure and grants its protocol/control-plane/test owners without adding prohibited sidecar, ledger, queue, allocator, retry owner, Mach service, or privilege path; then repair all five properties with witnessed-RED tests and obtain another fresh verdict.

FINDING 1 IS SPLIT — Rob, 2026-08-20. Wave 53's lane parked without changing source and it was RIGHT to. It asked for XPC and daemon-status mutation surfaces so the containment executor could report a construction fault; the root denied that because it implies exactly the privilege path the wave contract prohibits. The park was a correct refusal, not a failure to try.

WHAT THE INVESTIGATION FOUND, verified in source 2026-08-20. Finding 1 was written as one problem and is two, in structurally different processes.

**The daemon can report and must.** `BrewMDMEndpointLogStreamRecorderCell` (`BrewMDMDaemonEndpointLogStreamComposition.swift:195`) is long-lived, holds an admission buffer that retains records until a recorder is installed, and the daemon has an authenticated control-plane channel it already uses. Nothing new is needed. This is also the case that MATTERS most: in a long-lived process a swallowed construction failure persists for the entire process lifetime, which is precisely the permanent silent failure the finding describes.

**The containment executor structurally cannot.** `brewmdm-containment` is a separate short-lived process in its own `.app` bundle, launched by a protocol-cadenced LaunchDaemon. Nothing reads its stdout or its exit status programmatically; its only durable output channel IS the endpoint log stream. So on the failure path, the one channel that could report the failure is the channel that failed. That is the same circularity as the Seam 1 contradiction, and it is not fixable by trying harder.

THE RULING. Fix the daemon side now, under amended criteria #1-#3, which are explicitly DAEMON-scoped. Document the executor residual under new criterion #4. **No protocol change is authorised**, no new Mach service, no XPC surface, no daemon-status mutation from the executor, and no external ownership machinery — every one of those prohibitions stands unchanged.

WHY ACCEPTING THE EXECUTOR RESIDUAL IS CORRECT, and a future reviewer must not re-litigate it. This is the same reasoning that settled Seam 1, and it holds here for the same reason. The control plane knows it issued a containment command, so silence where a report was expected is itself a signal, and device log streaming can be enabled after the fact to investigate. BrewMDM does not claim complete observability on user-controlled machines and must not imply it; it claims a documented best effort with the tools available. Extending the typed containment report to carry a fault code was considered and rejected: it would require protocol write authority that every wave since 39 has withheld, a three-language cut and consumer repins, for one fault code on the less consequential of the two paths.

Criterion #8 is checked: wave 53's independent verdict against unchanged source f94a3fc was PARK C0/H4/M1/L0, confirming the swallowed construction failure, absent retry, missing control-plane fault route, incomplete multi-window flush and mutable/reused loss intervals. A fresh verdict is still required against the LANDED source once #1-#6 are implemented, so the criterion re-opens for wave 54.

WAVE 54 IMPLEMENTATION LANDED. Daemon construction now uses at most 3 attempts across a stated 20-second wall-clock budget, with each attempt bounded to 5 seconds and exponential 1s/2s backoff. A structured timeout race rejects late cancellation-cooperative results and joins the cancelled child so no constructor escapes as unowned work. Persistent exhaustion publishes existing authenticated daemon status as state disabled plus deliveryHealth transportRetrying; authenticated policy disablement remains distinguishable because it is applied only after outbox construction. The separate containment executor residual is documented in docs/containment-endpoint-log-recorder-construction-residual.md; no executor source, protocol, Mach service, XPC surface or privilege path changed. Flush now emits every selected observation window including terminal records, and selected loss state is detached before persistence so it cannot mutate or reuse an interval.

RED evidence: bounded construction expected 3 attempts and 10ms/20ms delays but old code ran through the third failure to a fourth success; multi-window flush produced 1 operation rather than 2 and omitted the terminal window; immutable-window witness observed firstObservedAt 2 rather than 3 on the second operation. After CodeRabbit invocation 1/16 found a major unbounded single-attempt deadline, the new suspended-construction witness first failed to compile because attemptTimeout was absent; after repair it returned in 25-27ms and recorded one persistent fault.

Final evidence: endpoint-log aggregate passed 82 tests (47 streaming, 20 daemon composition, 2 XPC, 11 logging, 2 presentation). CodeRabbit invocation 3/16 completed with zero findings. Final Scripts/check.sh exited 0 with complete repository gate passed; its full test/build matrix, production build, package skeleton, release metadata and endpoint-update manifest signer checks passed. Criterion 9 awaits the fresh independent SECURITY verdict against the landed source; criterion 10 awaits exact-head CI.

WAVE 54 FRESH INDEPENDENT SECURITY VERDICT AGAINST LANDED 76ced7f: BLOCK C0/H1/M2/L0. High: the structured task-group timeout still waits for the cancelled production operation child, while the root-helper identity XPC checked continuation has no cancellation handler. A never-replying request exceeds the 5-second attempt and 20-second overall budgets and never reaches persistentFailure; a late reply can continue through recorder installation before the wrapper discards the late outbox, producing an orphaned installed recorder and then retry/fault publication. The cooperative Task.sleep witness does not model production. Medium: ContainmentEndpointLogBuffer starts a fresh 250ms budget per selected window, so N windows can consume N times the declared operation bound. Medium: flushCutoff releases the lock before beginFlush; concurrent overflow can extend a loss window beyond the captured cutoff, causing the entire already-present window to be skipped by the fixed-cutoff loop. Criteria 1-3, 5 and 7 are reopened. Criterion 4 documentation, criterion 6 immutable selection, criterion 8 final gate and the DoD remain satisfied. Criterion 9 is unsatisfied because the fresh verdict is BLOCK; criterion 10 remains pending CI. Precise resume: make the real XPC-backed construction attempt complete/cancel within bounds and prohibit post-timeout recorder installation; apply one shared 250ms deadline across the complete multi-window flush; atomically capture/select against concurrent window extension; add non-cooperative late-construction, aggregate-wall-time and cutoff-race witnesses; then obtain a fresh independent review. Executor, protocol and new XPC/privilege surfaces remain out of scope. The declared BMA-0041 test release is unused because the security gate blocked it and it is not reallocated.

WAVE 55 DAEMON REPAIR LANDED AT 9ef7fe8. Three required RED witnesses were captured against the pre-repair landed behavior: the genuinely never-replying XPC request failed `outcome.cancelled` and `installations == 0` after cancellation and accepted a late success; the 200-window flush took 19.2275s against a 10s bound; and the cutoff/overflow race skipped the selected loss window. The repair makes the production root-helper identity resolver cancellation-aware with a single resolution gate so cancellation invalidates the connection and a late reply cannot install a recorder; shares one deadline across the complete multi-window flush; and captures the cutoff and first selection under one lock. Focused GREEN: BrewMDMRootHelperDeviceIdentityXPCTests 10/10 and BrewMDMEndpointLogStreamingTests 49/49. Full `BREWMDM_PROTOCOL_ROOT=/Users/rob/repos/brewmdm/.wave55-protocol-1b8999d Scripts/check.sh` exited 0 at the landing bytes, including production build, package skeleton, release metadata, endpoint-update manifest signer, and `complete repository gate passed`. CodeRabbit corrected-diff review completed with one minor suggestion to await the never-replying task directly; dismissed because that would hang forever against pre-fix behavior and erase the bounded RED witness. Criterion 9 now awaits the fresh independent SECURITY verdict against landed 9ef7fe8; criterion 10 awaits exact-head CI.

WAVE 55 FRESH INDEPENDENT SECURITY VERDICT AGAINST LANDED 9ef7fe8: BLOCK C0/H1/M2/L1. High: exhausted construction publishes disabled + transportRetrying only to the in-memory daemon status store; no authenticated HTTP path serializes or reads daemonStatus(), so ordinary authenticated traffic can continue without a control-plane fault signal and criterion 3 is unsatisfied. Medium: first-run configuration refresh failure with no persisted configuration publishes disabled + healthy, indistinguishable from verified policy disablement, so criterion 1 is unsatisfied. Medium: the new cancellation witness exercises the resolver seam but never activates a connection, obtains a proxy, or sends the real XPC request; the late reply is injected manually, so criterion 7 does not prove the production path. Low: the cutoff/overflow witness does not force overflow between cutoff capture and selection, so the previous split-lock implementation can pass and criterion 7 remains unproven. Properties 2, 4, 5, 6 and 8 remain satisfied. Resume by adding an existing authenticated control-plane-visible daemon fault read without a new XPC or privilege surface, distinguishing initial refresh failure from verified disablement, and replacing both witnesses with forced production-path interleavings; then obtain another fresh independent verdict. Exact-head main CI run 32488218378 failed before proof with No space left on device. The declared BMA-0041 test release is unused because the security verdict BLOCKED it and is not reallocated.

CRITERIA AUDIT, read-only, assistant main thread, 2026-08-21. Rob commissioned this instead of a fourth repair attempt. VERDICT: **criterion 3 is defective; criterion 7 is defective; criteria 1 and 5 are sound.** No source, test or status changed by the audit.

WHY AN AUDIT RATHER THAN A REPAIR. Wave 54 verdict C0/H1/M2/L0; wave 55 verdict C0/H1/M2/L1. Identical High and Medium counts across two rounds of real, competent repair work, with a new Low. That is doc-0002's explicit tell -- 'when several reviews block the same lane and each fix spawns new findings, the criterion is the suspect, not the lane and not the reviewer' -- and it is the shape that cost five waves on BMA-0003.02 and twelve across the tap pair. The assistant argued on 2026-08-20 that this lane was CONVERGING and authorised the wave 55 repair on that basis. **That was WRONG**: two rounds later the counts have not moved.

**CRITERION 3 IS THE BMA-0003.02 DEFECT, EXACTLY.** It reads '...observable to the control plane as a fault rather than as expected absence, OVER THE AUTHENTICATED CHANNEL THE DAEMON ALREADY HOLDS'. That final clause names an implementation MECHANISM, and **the named mechanism does not exist**. Verified on disk at 6dd9a73: daemonStatus() has exactly two consumers -- Sources/BrewMDMXPC/DaemonStatusXPC.swift, which is the LOCAL read-only companion over XPC, and Sources/BrewMDMDaemon/HomebrewRemoteOperationComposition.swift:157, a local gate check. **No authenticated control-plane path serializes or reads it, and none ever has.** The authenticated channel the daemon holds carries enrolment, policy, inventory and receipts; it has never carried daemon status. So the criterion instructs the lane to use a resource that is unavailable on the path that needs it -- the precise wording of the BMA-0003.02 correction. Every attempt to satisfy it must either invent a new reporting surface, which is a protocol/route change withheld since wave 39, or fail review. Two lanes have now failed review on it.

**THE PROPERTY CRITERION 3 MEANS** is that a persistent construction failure must be DISCOVERABLE rather than presenting as expected absence. Note that criterion 4 already accepted exactly this shape of answer for the executor: structurally unreportable, with the compensating detection channel named, because the control plane knows it issued the command so silence where output was expected is itself a signal. **The same reasoning applies here** -- the control plane issued the log-stream configuration, so a configured-but-silent endpoint is distinguishable from a disabled one using data the control plane already holds. Accepting that for the daemon as well as the executor makes criterion 3 satisfiable without any new surface. Rejecting it means authorising a new reporting surface, which is a separate decision and a separate task.

**CRITERION 7 IS A MECHANISM CRITERION** -- 'proven by a test witnessed RED against the current landed source before it is made green, and the RED output is quoted'. It mandates a testing PRACTICE, which the operating model already requires for bug fixes, rather than a property of the system. This is the same defect removed from BMA-0025 AC1 on 2026-08-21. It is now doing active harm: two of wave 55's four findings are about WITNESS QUALITY (the cancellation witness never activates a connection or sends a real XPC request; the cutoff witness does not force overflow between capture and selection) rather than about system behaviour. Those are legitimate concerns, but they belong as a PROOF-STRENGTH clause on each property -- 'proven against the production path rather than a seam or an injected reply' -- not as a standalone criterion a reviewer can block on independently.

**CRITERIA 1 AND 5 ARE SOUND.** Criterion 1 is already property-shaped ('a caller can tell X apart from Y') and wave 55's Medium against it is a genuine behavioural gap, not a wording defect: a first-run refresh failure with no persisted configuration publishes disabled+healthy, indistinguishable from verified disablement. That is fixable by publishing a third, never-configured state. Criterion 5 is satisfied and stayed satisfied.

PROPOSED REPLACEMENTS, property-shaped, with proof strength folded in:

1. A caller can distinguish verified policy disablement, a never-yet-configured endpoint, and a local failure to construct the outbox, without reading logs and without a first run being reported as disablement.
2. (unchanged, satisfied) Transient construction failure is retried within named attempt and wall-clock bounds stated in the source.
3. A construction failure that persists past those bounds is discoverable by the control plane rather than presenting as expected absence, using a channel that already reaches it; where no such channel carries daemon health, the residual is documented with its compensating detection named, as criterion 4 already does for the executor.
5. (unchanged, satisfied) Every window opened within one operation deadline is represented in the flushed output including the terminal record, whatever the wall-clock span.
7. REMOVED as a standalone criterion. Each property above is instead proven against the PRODUCTION path -- a real request, a real cancellation, a forced interleaving -- and not against a seam, an injected reply or a cooperative sleep.

**A REWRITTEN CRITERION IS NOT A PASSING REVIEW.** Whatever is adopted still faces a fresh independent verdict against landed source, from a reviewer not given BMA-0003.02 history.

AUDIT APPLIED, 2026-08-21. The criteria above are the audited set. Three changes: criterion 1 now names the never-yet-configured state explicitly, so a first run cannot be reported as disablement; criterion 3 drops the phrase 'over the authenticated channel the daemon already holds' -- a mechanism that does not exist -- and states the discoverability PROPERTY with the documented-residual escape criterion 4 already uses; and the standalone red-first criterion is REMOVED, with its proof strength folded into criteria 1 and 3 as 'against the production path rather than a seam, an injected reply or a cooperative sleep'. Old numbering 8/9/10 is now 7/8/9. Criteria 2, 4, 5, 6 and 7 are satisfied and carried forward checked, matching the wave 55 verdict's 'properties 2, 4, 5, 6 and 8 remain satisfied'.

Red-first testing is still expected of any repair; it is simply no longer a criterion a reviewer can block on independently of behaviour.

WAVE 56 IMPLEMENTATION LANDED AT c4267bc; FRESH INDEPENDENT SECURITY VERDICT BLOCK C0/H1/M1/L1. The documented-residual control-plane route is truthful and accepted; no new reporting surface is required. High: persistent construction failure and never-yet-configured refresh failure still publish the same local disabled plus transportRetrying state, so criterion 1 remains ambiguous. Medium: a thrown hasVerifiedConfiguration read, including lock contention, is converted to false and can overwrite a previously verified enabled, disabled or expired status. Low: criterion 3 lacks a production-wiring test that drives actual construction failure through main.swift rather than a substituted constructor/probe. Resume by (1) giving construction failure a distinct existing-surface local representation from never-configured failure, (2) retaining the last verified status when the verification read errors, with lock-contention proof, and (3) adding a production-path witness through main.swift; then run the focused and binding gates and obtain a new independent security verdict. The declared BMA-0041 test release is unused because the verdict BLOCKed and is not reallocated.

EXACT-HEAD PRODUCT CI. Run 32512102070 completed success at landing commit c4267bc. Criterion 9 is satisfied independently; criteria 1, 3 and 8 remain open under the C0/H1/M1/L1 security BLOCK, so the task remains Parked and the test release remains unused.

WAVE 57 IMPLEMENTATION LANDED AT 67e7a7c; FIFTH FRESH INDEPENDENT SECURITY VERDICT BLOCK C0/H1/M1/L1. RED-first evidence captured four failed expectations before repair. Focused composition bundle passed 24/24 and the complete Scripts/check.sh repository gate exited 0. Construction exhaustion now uses the existing local disabled + signingUnavailable representation; never-configured refresh remains disabled + transportRetrying; thrown verification reads preserve an already-populated last verified enabled, disabled, or expired status; and the executable target is directly exercised. CodeRabbit invocation 1/14 completed with zero findings.

The fresh reviewer still found the same three boundaries: High, disabled + signingUnavailable can also arise after enabled -> signing failure -> verified disablement, so criterion 1 remains ambiguous for that history; Medium, after restart the ephemeral status store begins disabled/healthy, so a first thrown verification read preserves the default rather than reconstructing a persisted enabled or expired status; Low, the production witness can fail while loading the root-helper key before the actual outbox constructor and asserts only aggregate nil. The documented-residual route for criterion 3 remains accepted; no new reporting surface is required. Trajectory is unchanged from wave 56: C0/H1/M1/L1 -> C0/H1/M1/L1. Under the wave 57 stop rule, a fifth verdict on the same three boundaries reopens the criterion-versus-lane question; no sixth repair was attempted.

EXACT-HEAD CI. Run 32519418667 at 67e7a7c failed on attempt 1 only in both Swift jobs because the pre-existing EndpointApply FIFO promptness witness took about 0.33s while still returning persistence. Disk was healthy: test runner available_kib 65288204 before / 67499616 after; production 65288204 before / 67493188 after. One unchanged failed-job rerun passed both Swift matrices, making attempt 2 and the overall exact-head run successful. The BMA-0041 test release remains unused because the fresh SECURITY verdict BLOCKed. Criteria 1, 3 and 8 remain open; criterion 9 remains satisfied.

## FIFTH VERDICT: Rob authorised a CRITERION STATE-SPACE AUDIT, not a sixth repair - 2026-08-21

Wave 57 landed a repair at 67e7a7c that targeted wave 56's three named boundaries exactly, with witnessed RED, focused 24/24, full local gate green and CodeRabbit clean. The fifth independent verdict returned **C0/H1/M1/L1 on the same three boundaries** - the second consecutive identical trajectory.

**The findings are not repeats; they are the ADJACENT case each time. That is the diagnosis.**

| | Wave 56 finding | Wave 57 finding after the repair |
|---|---|---|
| High | construction failure and never-configured both publish `disabled` + `transportRetrying` | `disabled` + `signingUnavailable` also arises after enabled -> signing failure -> verified disablement |
| Medium | a thrown `hasVerifiedConfiguration()` overwrites a verified status | after restart the ephemeral store begins disabled/healthy, so a first thrown read preserves the default instead of reconstructing persisted state |
| Low | no production-wiring witness at all | the witness can fail loading the root-helper key BEFORE the outbox constructor, and asserts only aggregate nil |

Each repair collapsed the named collision and the reviewer found the next one **on the same criterion**. That is not a lane failing to try; it is the signature of a criterion whose demand exceeds what the permitted surface can express.

**THE HYPOTHESIS TO TEST FIRST, before writing any code.** Criterion 1 requires a caller to separate a set of HISTORIES - verified disablement, never-configured, construction failure, signing failure followed by verified disablement, and now post-restart-unknown. The existing local surface has a finite vocabulary of representable states, and no new reporting surface is permitted. **If the number of histories that must be distinguishable exceeds the number of distinct states the surface can represent, criterion 1 is unsatisfiable by construction** and every further repair will keep trading one collision for another.

So the audit's job is a counting exercise before it is a design exercise: enumerate every history the criterion must separate, enumerate every state the existing surface can actually represent, and put them side by side. Three outcomes, each a decision rather than a repair:
- they fit, and the collisions are genuine implementation defects worth a sixth repair;
- they do not fit, and criterion 1 must be narrowed to the distinctions that carry operational weight;
- they fit only with a new state, which is a NEW SURFACE and therefore Rob's scope decision, not a lane's.

**THE MEDIUM MAY BE STRUCTURALLY UNSATISFIABLE AND MUST BE CALLED OUT IF SO.** Wave 57's Medium asks that a first thrown verification read after restart reconstruct a persisted enabled or expired status. The status store is **ephemeral by design**, and the frozen constraints forbid a counter, sidecar, ledger, queue, second allocator and retained retry owner - that is, they forbid the persistence such reconstruction requires. **Reconstructing state that was never persisted is not a defect the lane can fix.** Either persistence is authorised, which is a real scope expansion on a security-gated task and Rob's call, or the criterion must accept the ephemeral default after restart and say so explicitly.

**THE LOW IS A GENUINE, NARROW TEST DEFECT** and is not part of the audit question. The production witness can fail while loading the root-helper key before reaching the outbox constructor, and asserts only an aggregate nil, so it does not prove what it claims. Fix it whatever the audit concludes.

**What is NOT in question and must not be re-litigated.** The documented-residual route for criterion 3 is accepted by two consecutive independent reviewers. No new reporting surface is required for it. The containment-executor residual under criterion 4 is settled. Criteria 2, 4, 5, 6 and 7 remain satisfied.

**This is the same method that cleared the wave 54-55 deadlock**, where criterion 3 named an authenticated control-plane channel that did not exist. That audit was right, and the proof is that the structural blocker has not reappeared in either verdict since. Apply it to criterion 1's state space now rather than after a seventh.

## WAVE 58 DID NOT START THIS. THE AUDIT IS STILL THE NEXT ACTION - 2026-08-22

Wave 58 spent its pool on the agent-core extraction and never reached this lane, so no criterion-1 satisfiability verdict exists. **Nothing about the audit boundary recorded on 2026-08-21 has changed and none of it needs re-deriving.** Carry it forward verbatim: enumerate the histories criterion 1 must separate against the states the permitted local surface can represent, return one of the three outcomes, say plainly if the Medium is structurally unsatisfiable given the ephemeral status store and the frozen no-persistence rule, and fix the Low regardless.

This is now the **highest-value unstarted item on either board**, because it is the only one that can retire a four-wave review loop rather than add code. Sequence it early enough that the SwiftPM mutex does not squeeze it out again.

WAVE 59 STATE-SPACE AUDIT. Verdict: outcome 3 — criterion 1 fits only by adding a new state, which is a forbidden NEW SURFACE and requires Rob's scope decision. Construction exhaustion and enabled -> signing failure -> verified disablement can both be disabled + signingUnavailable + no expiry + acknowledgement 0; acknowledgement cannot distinguish them. The Medium is structurally unsatisfiable under the frozen boundary because the status store is ephemeral and a first thrown verification read after restart cannot reconstruct state that was never persisted. The genuine Low test defect was fixed at 909be94: the production witness now uses a deterministic successful root-helper signer, proves three successful key loads, and reaches outbox construction failure. Focused composition validation passed 24/24. CodeRabbit was skipped per the audit/test-only lane contract. The declared BMA-0041 test release is unused because no product bytes changed.

## AUDIT ACCEPTED, AND ROB AUTHORISED THE NEW STATE - 2026-08-23

**The audit did its job and is not to be repeated.** Verdict: frozen outcome 3 - criterion 1 fits only by adding a new state. Construction exhaustion and signing failure followed by verified disablement both produce the same existing state, and acknowledgement cannot separate them. The Medium is structurally unsatisfiable while the status store stays ephemeral. Five verdicts of C0/H1/M1/L1 were the criterion failing, not the lane and not the reviewer. The narrow Low was repaired at `909be94` with focused 24/24, and CodeRabbit was correctly skipped for an audit and test-only lane.

**Rob's decision: authorise the new state PLUS the persistence surface.** Narrowing criterion 1 to the operationally meaningful distinctions was the audit's own recommendation and was NOT taken. Criterion 1 and the Medium are to be satisfied as written.

**This is a security surface expansion and must not be run as a sixth repair.** The status store is ephemeral BY DELIBERATE DESIGN; persisting it creates a durable artefact on the endpoint that did not previously exist. So the sequence is design, then an independent adversarial security review of the design, then implementation - not implementation first.

**Frozen constraints the new surface does not get to relax:**
- **No new Mach service, no new XPC surface, no new privilege path.** Persistence is a durable artefact, not a new channel. If the design finds it needs one of those, it STOPS and returns the question rather than adding it.
- The root helper does **signing only**. Never Secure Enclave.
- The persisted status is endpoint state and must be treated as such: say explicitly where it lives, what its file permissions are, which processes can read it, what happens when it is absent, corrupt, or written by an older build, and what an unprivileged local reader learns from it.
- **Absence must not be indistinguishable from a legitimate state.** The whole point of criterion 1 is separating histories; a persistence layer that silently degrades to the old collision on first read has bought nothing.

**The design must state which specific colliding histories the new state separates, and which - if any - it still cannot.** Outcome 3 said criterion 1 fits *only by* adding a state; it did not say one state is sufficient for every history. If the enumeration shows a second state is needed, say so in the design rather than discovering it in the fourth review.

WAVE 60 DESIGN COMPLETE, IMPLEMENTATION DEFERRED. Added docs/endpoint-log-status-persistence-design.md for the authorised new-state and durable endpoint-state surface. Initial SECURITY review BLOCKed C0/H1/M1/L1; design-only repair resolved all findings. Fresh review at SHA-256 2cf37603dc6f1084e1d3bbdcc1f797abc034a387b613a42e987ca06c37f2d30a returned PASS C0/H0/M0/L0. Concrete release coordinate P and rollback floor F must be frozen before later implementation. No production implementation or Swift build; CodeRabbit correctly skipped.

DECISION 2A -- Rob, 2026-08-23. The implementation wave selects release coordinate P and rollback floor F from the endpoint-update release ledger in docs/endpoint-update-release.md at the time it starts, BEFORE writing code. Option B (freeze explicit P and F values now) was REJECTED -- values frozen now go stale against a ledger that moves, and rollback_floor is a monotonic counter whose only durable home is that table.

The reviewed design is landed and is NOT re-litigable: docs/endpoint-log-status-persistence-design.md at 8df6a91, repaired digest 2cf37603dc6f1084e1d3bbdcc1f797abc034a387b613a42e987ca06c37f2d30a, independent verdict PASS C0/H0/M0/L0. Build on it. Implementation remains deferred until a wave commissions it with P and F read from the ledger.

WAVE 62 SECURITY STOP, 2026-08-23. Implementation reached focused GREEN locally: BrewMDMEndpointLogStatusStoreTests 2/2, BrewMDMDaemonEndpointLogStreamCompositionTests 24/24, DaemonStatusXPCTests 21/21, and BrewMDMStatusViewModelTests 35/35; git diff --check passed. The single authorised fresh SECURITY reviewer received no BMA-0003.02 history and returned BLOCK C0/H3/M1/L0. High findings: (1) awaiting-approval snapshots still hard-code disabled, violating first-run truth; (2) production never reads the persisted status, so restart fallback and unsupported-format latching are absent; (3) non-null expiry is encoded numerically but decoded as a string, so enabled/expired states fail readback. Medium: an empty crash-created temporary artifact cannot be cleaned up, preventing later persistence. Per the goal stop rule there was no post-verdict repair and no second reviewer. Resume in a newly commissioned implementation-and-review wave at these four findings; rerun RED/GREEN and obtain a fresh independent verdict. No BMA-0041 code is landed in Wave 62.

ROB DECISION 2026-08-24: repair COMMISSIONED for wave 63, against the recommendation to keep it parked. One lane owns all four BLOCK findings together, against the PRODUCTION-WIRED path, not the test composition: (1) awaiting-approval derived from durable state rather than hard-coded disabled; (2) the production composition actually reads the persisted status; (3) expiry encode/decode agree on one representation; (4) an empty crash temporary file cannot prevent persistence. Re-run the four focused suites (status store, daemon composition, XPC, app presentation) AND take a fresh independent security verdict. The rejected wave 62 bytes are stash@{0}, stash commit 78335ea61374f30dbf2683481804ae9dda5f2164 - read them for context, do not land them. Green focused suites do NOT close AC1/AC3/AC8; only a non-BLOCK independent verdict does.

WAVE 63 REPAIR REACHED GREEN LOCALLY BUT SECURITY BLOCKED. RED was witnessed before implementation: the focused store suite failed to compile because landed source lacked the neverConfigured, constructionFailed and statusUnavailable vocabulary and awaiting-approval endpoint-status input. The repair then passed status persistence 2/2, daemon composition 25/25, XPC 22/22, app view-model 35/35, supplementary daemon status-store 7/7 and native presentation 1/1. CodeRabbit used the m7kni plan and returned zero findings. The first complete Scripts/check.sh run passed source tests and production build but failed the packaging pin validator after SwiftPM rewrote the protocol identity; retaining the new manifest originHash while restoring canonical protocol identity resolved the churn without changing either revision. The second complete gate ended with complete repository gate passed. Protocol remained 1b8999df67e7f45f3a2b829b042a6509a9a9949d and agent-core remained v0.1.1.

FRESH INDEPENDENT SECURITY VERDICT: BLOCK C0/H1/M1/L0. High: clean uninstall does not remove endpoint-log-status.v1, its lock, or its temporary sibling. If the service home is retained for a pre-existing account, a later install can inherit eligible persisted enabled/expired fallback, violating fresh-install and teardown semantics. Medium: a rename followed by directory-fsync failure is commit-indeterminate, but the store publishes statusUnavailable and permits the next persist without first taking the lock and reading back which bytes committed. Resume by adding explicit uninstall removal plus absence proof for all three fixed artifacts, and by reconciling post-rename fsync ambiguity through a locked canonical read before any later mutation. Re-run witnessed RED/GREEN, CodeRabbit, the complete gate and a fresh independent security verdict. The rejected Wave 63 bytes are retained in the named stash recorded below; do not apply or resume older rejected stashes.

REJECTED BYTES RETAINED UNSTAGED in stash@{0}, stash commit 95a187f67383d4dc2d725d953a7a8cdc8fe7d969, message: wave63 BMA-0041 SECURITY BLOCK durable status repair. Older rejected BMA-0045 and Wave 62 BMA-0041 stashes remain at stash@{1} and stash@{2}. No source from the blocked repair landed.

STASH AUDIT 2026-08-24, before wave 64 — READ THIS BEFORE RESUMING.

`git stash show` LIES ABOUT THIS STASH. `stash@{0}` (`95a187f67383d4dc2d725d953a7a8cdc8fe7d969`, 'wave63 BMA-0041 SECURITY BLOCK durable status repair') lists 11 modified files and NO new ones. It was made with `-u`, so two untracked files live in its third parent `stash@{0}^3` = `6ef3632d482f` and are invisible to `stash show`, `stash show --stat` and `stash show --name-only`:

- `Sources/BrewMDMDaemon/BrewMDMEndpointLogStatusStore.swift`
- `Tests/BrewMDMDaemonTests/BrewMDMEndpointLogStatusStoreTests.swift`

Those two ARE the durable status store — the substance of this task. `Package.swift` in the stash references the source file, so an auditor reading `stash show` sees a manifest entry for a file that appears nowhere and concludes the implementation was lost. It was not. `git stash apply` restores all thirteen files. Inspect with `git ls-tree -r stash@{0}^3` and `git show stash@{0}^3:<path>`.

The wave 62 stash has the identical shape: `stash@{2}`, untracked parent `57afc40b7bcc`, same two files.

NOT A PIN CHANGE, do not 'restore' it. `Package.resolved` in the stash differs by exactly one line, `originHash`, which SwiftPM derives from `Package.swift`. Every pin is byte-identical: protocol `1b8999df67e7`, agent-core `v0.1.1`/`5918583c`. The goal's no-pin-change constraint is not violated.

MINOR SEQUENCING NOTE: `stash@{1}` (BMA-0045) also edits `Package.swift`, at roughly line 255 against this stash's 235-237. Twenty lines apart, so they should merge, but if both are applied in one tree apply BMA-0045 first and re-read the manifest before building.

Wave 64: BLOCK C0/H1/M0/L0. Focused RED proved missing uninstall cleanup and ambiguity overwrite; focused GREEN passed 22 XPC, 64 daemon/status/lifecycle, and 54 presentation tests. The production uninstaller does not wait for daemon exit after launchctl bootout, so a late writer can recreate the lock/status after cleanup absence proof. WIP is preserved in stash ffefc0bc702688720413c243762ec27b0b6529a6; hidden third parent f51dc84b36ec2d8401df6a343fbd34c6dbe63cbf contains exactly the new status-store source and test. Resume only with ownership of Installer/brewmdm-uninstall or another writer-quiescence seam, a forced late-writer RED, stash reapplication by SHA, full gate, CodeRabbit, and a fresh SECURITY verdict.

Wave 64 fallback triage: read-only live logs on macos26 showed one containment-endpoint-log-loss record_count=2 event per minute from fresh containment processes. This is attributable to this task's one-shot multi-window/status defect, so no duplicate task was filed and the permanently parked BMA-0003.02 conservation contract remains closed.

## DECISION D1 — Rob, 2026-08-24: the uninstaller seam is granted

BMA-0041 now **owns `Installer/brewmdm-uninstall`** plus the minimal status-writer lifecycle seam
needed to quiesce writers. Scope stays minimal: enough to stop a live writer overwriting the status
store during uninstall, and no more.

Required order, because the whole point is proving the race exists before closing it:

1. Force a **late-writer RED** — a writer still running as uninstall proceeds — and watch it fail for
   the right reason.
2. Repair with a wait-for-daemon-exit quiescence step.
3. Reapply stash `ffefc0bc702688720413c243762ec27b0b6529a6` **by SHA**, not by index.
4. Full gate, CodeRabbit, then a fresh independent security verdict before landing.

**Stash trap:** `git stash show` does not list untracked files in any of its forms. This stash keeps
its substance in a hidden third parent `f51dc84b36ec2d8401df6a343fbd34c6dbe63cbf`, containing exactly
`Sources/BrewMDMDaemon/BrewMDMEndpointLogStatusStore.swift` and
`Tests/BrewMDMDaemonTests/BrewMDMEndpointLogStatusStoreTests.swift`. Inspect with
`git ls-tree -r <stash>^3`. A lane that trusts the ordinary listing concludes the status store was
lost and rewrites it from scratch.

Live symptom this closes: macos26 logs `containment-endpoint-log-loss record_count=2` once per
minute, which is this task's multi-window/status defect rather than a separate fault.

WAVE 65 DEPENDENCY PARK, 2026-08-24. The source chain stopped at BMA-0045 before mutation, so lane 2 did not run and this sequential lane cannot start. Stash ffefc0bc702688720413c243762ec27b0b6529a6 was inspected by commit identity only and was not applied; hidden third parent f51dc84b36ec2d8401df6a343fbd34c6dbe63cbf still contains exactly the status-store source and test. Resume after BMA-0046 completes and releases the chain, beginning with the forced late-writer RED before wait-for-daemon-exit repair.

WAVE 66 DEPENDENCY PARK, 2026-08-25. The strict source-chain predecessors did not complete: BMA-0046 is parked on the absent live runtime directories and authorised-release circularity, so BMA-0056 could not run and BMA-0041 correctly did not start. No stash was applied and no source, test, release, or endpoint mutation occurred. Stash ffefc0bc702688720413c243762ec27b0b6529a6 remains preserved by SHA; hidden third parent f51dc84b36ec2d8401df6a343fbd34c6dbe63cbf still carries the two status-store files. Concrete resume boundary: complete BMA-0046 and BMA-0056 in order, then force the late-writer RED before applying the stash by SHA and repairing quiescence.

WAVE 67 PARK. The strict BMA-0046 -> BMA-0056 -> BMA-0041 chain stopped at BMA-0046 live activation, so the old conflicting stash was not applied and no current-main implementation landed. Resume only after BMA-0056 lands and proves complete uninstall/reinstall on the lab path, then re-derive the stash specification onto current main and obtain the required fresh independent SECURITY verdict.

Wave 70 strict-chain park: BMA-0056 reproduced exit 70 but its inode-only repair was rejected as unsafe and did not land, so BMA-0041 did not start. Stash ffefc0bc702688720413c243762ec27b0b6529a6 and hidden third parent f51dc84b36ec2d8401df6a343fbd34c6dbe63cbf remain untouched. Resume only after BMA-0056 lands a reviewed reboot-stable volume-identity repair and proves complete uninstall/reinstall; then begin with the forced late-writer RED before applying the stash by SHA.

Wave 72 predecessor park: BMA-0056 source and SECURITY ALLOW landed at 06d00f4, but both authorised Release A dispatches (33111185421 and 33111852569) failed before signing while connecting to OpenBao, so no package or written host release exists. The BMA-0041 stash ffefc0b and hidden third parent f51dc84 remain untouched. Resume only after BMA-0056's signed package completes the required macos26-then-macos27 lifecycle proof and the task records the written host release; then apply both preserved parents, capture the forced late-writer RED, repair, take an independent SECURITY verdict, and use a separately authorised future release.

Wave 73 dependency park: BMA-0056 did not issue the written host release because Release A failed at the first macos26 uninstall. Stash ffefc0b and hidden third parent f51dc84 remain untouched; no late-writer RED, source change, review, commit, CI or Release B dispatch occurred. Resume only after a separately authorised BMA-0056 package completes the macos26-then-macos27 lifecycle and the task records the written host release; then apply both preserved parents and continue from the forced late-writer RED.

Wave 75 pre-uninstall live reproduction, 2026-08-28: before any BMA-0056 host mutation, macos26 was running 0.3.42-wave75.2cd4233-test with the daemon active, no socket anywhere under /private/var/db/brewmdm or /private/var/db/brewmdm-runtime, and a process-scoped unified-log query counted 20 exact event=containment-endpoint-log-loss occurrences in 10 minutes using grep -o. The events arrived as two per roughly 60-second containment cycle, each record_count=1. macos27 remained untouched on 0.3.38-wave69.1dc51a8-test with /private/var/db/brewmdm-runtime/command-observation.v1.sock present. This is the first continuous live reproduction captured before the lifecycle sequence; it strengthens the prior one-per-minute note and is the evidence input for the required fresh SECURITY pass.

Wave 75 integrated landing-byte gate evidence before commit: Scripts/check.sh exited 0 and ended with complete repository gate passed. The endpoint-log streaming target reported 49 tests passed; the daemon endpoint-log composition suite also passed. Fresh independent SECURITY review returned ALLOW C0/H0/M0/L1. The Low residual is that launchctl numeric absence status 113 was witnessed on macOS 27 but not macOS 26; any changed or operational status fails closed. CodeRabbit completed on the integrated diff with two minor findings: the valid failed-harness background-probe cleanup was fixed and re-verified; the UI health-label suggestion was dismissed because the pinned contract already exposes status-unavailable in the state field and correctly reports delivery health as not-applicable. AC9 remains open until exact-head CI exists.

Wave 75 CodeRabbit reconciliation before landing: integrated review correctly found that AC8 had been checked from a pre-landing SECURITY verdict. AC8 is reopened until an independent verdict can name the landed commit. AC7 and DoD1 are also reopened until Scripts/check.sh is observed on the final landing bytes; prior focused and intermediate gate evidence is not final-head proof.

WAVE 75 LANDING GATE 2026-08-28. The source landed at 7cc694e690dcb26f793dbc3d0fa1023dc54bab2d with no post-gate byte changes. Scripts/check.sh exited 0 and ended complete repository gate passed; the endpoint-log aggregate target reported 49 tests. AC7 and the repository-gate DoD are proven. AC8 and AC9 remain open pending the post-landing independent SECURITY verdict and exact-head GitHub Actions result.

Wave 75 post-landing repair boundary: exact-head CI at 7cc694e690dcb26f793dbc3d0fa1023dc54bab2d exposed six new SwiftLint violations. The narrow repair changes source and Package.swift, so the earlier landing-byte gate no longer proves AC7 or DoD1. Both are reopened until Scripts/check.sh passes on the repaired final bytes; AC8 also requires a fresh independent SECURITY verdict against the new commit, and AC9 requires green exact-head CI for that commit.

Wave 75 repaired landing-byte gate: after the SwiftLint-only extraction/wrapping repair and Package.swift source-list wiring, Scripts/check.sh exited 0 and ended complete repository gate passed. The endpoint-log aggregate reported 49 tests passed. CodeRabbit used the m7kni plan and completed with zero findings. AC7 and DoD1 are proven on the final pre-commit bytes; AC8 and AC9 remain open for a fresh independent SECURITY verdict and exact-head CI against the new commit.

Wave 75 final source proof at 0955bdf34a5eba9a62d5590925f4932875b60cb5. Fresh independent SECURITY verdict: ALLOW C0/H0/M0/L1. The SwiftLint repair is semantic-preserving; the Low residual remains that launchctl absence status 113 was not independently observed on macOS 26, while any unknown launchctl or pgrep result fails closed before cleanup. Exact-head GitHub Actions CI run 33180909029 completed successfully across all eight jobs. AC8 and AC9 are proven and the task is Done.

ROOT-THREAD CORRECTION 2026-08-28, measured live on BOTH hosts over the same 10-minute window.

macos26: 20 occurrences of event=containment-endpoint-log-loss.
macos27: 20 occurrences. IDENTICAL.

macos27 HAS its observation socket at /private/var/db/brewmdm-runtime/command-observation.v1.sock; macos26's runtime directory is empty. The socket therefore makes NO difference to this loss, and the wave 75 framing - macos26 as the reproduction, macos27 as the clean control - is wrong for this defect specifically. It remains a valid control for INSTALL STATE, but not for endpoint-log loss.

Why this matters for the next attempt at the live proof: both hosts run builds that PREDATE the repair (macos26 0.3.42, macos27 0.3.38; the repair ships first in 0.3.44), so this is consistent with the fix being untested rather than ineffective. But it changes the acceptance shape. Reinstalling macos26 on 0.3.44 and observing the socket appear proves nothing on its own about log loss, because the socket was never the discriminator. The proof must be a BEFORE and AFTER occurrence count on the SAME host over comparable windows, with macos27 left on 0.3.38 as the unchanged reference that should still show roughly 2 per 60-second cycle.

Also recorded because it is cheap to lose: the loss arrives as two events per roughly 60-second containment cycle, each with record_count=1, on both hosts.

Wave 76 installed-runtime proof did not complete. Before the first macos26 mutation, a comparable ten-minute UTC window counted 20 exact containment-endpoint-log-loss occurrences on macos26 and 20 on untouched macos27 using /usr/bin/log; both installed builds predate the repair, so macos27 is an unchanged reference rather than a clean control. The first BMA-0056 uninstall on macos26 then exited 70 at service-account-removal readbackFailed. Per the first-host stop rule, no second uninstall, 0.3.44 reinstall, re-enrolment, socket check, after-window count, or macos27 mutation ran. Source completion remains valid, but the installed 0.3.44 same-host before/after zero-loss proof is unproven. Resume only after a reviewed/released BMA-0056 repair recovers macos26 and the strict lifecycle reaches the ten-minute after window.

INSTALLED-RUNTIME PROOF ATTEMPTED AND IS STILL UNPROVEN 2026-08-28, root thread. Recording the measurement so the next attempt does not repeat it.

0.3.44 - which carries this repair - was installed on macos26 and the endpoint enrolled and went active. Then one clean ten-minute window with the agent up continuously throughout:

- macos26 on 0.3.44-test (repaired): 20 occurrences of containment-endpoint-log-loss
- macos27 on 0.3.38-wave69 (unchanged reference): 20 occurrences

IDENTICAL. The same-host before/after is also unchanged: macos26 measured 20 before the uninstall and 20 after installing the repair.

DO NOT READ THIS AS THE REPAIR FAILING. It is not evaluable on this host, because the repair's mechanism never engages. macos26 has NO observation socket even after a clean install: /private/var/db/brewmdm-runtime/ exists and is empty. The daemon logs event=policy-reconciliation-refused cause=policy-trust-unavailable and event=convergence-blocked cause=policy-trust-unavailable, because stage has no Brewfile, so GET /agent/v1/policy/effective returns 404 on every poll, so convergence never completes and the socket is never created. Full chain and the product decision it forces are on BMA-0069.

So the loss being measured here is the no-socket loss, which is what BOTH hosts are exhibiting for the same reason. The repair addresses delivery across transient recorder failure, and there is no delivery path at all right now.

EXACT RESUME: this cannot be proven until an endpoint actually converges. That needs BMA-0069 settled - either an endpoint with no policy converges to an empty desired state, or stage gets a Brewfile and an assignment. Only then is a same-host before/after window meaningful. An earlier plan to prove this by reinstalling and watching the socket appear is void: the socket does not appear.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Wave 52 parked before implementation because the frozen owned files cannot satisfy the production construction and control-plane visibility criteria. No source changed, no test or CodeRabbit review ran. A fresh independent SECURITY verdict at f94a3fc is PARK (C0/H2/M1/L0). Resume with explicit ownership of the containment-executor call site and an agreed status/XPC fault-publication vocabulary, then repair all three defects with witnessed-RED tests.

Wave 53 parked cleanly with no source change. Fresh independent SECURITY verdict at 8b0f0b1 is PARK C0/H4/M1/L0. The blocker is an unresolved authorized reporting contract from the separate containment executable to the control plane; the only direct XPC bridge would violate the frozen no-new-privilege-path rule. Resume at contract and ownership design, then implement all five criteria together.

Wave 54 landed the daemon/reporting and flush-window repair at 76ced7f with CodeRabbit clean and Scripts/check.sh green, but the mandatory fresh SECURITY review BLOCKED C0/H1/M2/L0 on the non-cooperative production XPC timeout, per-window rather than aggregate flush budget, and non-atomic cutoff selection. Parked at those exact boundaries; no test release was dispatched.

Wave 55 landed the bounded XPC, shared-deadline and atomic-cutoff repair at 9ef7fe8 with focused and full local gates green, but the fresh independent verdict BLOCKED C0/H1/M2/L1. Parked on authenticated control-plane fault visibility, truthful initial-refresh status, a real XPC non-reply witness, and a forced cutoff/overflow interleaving. The declared release is unused.

Wave 56 landed the audited-criteria implementation at c4267bc but the fresh independent review BLOCKed C0/H1/M1/L1. The approved documented-residual route remains valid; the park is on construction-versus-never-configured ambiguity, fallible verified-status preservation, and missing production-wiring proof. No test release was dispatched.

Wave 57 landed the three-boundary repair at 67e7a7c with witnessed RED, focused 24/24, complete local gate green, CodeRabbit clean, and exact-head CI 32519418667 successful after one unchanged rerun of a pre-existing FIFO promptness timing failure. The fifth fresh independent verdict nevertheless BLOCKED at the unchanged C0/H1/M1/L1 trajectory on the same construction-state collision, restart-state restoration, and production-witness boundaries. Per the wave stop rule, no sixth repair was attempted; the task remains Parked pending a criterion-versus-lane decision. No test release was dispatched.

Wave 59 completed the required state-space audit and fixed the Low production witness. Criterion 1 requires a new state to distinguish all required histories, and the post-restart Medium requires forbidden persistence; the task remains Parked for Rob's scope decision. Focused validation passed 24/24 at test repair 909be94; no release was used.

Wave 60 produced and independently passed the security design. Implementation remains a later wave after P and F are frozen.

Wave 62 parked after the only authorised SECURITY review returned BLOCK C0/H3/M1/L0. Focused tests were green, but the four review findings above remain the concrete resume boundary; no implementation commit was made.

Wave 66: remained Parked behind BMA-0046 and BMA-0056; the named stash and hidden third parent remain untouched. Resume at the forced late-writer RED only after both predecessors complete.

Wave 67: Parked unstarted behind BMA-0046 and BMA-0056. Existing checked source criteria describe earlier WIP, not landed Wave 67 source; final gate, security and exact-head CI remain open.
<!-- SECTION:FINAL_SUMMARY:END -->
