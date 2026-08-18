---
id: BMA-0003
title: Implement endpoint log streaming to the control plane
status: Done
assignee:
  - '@codex'
created_date: '2026-08-14 15:44'
updated_date: '2026-08-18 12:25'
labels:
  - observability
  - log-streaming
milestone: wave40
dependencies: []
references:
  - docs/history/issues/0043.md
ordinal: 3000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
## What this is

Feature request from Rob (2026-08-10): stream endpoint daemon logs to the control plane. Two horizons on one backend — initially a **temporary opt-in for diagnostics**, longer-term an **audit capability** — build the receiving side (durable retention, integrity, per-device attribution/query) so the audit path is not a rewrite later, even though the sending side starts as a short-lived opt-in.

## Why

Endpoint logs are readable only by being on the machine. Every diagnosis so far has meant SSH to a lab VM or inferring endpoint behaviour from control-plane request logs — which is how #39's silent failure survived as long as it did. Neither is available on a real fleet.

## Constraints that are not up for design

- The closed vocabulary stays closed: `component`/`event`/`stage`/`cause`/`disposition` records only, never free text, no paths/origins/credentials/manifest bytes/signature material/Homebrew package contents.
- Opt-in must be explicit, attributable to an Owner action, and visible on the device; the diagnostic mode must expire on its own.
- Failure to ship logs must never affect enrolment, inventory, containment or the update path — strictly out-of-band.
- No new privilege path, no new mach service — this is the daemon's work, not the root helper's or the companion's.

## Design is now frozen — wire format decided, protocol cut, both consumers repinned

Wave 31 landed `docs/endpoint-log-streaming.md` (`bf9d9b1`), freezing OTLP-logs closed-vocabulary mapping (wire format decided 2026-08-13, not reopened), endpoint-authoritative expiry, bounded durable buffering/drop accounting, signed immutable batch/receipt/replay boundaries, retention/query controls, and a shared session/origin with the existing reporting transport.

Protocol `f4fe5cdc34e95776251a5255013d8d83cedc80ba` (Wave 33) cuts the frozen contract: closed OTLP-log resource/record attributes, absolute-expiry configuration, durable outbox/loss-ledger and backpressure bounds in `endpoint-log-stream-limits.v1.json`, signed immutable batches, receipts/replay refusal, retention and query semantics — protocol CI `31805015358` passed 8/8. Both consumers repinned this exact revision: control-plane `c86d14c2ed99282768250c787dc68a68d8749ca1` (CI `31807240723`, 13/13) and macos-agent `a7adf4c2e4848499e0b89c07674cb36d671eb853` (CI `31807240569`, 7/7). This was contract/compilation proof only — **neither consumer reads the new log-streaming fields yet.**

## Correction: an earlier decision comment named the wrong protocol-cut membership

A 2026-08-14 decision comment said the next protocol revision would carry this issue plus macos-agent#42, control-plane#57 and macos-agent#55's diagnostics directive. **That was wrong** — #42 and control-plane#57 were already CLOSED/COMPLETED (2026-08-12 and 2026-08-10 respectively, delivered in waves 20 and 11); the "cluster" that motivated batching them had already dissolved and only this issue survived it. The stale membership had been carried forward through three wave goal files before being caught. The corrected — and now-executed — membership was: tap public-remote-host canonicalisation (a genuine Swift/Go decoder disagreement found in wave 32 review), this issue, and macos-agent#55. **macos-agent#56's script-authority envelope is deliberately excluded and takes its own later cut** — bundling it would hold observability work behind a script-execution security review.

## What's left — implementation, not design

Endpoint-side: capture, outbox, publication of OTLP log batches per the frozen contract. Control-plane side: ingestion, storage, query. Then live endpoint proof. None of this has started; the protocol groundwork is done.

Migrated from GitHub issue #43; full original at docs/history/issues/0043.md.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 Endpoint captures daemon log records into the durable bounded outbox per docs/endpoint-log-streaming.md and the frozen protocol contract in endpoint-log-stream-limits.v1.json.
- [x] #2 Endpoint publishes signed OTLP log batches to the control plane over the shared reporting transport/session, respecting endpoint-authoritative opt-in expiry.
- [x] #3 Control plane ingests, stores and exposes per-device query for received log batches, including receipt/replay handling per the signed contract.
- [x] #4 Live endpoint proof: an opted-in endpoint's logs are visible via query on the control plane, and expiry/opt-out stops streaming without affecting enrolment, inventory, containment or the update path.
- [x] #5 The owner endpoint-log-stream routes authorise, not merely authenticate: the session is passed into the service call following the established pattern at internal/httpapi/owner_diagnostics_routes.go, and no handler retains a discarded session
- [x] #6 A caller authenticated as a non-entitled user is refused on both the configure and query routes for a device they may not act on, proven by a test per route rather than by inspection
- [x] #7 endpointlogstream.Service.Query and .Configure take the session and enforce entitlement in the service layer; ActorID remains an audit field only and is never treated as an authorisation input
- [x] #8 Pre-upload outbox lock contention preserves the immutable batch and is classified as retrying rather than terminal server-refusal, with a zero-body contention proof; a transient LOCK_NB failure must never delete an unsent batch
- [x] #9 Both producer and receiver enforce the generated aggregateJsonNodes and nestingDepth limits, with boundary tests; a 1000-record batch exceeding the node bound is refused rather than accepted by the typed decoder
- [x] #10 The authorisation tests for AC #6 run through the production service and repository over real authenticated HTTP, not a service mock returning ErrRefused
- [x] #11 The daemon pre-outbox path is a single bounded nonblocking admission and drain mechanism rather than one unstructured Task per record; saturation is accounted in the durable loss ledger and primary logging is proven to return promptly under saturation
<!-- AC:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
1. Implement the control-plane signed batch ingestion, durable bounded storage, replay-safe receipts, and per-device query behind new route files; keep router/schema generated artifacts integration-owned.
2. Implement endpoint-authoritative opt-in, bounded durable outbox/loss accounting, signed publication over the reporting session, and expiry/opt-out behavior without affecting primary daemon work.
3. Integrate the two halves, run focused tests and the serialized repository gate, then prove the opted-in/expiry path on staging and a lab endpoint before finalization.

Wave 38 resumes after BMA-0026 security PASS. First freeze exact endpoint/control-plane ownership and shared wiring against the already-cut protocol. Then implement bounded outbox, closed-vocabulary capture, endpoint-authoritative opt-in/expiry, signed publication, replay-safe ingestion/query, and live proof without touching effective-policy signing, adding a Mach service, or coupling failures into primary daemon work.

Wave 39 integration sequence: freeze compression/content encoding explicitly; finish the control-plane and endpoint halves in separate one-owner lanes; integrate generated artifacts and wiring at the root; obtain security review of the accumulated auth/signature/schema change; run serialized repository gates; then deploy and prove a real attributed batch plus expiry on stage.

Wave 40: close the four recorded review findings in the preserved two-repository WIP; obtain a fresh adversarial security verdict over the integrated result; only on PASS run serialized gates, land both repositories, deploy the schema-bearing control plane, re-enrol both lab VMs, and prove a real attributed batch plus expiry.

Wave 41: enumerate every producer and receiver failure path into a tested invariant table; implement the missing preservation, fail-closed consent, pre-release accounting and loss-interval compaction semantics; run focused tests and both serialized repository gates; obtain a fresh adversarial security verdict; then, only if Actions is operational, land both repos, prove exact-SHA CI, deploy the schema-bearing control plane, re-enrol and prove a real attributed batch plus expiry. If Actions remains unavailable, refresh both annotated WIP tags and leave the complete change staged.

Wave 42: freeze C20 on the existing owner-mutation revision precedent; reimplement the pre-rename Wave 41 product diff from the two pushed reference tags with the C20 contract and named stale-enable/lost-response tests; run both repository gates; obtain a fresh adversarial security PASS; then land each buildable commit, prove exact-SHA CI, deploy the schema-bearing control plane to stage, re-enrol both lab endpoints, and prove a real attributed batch plus expiry/opt-out.

Wave 43: preserve the handed-over staged product tree; run the outstanding control-plane gate, CodeRabbit on both repositories, and a fresh adversarial integrated security review. Only on PASS, land individually buildable commits, prove exact-SHA CI, deploy the schema-bearing control plane to stage, re-enrol both lab endpoints, and prove attributed streaming plus expiry and opt-out.

Wave 44: fix the two control-plane-only review defects test-first; run the full control-plane gate and CodeRabbit; security-review and land the control-plane half independently; security-review and land the unchanged macOS half independently; then review only the seam before staging deployment and live attributed-batch, expiry, and opt-out proof.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Wave 37 hard stop (2026-08-16): source inspection proved the signed endpoint-log batch cannot be implemented without changing the endpoint signing boundary. `DeviceIdentitySigningPurpose`, the daemon’s exhaustive purpose adapter, and `BrewMDMRootHelperDeviceIdentitySigningPurpose` admit only device-authentication-v2, device-lifecycle-v1, and device-enrollment-commitment-v1, while the pinned protocol requires `endpoint-log-batch-v1`. `Package.swift` also explicitly allowlists daemon sources, so endpoint-stream composition needs manifest wiring. Goal §8 requires the whole run to stop if signing or verification would be touched. No source files changed and no tests ran.

Concrete resume boundary: start a new explicitly authorised, security-reviewed signing-boundary change that adds the dedicated endpoint-log-batch-v1 purpose through `Sources/BrewMDMDeviceIdentity/DeviceIdentityKeyProvider.swift`, `Sources/BrewMDMDaemon/BrewMDMDaemonDeviceIdentityKeyProvider.swift`, `Sources/BrewMDMXPC/RootHelperXPC.swift`, and the root-helper purpose allowlist without adding general signing authority; add the required `Package.swift` daemon source/composition wiring. After that prerequisite is reviewed and landed, resume both endpoint and control-plane BMA-0003 implementation from the existing plan.

## Unblocked by BMA-0026 (2026-08-16)

Wave 37 parked this correctly, but on a **defective goal constraint, not a real scope problem.** That goal said "no signing or verification code is modified" — a sentence carried forward from waves 35 and 36, where it was correct because neither touched signing. This feature has required `endpoint-log-batch-v1` since the wave 33 protocol cut. The goal forbade the thing it was asking for.

**Rob authorised the signing purpose on 2026-08-16, with a security review gate.** It is now **BMA-0026**, a task of its own so the boundary change is reviewed on its own terms. This task resumes only after BMA-0026's adversarial review returns clean.

Nothing was lost: wave 37 changed no source, and its resume boundary named the exact four sites, which BMA-0026 now carries.

BMA-0026 adversarial review returned PASS on 2026-08-16. The endpoint-log-batch signing purpose is now present in the current uncommitted prerequisite diff with no new XPC/Mach surface and no effective-policy change, so this task may resume under the Wave 38 strict sequence.

BMA-0026 is now landed at ae330f0793a691d343405f10d36b3b21f8588f59 and exact-SHA CI run 31964223026 passed. Correction to the prior note: the prerequisite is committed, not an uncommitted diff; BMA-0003 remains eligible to continue.

## Wave 38 partial implementation review and park boundary (2026-08-16)

The strict BMA-0026 prerequisite was satisfied first: source `ae330f0793a691d343405f10d36b3b21f8588f59`, security verdict PASS, exact-SHA CI `31964223026` green. BMA-0003 then started in the authorised order.

Two bounded workers produced uncommitted endpoint and control-plane scaffolds. The endpoint core currently occupies `Package.swift`, `Sources/BrewMDMLogging/BrewMDMEndpointLog.swift`, `Sources/BrewMDMEndpointLogStreaming/EndpointLogStreaming.swift`, and `Tests/BrewMDMEndpointLogStreamingTests/EndpointLogStreamingTests.swift`. Root corrected typed cause mapping, strict zero-lifetime refusal, unsigned clock rollback, immutable-batch eviction, and stale test expectations. The focused serialized suite passed 6/6 and pins the protocol seven-frame signing vector. This proves only a compileable core experiment. Review found it is not a durable-outbox acceptance increment: unreadable persisted state can silently reset the sequence, persistence lacks the repository's descriptor/fsync/ownership hardening, an already-created batch never expires, acknowledged batches do not retire the exact loss-ledger snapshot they carried, terminal receipt/refusal and retry state are absent, generated capacity limits lack direct tests, and daemon transport/session/configuration/status composition is entirely unwired.

The control-plane scaffold currently occupies migration 143, `db/queries/endpointlogstream/**`, `internal/endpointlogstream/**`, and unmounted endpoint-log route files/tests. Focused Go tests pass, and root resolved singleton `instance_id` as the present single-instance tenant custody key. It is still incomplete: exhaustive event/stage/cause/disposition validation, atomic PostgreSQL batch/record/loss/receipt/audit commit, exact-byte replay-versus-altered-duplicate handling, quota, retention deletion, bounded filtered query, device public-key custody, generated sqlc/schema artifacts, main/router wiring, and real-database tests are absent. The frozen design also says payloads are compressed in transit but does not freeze a compression/content-encoding contract; that must be resolved explicitly before mounting the route.

Decision taken while Rob was unavailable: do not land unmounted dead routes or label the JSON-file experiment a durable outbox merely because focused tests pass. Preserve the WIP in both dirty worktrees, park the lane, and keep every acceptance criterion open.

Concrete resume boundary: first freeze the exact transport compression encoding and receipt/health state machine; replace the endpoint JSON rewrite with the existing descriptor-safe durable-store pattern, including fail-closed read, batch-age, immutable loss snapshot and acknowledged retirement; complete generated-limit eviction/loss tests. In parallel finish the control-plane exhaustive validator and one real-PostgreSQL transaction for custody, signature/digests, exact replay, records/losses, quota, retention, receipt and audit. Only then generate artifacts, wire daemon/reporting/status plus main/router, run full serialized gates, and proceed to stage/lab proof.

## The wave 38 WIP is real, it spans both repos, and it was UNTRACKED (2026-08-16)

Wave 38 reported "partial endpoint-streaming implementation preserved" and both repositories "level with origin". Both were true of **committed** state and hid something: the work was sitting as untracked and modified files in two live checkouts. `git status` showed it; the report did not, and one `git clean -fd` by any session sharing these trees would have destroyed it.

Not a criticism of the decision — declining to land dead routes was right. The gap is that "preserved" and "level with origin" were reported together without saying where the work actually lived.

**Snapshotted and pushed as tags, so it can no longer be lost:**

| Repo | Tag | Commit |
|---|---|---|
| `macos-agent` | `bma-0003-wave38-wip` | `4bb9242` |
| `control-plane` | `bma-0003-wave38-wip` | `51e206d` |

Both working trees were then restored byte-for-byte to their prior state, so the files are still exactly where wave 38 left them — modified and untracked, not on `main`. **The tag is a safety net, not the source of truth; work from the checkout.**

What is in it:

- **macos-agent** — modified `Package.swift` and `Sources/BrewMDMLogging/BrewMDMEndpointLog.swift`; new `Sources/BrewMDMEndpointLogStreaming/` and `Tests/BrewMDMEndpointLogStreamingTests/`.
- **control-plane** — new `db/schema/143_endpoint_log_stream.sql`, `db/queries/endpointlogstream/`, `internal/endpointlogstream/` with tests, and agent + owner route files with tests under `internal/httpapi/`.

**Migration 143 is already taken by this WIP.** Do not reallocate it, and do not renumber it — 140 went to BMC-0034, 141 to BMC-0006, 142 is in use, and 143 is this.

## Known design gap, found by wave 38

**The supposedly frozen design does not define compression or content encoding.** Decide it explicitly and record the decision here before implementing the transport, rather than letting an implicit choice become the contract.

## Security finding on the wave 38 WIP: the owner routes authenticate but never authorise (2026-08-16)

An automated security review flagged two HIGH IDOR findings in the untracked control-plane WIP file `internal/httpapi/owner_endpoint_log_stream_routes.go`. **Both are real**, verified against source rather than accepted on the scanner's word, and the defect is slightly broader than the scanner described.

**Not a live vulnerability.** The file is untracked WIP, is not on `main`, and has never been deployed. This is a defect in unfinished work — recorded here so wave 39 finishes it correctly rather than landing it.

### What is actually wrong

`ownerEnrollmentRoutes.authorizeRequest` (`internal/httpapi/owner_enrollment_routes.go:209`) **only authenticates**: it validates the session and CSRF tokens, checks `session.Scope == auth.GeneralSession`, and checks both IDs are canonical UUIDs. It performs **no authorisation of any kind** — not a role check, not a device-scope check.

The WIP calls it and then throws the result away:

- `query` — `s, ok := x.browser.authorizeRequest(w, r)` … then `x.service.Query(ctx, Query{DeviceID: id, …})` followed by a literal **`_ = s`**. The session is explicitly discarded, and `deviceId` comes straight from the URL.
- `configure` — passes `s.UserID` only as `Audit{ActorID: …}`. An audit field records who did it; it does not decide whether they may.

And `internal/endpointlogstream/service.go` contains **no reference to auth, sessions or capabilities at all** — `Query(ctx, q)` and `Configure(ctx, c, a)` take no session. So nothing authorises anywhere on this path. Any authenticated session of any role could enable log streaming on an arbitrary device and read its logs.

### The codebase already has the pattern this WIP departs from

Comparable owner routes **pass the session into the service call so the service authorises**. The closest analogue is device-scoped owner diagnostics, `internal/httpapi/owner_diagnostics_routes.go:78` — `x.service.Device(r.Context(), s, id)`. Route authenticates, service authorises.

Note that almost no route file pairs `authorizeRequest` with `authorizeOwner`, so **do not "fix" this by bolting on an owner check in the handler** — that would be a second, divergent pattern. Follow the service-takes-the-session convention.

`_ = s` is the tell: a placeholder where authorisation was going to go. Consistent with deliberately-unfinished work, and exactly the kind of thing that survives into a finished feature if nobody writes it down.

## Wave 39 transport decision (2026-08-16)

Compression is explicit: the fixed batch-upload route requires exactly `Content-Type: application/json` and one `Content-Encoding: gzip`; absent, stacked, or any other content encoding is refused. The endpoint signs the existing uncompressed protocol payload, gzip-compresses the complete signed JSON envelope, persists those exact request bytes with the immutable batch, and reuses them unchanged for retry/replay. The control plane bounds both compressed input and decompressed output by the generated `outerIngressBytes` limit, rejects invalid gzip, concatenated members or trailing data, and only then performs strict envelope/mapping/digest/signature validation. Receipts remain uncompressed `application/json` with no `Content-Encoding`.

Reason: the frozen design requires compression while the protocol deliberately leaves compression bytes transport-only and unsigned. Gzip is supported by the endpoint SDK zlib module and Go standard library, is interoperable and auditable, and avoids a protocol cut; persisting the compressed bytes preserves the exact-retry requirement across restart.

## Wave 39 containment-to-daemon decision (2026-08-16)

The frozen design names containment as an initial producer but defines no local handoff. Both the daemon and containment executor run as the same non-root `brewmdm` service account. Use one fixed service-account-owned, descriptor-safe outbox store guarded by a cross-process lock. Containment receives only a record-only adapter that sanitizes and atomically appends closed records; it cannot read stream configuration, form/sign batches, acquire sessions, upload, or process receipts. The daemon exclusively owns configuration, batching, signing and network delivery. This adds no Mach service, IPC listener, privilege, root-helper behavior, or second origin/channel; if local recording fails it remains best-effort and cannot affect containment.

Decision taken while Rob was unavailable: this is the narrowest existing-process seam that satisfies the frozen initial-producer requirement without reading the macOS log store or adding an authority surface.

## Wave 39 security review BLOCK (2026-08-17)

The accumulated endpoint and control-plane implementation remains uncommitted in both live worktrees. Focused tests are green and the control-plane full gate passed through race tests, web build, and 341 Playwright checks before the documented local protocol-checkout-above-pin assertion. No commit, push, deploy, endpoint change, or real log-batch proof occurred.

The mandatory adversarial review returned BLOCK on three proven resume items:

1. Pre-upload outbox authorization persistence or lock contention is currently collapsed to terminal refusal; a transient LOCK_NB failure can delete an unsent immutable batch as server-refused. Preserve the batch and classify this path as retrying, with a zero-body contention proof.
2. Both consumers omit the generated aggregateJsonNodes and nestingDepth limits. The producer can form a 1000-record batch exceeding the node bound and the server typed decoder accepts it. Enforce the exact generated structural definition on producer and receiver with boundary tests.
3. AC #6 lacks route-through-database proof. Add real authenticated non-entitled configure and query HTTP tests using the production service/repository rather than a service mock that returns ErrRefused.

Decision taken while Rob was unavailable: actor, target, action, and time are sufficient query-audit fields for the frozen contract. Persisting query filters or time windows would enlarge sensitive audit data without an explicit design requirement; revisit only through a separately frozen audit contract.

## Wave 39 security-review addendum

A fourth resume item was confirmed after the initial BLOCK: the daemon logger creates one unstructured Task per local record before the bounded outbox. That pre-outbox queue is unbounded, outside loss accounting, and can grow behind actor-isolated fsync work until memory pressure affects primary daemon work. Replace it with one bounded nonblocking admission/drain mechanism, account saturation in the durable loss ledger, and prove primary logging returns promptly under saturation.

## Wave 40 headline. Four findings, all fixable, no new authority needed (2026-08-17)

Rob chose this as wave 40's headline because it is close: the four BLOCK findings are concrete, and none of them needs a protocol cut, a new privilege path or any authorisation this task does not already have.

**One of the four is my acceptance criterion being enforced properly, and it carries a lesson.** Finding 3 is that AC #6 was satisfied against a service mock returning `ErrRefused` rather than a real route-through-database test. I wrote that criterion as "proven by a test per route rather than by inspection" — which a mock technically satisfies. **"Proven by a test" is not enough when the thing under test is an authorisation boundary; the test has to exercise the real service and repository.** AC #6 is amended accordingly below.

The bar this task has missed three waves running is unchanged: **a real attributed batch reaching the control plane.** Focused tests green and a passing gate are not that.

Wave 40 preflight matched the recorded dirty worktrees and exact CI-green heads. Routing correction: the goal names EXECUTION as Terra/medium, but generated doc-0001 Appendix A resolves fully specified EXECUTION to Luna/max; the profile is authoritative, so implementation uses the pinned brewmdm_lane_worker route and security review remains Sol/high.

Wave 40 root decision while Rob was unavailable: endpoint-log Query requires authz.DiagnosticsManage, matching Configure and the existing diagnostics service's GET/read paths. FleetRead is granted to every current role and would not establish the task's non-entitled-user boundary for sensitive diagnostic logs. A later audit class may add a separately reviewed read capability; it does not broaden this diagnostic stream now.

## Wave 40 unavailable-owner decision: bounded query disclosure

The frozen design required a bounded owner query but did not freeze the response shape at the 1,000-record cap. A silent cap would make evidence omission indistinguishable from a complete result. Root therefore froze a required `truncated` boolean: the repository fetches cap+1 rows, returns at most 1,000, and sets `truncated=true` exactly when row 1,001 exists. This is a low-level fail-visible API decision taken while Rob was unavailable; pagination remains outside this lane.

Wave 40 mandatory adversarial re-review: BLOCK with four Medium findings. (1) Any local pre-upload authorization persistence failure other than lock contention can be mapped to terminal refusal and delete an unsent immutable batch after zero HTTP bytes. (2) A valid disabled or shorter-expiry configuration whose local persistence fails is suppressed, so the cycle can continue under stale enabled consent. (3) The bounded admission drain clears work before durable recording and suppresses recorder errors, silently losing admitted records without durable loss accounting. (4) A valid 1024-entry loss ledger requires at least 5121 JSON nodes against the 4096-node limit; pendingBatch can then return nil forever because compaction starts only above 1024 entries. Proven sound in the same review: production control-plane authz and real HTTP refusal tests, quota/retention/replay, receiver structural bounds, and protected signing/tap exclusions. Focused Go endpoint-log and HTTP tests passed; both diffs passed git diff check; SwiftPM was not rerun by the reviewer.

Concrete resume boundary: classify every local pre-upload authorization persistence failure as retryable and preserve the batch; stop publication whenever an authenticated configuration cannot be applied; retain, boundedly requeue, or durably account recorder failures; compact loss intervals until the complete envelope fits all generated structure limits. Add zero-body proofs for the first two failure paths, durable accounting proof for drain failures, and a maximum alternating-loss publication proof. Then rerun serialized gates and obtain a fresh adversarial security review before any commit, deploy, or endpoint proof.

Wave 41 resumed after GitHub Actions remained in major outage at preflight. Work the whole pipeline as one invariant sweep before implementation: preserve every admitted record and unsent batch on non-HTTP failure; fail closed when authenticated consent cannot be durably applied; durably account genuine loss before release; and construct every envelope within generated structural limits while preserving publication liveness. Landing, exact-SHA CI, deploy and live proof remain check-then-branch on Actions recovery.

## Wave 41 complete invariant sweep

`P*` paths are in macos-agent; `C*` paths are in control-plane. PASS means source plus the named focused test exists; the integrated local repository gates are recorded separately. The sweep verdict is BLOCK because C19 and C20 require product/security authority before implementation.

| ID | Path | Failure mode | Classification | Durable accounting | Exact test | Result |
|---|---|---|---|---|---|---|
| P1 | `EndpointLogStreaming.swift` | Expired or disabled consent continues publication | Consent fail-closed | No publication; retained batch intact | `configurationExpiry` | PASS |
| P2 | `BrewMDMDaemonEndpointLogStreamComposition.swift` | Configuration refresh error permits upload | Consent fail-closed | Batch retained | `configurationRefreshFailuresFailClosed` | PASS |
| P3 | same | Authenticated configuration cannot persist but stale consent remains usable | Consent fail-closed | No release before durable apply | `configurationPersistenceFailureFailsClosed` | PASS |
| P4 | `EndpointLogStreaming.swift` | Corrupt or unsafe persisted state silently resets | State fail-closed | No fabricated sequence or batch state | `unsafePersistedStateFailsClosed` | PASS |
| P5 | same | Persisted state write failure loses mutable state | Preserve/retry | Existing state retained; error surfaces | `injectedPersistenceFailuresPreserveState` | PASS |
| P6 | `BrewMDMEndpointLog.swift` | Arbitrary local values reach the wire | Closed-vocabulary admission | Refused before admission | `sanitizedGzipAdmission` | PASS |
| P7 | `EndpointLogStreaming.swift` | Local fields make one record oversize | Bounded admission | Refusal/loss, not malformed publication | `localFieldsCannotReachRecordOversize` | PASS |
| P8 | same | Capacity eviction silently discards admitted records | Bounded-loss accounting | Evictions enter loss ledger | `deterministicCapacityEviction`, `bulkLossPreservesDroppedRecordCount` | PASS |
| P9 | same | Cross-process outbox lock contention mutates state | Preserve/retry | No batch deletion or mutation | `contendedLockFailsClosed` | PASS |
| P10 | same | Sequence overflow wraps or corrupts identity | Fail-closed | Existing state preserved | `sequenceOverflowPreservesState` | PASS |
| P11 | same | Subsequent admission mutates a formed batch | Immutable-batch preservation | Frozen record/loss snapshot retained | `immutableBatchAndLossSnapshot` | PASS |
| P12 | same | Local age expiry discards an unsent formed batch | Preserve/retry | Batch remains retryable; no synthetic loss | `generatedBoundsAndExpiry` | PASS |
| P13 | same | Receipt retires the wrong loss snapshot | Exact receipt accounting | Only exact acknowledged snapshot retires | `outcomesAndExactAcknowledgement` | PASS |
| P14 | same | Signing failure releases unsent batch | Preserve/retry | Immutable batch retained | `signingFailure` | PASS |
| P15 | same | Producer forms envelope above generated node/depth limits | Structural-bound refusal | No malformed envelope emitted | `producerHonoursStructuralNodeBound` | PASS |
| P16 | same | Alternating loss intervals exceed node bound and wedge publication | Bounded compaction/liveness | Compact intervals without losing count/coverage | `alternatingLossLedgerPublishesWithinGeneratedLimits` | PASS |
| P17 | same | Gzip output one byte above ingress boundary discards batch | Backpressure/preserve | Batch retained | `signedGzipIngressBoundaryPreservesBatch` | PASS |
| P18 | `BrewMDMDaemonEndpointLogStreamComposition.swift` | Generic local pre-upload failure is treated as server refusal | Preserve/retry | Zero-body failure retains batch | `genericPreUploadOutboxFailureRetriesWithoutBody` | PASS |
| P19 | same | Contended pre-upload lock deletes immutable batch | Preserve/retry | Zero-body contention retains batch | `contendedPreUploadLockRetriesWithoutBody` | PASS |
| P20 | same | Transport fails before body transmission | Preserve/retry | Batch remains pending | `zeroByteTransportFailurePreservesBatch` | PASS |
| P21 | same | Malformed receipt releases batch | Preserve/retry | Batch remains pending | `malformedReceiptRetriesWithoutRelease` | PASS |
| P22 | same | Authenticated terminal refusal omits loss accounting | Terminal release with accounting | Refusal durable before release | `authenticatedTerminalRefusalReleasesWithLoss` | PASS |
| P23 | same | Receipt persistence failure advances sender state | Exact replay | Same immutable batch remains replayable | `receiptApplicationPersistenceFailureReplaysExactBatch` | PASS |
| P24 | same | Dependency/session failure affects primary daemon work | Out-of-band retry | Batch preserved; primary work unaffected | `dependencyFailureRetriesWithoutDataLoss`, `expiryStopsAuthenticatedRetry` | PASS |
| P25 | same | Saturated admission blocks logging or drops silently | Nonblocking bounded admission | Saturation recorded in durable loss ledger | `saturatedAdmissionIsDurableAndNonblocking` | PASS |
| P26 | same | Recorder failure after drain clear loses records | Requeue before durable success | Uncommitted record suffix requeued | `recorderFailureRequeuesUntilDurableSuccess` | PASS |
| P27 | same | Loss-drain failure after record success loses interval | Requeue before durable success | Uncommitted loss suffix requeued | `recordLossDrainFailureRequeuesLossAfterRecordSucceeds` | PASS |
| P28 | same, `main.swift` | Setup/runtime failure ends optional stream permanently | Out-of-band bounded retry | No stream-state deletion; cancellation clean | `setupFailureIsOutOfBand`, `optionalEndpointLogFailuresRetryWithCappedBackoff`, `optionalEndpointLogRetryReturnsOnCancellation` | PASS |
| C1 | `agent_endpoint_log_stream_routes.go` | Missing, stacked or wrong content encoding accepted | Strict transport admission | No database write | gzip/content-type route tests | PASS |
| C2 | same | Compressed/decompressed body exceeds generated bound | Structural-bound refusal | No database write | exact compressed/decompressed-bound tests | PASS |
| C3 | same | Invalid, concatenated or trailing gzip accepted | Strict transport admission | No database write | invalid/singleton gzip tests | PASS |
| C4 | `service.go` | Envelope exceeds generated nodes/depth | Structural-bound refusal | No batch/record/loss/audit write | decoder structural-bound tests | PASS |
| C5 | same | Invalid UTF-8 or unknown vocabulary reaches storage | Closed-vocabulary refusal | No commit | `TestAcceptRefusesIngressBytesAndInvalidUTF8BeforeCommit`, decoder vocabulary tests | PASS |
| C6 | `agent_endpoint_log_stream_routes.go` | Missing/invalid agent authority accepted | Authentication refusal | No commit | malformed/header and bearer-authority tests | PASS |
| C7 | `postgres.go` | Missing/inactive custody or unavailable state treated as enabled | Fail-closed authority | No commit; disabled/unavailable returned | `TestPostgresRepositoryResolveRefusesAbsentAndInactiveCustody`, `TestResolveGeneratesDisabledConfigurationForMissingStateAndFailsClosedForCorruptionOrUnavailableStorage` | PASS |
| C8 | `service.go` | Invalid signature or digest mismatch commits | Integrity refusal | No commit | `TestAcceptRefusesSignatureBeforeCommit`, `TestAcceptRefusesPayloadAndLossDigestMismatchBeforeCommit` | PASS |
| C9 | `postgres.go` | Partial batch/records/loss/receipt/audit commit | Atomic transaction | All or nothing | `TestPostgresRepositoryAcceptRollsBackBatchRecordsLossUsageReceiptAndAuditTogether` | PASS |
| C10 | same | Quota race exceeds bounded storage | Quota refusal | No commit beyond quota | PostgreSQL quota tests | PASS |
| C11 | same | Exact accepted replay ingested twice while identity retained | Idempotent replay | Existing receipt returned | `TestPostgresRepositoryAuthorizesPersistsAndReplaysAnImmutableBatch` | PASS while identity retained |
| C12 | same | Exact refused replay changes disposition | Stable refusal replay | Existing refused receipt returned | PostgreSQL refusal/replay tests | PASS while identity retained |
| C13 | same | Altered duplicate accepted as replay | Integrity refusal | No second commit | immutable-batch/altered-duplicate PostgreSQL tests | PASS |
| C14 | owner route, `postgres.go` | Unauthorised configuration or partial audit | Service authz and atomic configure | Config/audit roll back together | production non-entitled configure HTTP test; `TestPostgresRepositoryConfigureRollsBackWhenAuditInsertFails` | PASS |
| C15 | owner route, `postgres.go` | Unauthorised or silently truncated query | Service authz; fail-visible bound | Query audit rollback; `truncated` response | production non-entitled query HTTP test; bounded-query tests | PASS |
| C16 | `postgres.go` | Incomplete repository receipt treated as accepted | Availability refusal | No release signal | `TestAcceptRejectsIncompleteRepositoryReceiptAsUnavailable` | PASS |
| C17 | retention service/audit | Expired batches/refusals never purge | Retention execution | Delete records and receipts by class | `TestEndpointLogRetentionDeletesExpiredBatchesAndRefusalsByClass` | PASS; exposes C19 |
| C18 | service and agent route | Transient custody/repository failure flattened to terminal refusal | Unavailable/retryable | No commit; client retries | `TestAcceptPreservesTransientCustodyFailure` | PASS |
| C19 | `postgres.go`, retention service, migration 143 | Retention deletes the only replay identity, so a retained endpoint batch can later be re-ingested or receive a different refusal | Lifecycle idempotency gap | No replay tombstone survives retention | No retention-then-replay test | **BLOCK** |
| C20 | owner route | Delayed/replayed enable regenerates relative expiry or overwrites a later disable | Consent concurrency/replay gap | Atomic write/audit has no revision, precondition or idempotency identity | No delayed-config-replay/revision test | **BLOCK** |

Invariant verdicts: (1) producer preservation/accounting PASS locally, but end-to-end replay safety BLOCK on C19; (2) local authenticated-consent persistence is fail-closed, but Owner consent concurrency/replay BLOCK on C20; (3) out-of-band bounded admission PASS; (4) generated structural bounds and producer liveness PASS.

Concrete resume boundary: freeze and authorise the smallest durable replay identity that survives accepted/refused retention, plus Owner configuration concurrency semantics (revision/precondition and/or idempotency identity, including stale enable after later disable). Add retention-then-replay and delayed-config-replay tests, rerun focused suites and both repository gates, then repeat the mandatory adversarial security review. No protocol cut or consent/replay product semantics may be inferred in this lane.

## Wave 41 security-review correction to C19

The invariant sweep initially classified C19 as a present BLOCK. The frozen security review disproved that reachability claim for the only authorised production mode. Diagnostic configuration lasts at most 86,400 seconds; diagnostic replay identity is retained for 604,800 seconds; every publication cycle refreshes authenticated configuration before reading a pending batch; and applying expired or disabled diagnostic configuration removes the batch. Retry authority therefore ends at least six days before replay identity can be retained away. C19 is **PASS for the current reachable diagnostic lifecycle**. Audit mode has no authorised configure path; before one is exposed, freeze whether expired audit batches retire locally or replay tombstones survive the maximum retry lifetime. That is a future-contract question, not a current finding.

Mandatory adversarial security verdict: **BLOCK**, with one Medium finding, C20 only. A delayed authenticated Owner enable request can arrive after a later disable, calculate a fresh relative expiry, and unconditionally overwrite the disable because configuration has no revision or expected-revision precondition. Resume at C20: freeze a monotonic revision or opaque ETag and an atomic expected-revision precondition; add stale-enable-after-disable and lost-response retry tests asserting no state, expiry, or audit mutation; rerun both gates and repeat security review before commit or deploy.

Wave 41 final evidence: control-plane local `make check PROTOCOL_CONTEXT=/tmp/brewmdm-wave41-protocol-5690f072` passed after one transient advisory-test retry and a complete clean rerun; the macOS complete repository gate passed, including the serial endpoint-log suite and packaging checks. The repin CI debt is paid at the code-identical markdown heads: control-plane 7566e62 run 32044513939 attempt 2 SUCCESS; macos-agent b089f8f run 32044516095 attempt 2 SUCCESS. Later current heads contain tracker Markdown only and are workflow-path-filtered, so no exact-SHA run exists for them. The blocked product WIP remains staged as exactly 27 control-plane paths and 23 macOS paths, zero unstaged product paths, and is preserved in pushed annotated tags `bma-0003-wave41-wip` at snapshot commits 6eb55468847d9ca01c5f6ea32cbf2c9454e3a860 and 9e180f5e7be020bfd4cafaee4547ce4fce7dbd95 respectively. No source landed and no stage deploy or live batch proof was attempted after the security BLOCK.

Wave 42 preflight correction: both consumer trees are clean, so the Wave 41 staged-WIP wording is stale. The only preserved product sources are the pushed annotated tags bma-0003-wave41-wip; Wave 42 will use them as reference and reimplement on the post-rename baseline.

## Wave 42 C20 contract freeze

Decision taken unattended from the in-repo OIDC expected-revision precedent: use a per-device monotonically increasing PostgreSQL BIGINT configuration revision, with virtual revision 0 for no row. The owner configure body is strict and carries expectedRevision; the repository authorizes, locks the active endpoint and configuration, compares before calculating database-time expiry, and on success increments once and inserts exactly one configuration-set audit entry in the same transaction. A stale expected revision returns 409 conflict with no state, expiry, revision, actor or configured time, or audit mutation.

Add a no-store owner configuration GET returning disabled and revision 0 when absent, or the persisted enabled or disabled state, absolute times and revision. Keep the agent protocol ConfigurationV1 response unchanged; this requires no protocol surface. Lost-response retry deliberately returns the same 409 rather than replay-success, then the authorized owner read resynchronizes. Preserve the documented owner endpoint-update convention by rejecting Idempotency-Key; the expected revision is the sole mutation identity and precondition.

Named proofs: owner virtual and persisted revision read; revision-0 create; concurrent same-revision one-winner CAS; stale-enable-after-disable no mutation; lost-response retry no mutation; repository conflict no audit or expiry mutation; strict request/header and OpenAPI 200 and 409 coverage.

## Wave 42 mandatory security review BLOCK (2026-08-18)

C20 is closed in the uncommitted integrated implementation: the reviewer confirmed fresh DiagnosticsManage authorization, active-device/configuration row locking, exact expected-revision comparison, one-winner monotonic increment, database-derived expiry, atomic configuration/audit persistence, and no state, expiry, revision or audit mutation for stale-enable and lost-response conflicts. Both final local repository gates passed. The second CodeRabbit pass in each repository used the m7kni plan and returned zero findings.

The mandatory integrated adversarial review returned BLOCK on one Medium availability/failure-isolation defect in Sources/BrewMDMDaemon/BrewMDMDaemonEndpointLogStreamComposition.swift. EndpointLogAdmissionBuffer.requeue prepends the complete failed suffix without reapplying capacity. During sustained recorder failure, each drain can admit another capacity while the prior suffix is in flight and then combine both sets, growing retained records N to 2N to 3N while retrying every 50 ms. The excess is outside the durable outbox and loss ledger, recreating AC #11s unbounded pre-outbox memory-pressure path.

Concrete resume boundary: implement one bounded aggregate across queued and in-flight records; convert every overflow into bounded loss accounting; add a sustained recorder/persistence-failure test with concurrent admission proving memory remains bounded, primary logging remains prompt, and all excess is accounted. Then rerun the macOS focused suite and complete repository gate and obtain a fresh integrated adversarial security PASS before any product commit.

No BMA-0003 product source was committed or pushed. No exact-SHA product CI, staging deploy, endpoint re-enrolment, real attributed batch, expiry or opt-out proof was attempted after BLOCK. The final uncommitted product WIP remains in the live control-plane and macos-agent worktrees on heads c2bec30 and 42cd6bd respectively; protocol remains clean at 1c1ee4d44d0310f941119ea3204452fd891f4b91.

## Wave 42 durable WIP snapshots

Decision taken unattended: preserve the blocked post-rename implementation before descending the ladder. Pushed annotated tag bma-0003-wave42-blocked-wip in both repositories. The control-plane snapshot commit is 5ae829263cd44971839588f00a3ca814b38466d0 and contains exactly 27 product paths from head c2bec30. The macos-agent snapshot commit is 1e82ee1a2ff4f91fef1ecd44adf86552ec1e5023 and contains exactly 23 product paths from tracker head d8e030c. Both live indexes retain those exact staged product sets; the tags are recovery safety nets, not mainline product commits.

## Wave 42's BLOCK finding is CLOSED in the WIP (2026-08-18, main thread)

The single Medium availability/failure-isolation finding is fixed in the preserved WIP. **Not landed** —
BMA-0003's own gate requires a fresh adversarial security review over the integrated two-repository
result before any of this source reaches main, and committing this file alone would put partial,
unmounted endpoint-log code on main, which wave 38 deliberately refused.

**The fix.** `EndpointLogAdmissionBuffer.requeue` now reapplies the aggregate bound: after the merge,
`records.count <= capacity` holds unconditionally. The tail is dropped, not the head — requeued records
are older and `insert(at: 0)` already places them first, and `admit` refuses the *newest* when full, so
trimming the head would make the two paths disagree about which record survives. Every dropped record is
accounted per level through the existing `lossIndex` bucketing, with the same saturation style `admit`
uses. `admit`, `take` and `complete` are unchanged.

**Reachability, re-derived — and the first test was wrong.** The growth window is the IN-FLIGHT window,
not the retry backoff. `requeue` runs *before* the 50 ms sleep and clears `inFlight`, so during the sleep
`records` already holds the requeued set and `admit` correctly sheds to the ledger. Growth happens only
while `take` has emptied `records` and the drain is suspended inside `await recorder.record(...)`.

A first attempt at the regression test used `FlakyEndpointLogStreamRecorder`, which throws immediately.
That makes the in-flight window microseconds wide, so **the test passed with and without the fix** — a
false pass of exactly the documented class, a double more permissive than the real path. Replaced with
`GatedFailingEndpointLogStreamRecorder`, which blocks inside `record` until released and then throws,
holding the window open deterministically.

**Evidence.** With the trim removed the test fails at the bound —
`Expectation failed: maximumDepth <= capacity`. With it present the suite passes 19/19, and the complete
repository gate passes: `Scripts/check.sh` → `complete repository gate passed`, `GATE_EXIT=0`, run bare
with the exit code captured on its own line.

A read-only `admissionDepth()` seam was added to `BrewMDMEndpointLogStreamRecorderCell` so the bound can
be asserted directly. It is required: a conservation assertion cannot see this defect, because `admit`
keeps shedding to the loss ledger while retention grows behind it.

**Durably preserved** as pushed tag `bma-0003-wave43-requeue-fixed` at snapshot
`047e745a46e277bb210db7fb85575281282c7696`, on top of the 23 staged paths.

**Resume boundary:** run the control-plane gate, CodeRabbit both repos, then the mandatory fresh
adversarial security review over the integrated result. Only on PASS land each individually buildable
commit, prove exact-SHA CI, deploy the schema-bearing control plane to stage, re-enrol both lab
endpoints, and prove a real attributed batch plus expiry/opt-out.

Wave 43 mandatory integrated adversarial security verdict: BLOCK on two Medium defects after both repository gates and final CodeRabbit reviews passed.

1. Authentication-authority loss after the route precheck is collapsed into shared ErrRefused/HTTP 400. If the session expires or is revoked before the custody/transaction recheck, the endpoint classifies 400 as terminal refusal, deletes the immutable batch, and records false serverRefused loss. Resume by introducing a distinct authentication-authority error for session/key/device custody loss, map it to 401, keep payload/signature/digest/configuration failures terminal, and add an interleaving renewal test proving the exact batch is retained and resent.

2. endpoint_log_stream_audit_events is unbounded and outside retention/quota. Accepted-batch, configuration and Owner-query events accumulate indefinitely; ON DELETE SET NULL deliberately detaches batch audit rows and the other event classes have no parent deletion path. Resume by binding all three event classes to an explicit bounded retention path, preferably the existing retained audit subsystem, with expiry tests for accepted-batch, configuration and query events.

The Wave 42 requeue finding itself passed: the reviewer confirmed the aggregate trim and gated in-flight-window test are sound. Control-plane make check PROTOCOL_CONTEXT=../protocol passed after the post-fast-forward repair; macOS Scripts/check.sh evidence remained valid because macOS source did not change. Final CodeRabbit used the m7kni plan in both repositories; macOS returned zero findings, and control-plane had no Critical/Warning with one timestamp suggestion dismissed because the frozen C20 virtual disabled revision-0 contract requires zero timestamps.

No BMA-0003 product source was committed or deployed, and no endpoint was restarted, re-enrolled or cadence-modified. The exact reviewed WIP remains staged: control-plane 27 paths, patch f19bcc12143b812dd365b665dc4afcddb94b0032bd14e1bbea3a77c05da646a9; macos-agent 23 paths, patch 6c8af790f696948eadc4a0fa74f11356c0af41a041c269521390ae33b3daf305. It is durably preserved in pushed annotated tag bma-0003-wave43-security-blocked, snapshot commits a966eddb45483775f20b6d503f32edee47757676 (control-plane) and 9caaac2b5fae8970b42dbb9ca792fbf2dc27d1ee (macos-agent).

Wave 44 landed the control-plane half at 03c53a4cc29aab00900820c571e16cbbf25bfbde and the macOS half at 0bdb3fe18d0300a7b81be91d3a61c95c7b9bff75 after separate control-plane, macOS and seam security PASS verdicts under recorded decision 1(b). Exact-SHA CI passed: control-plane run 32132562171 and macOS run 32133412377. The signed test-only package run 32134868391 passed its full gate, skipped the production-key step, and produced a SHA-verified/notarised package bound to the macOS product SHA.

Live stage proof: macos26 endpoint 31239eee-2d8a-44c3-a897-3270e5dbf62e and macos27 endpoint 6baa0129-6326-4c0c-a082-681af9167d9d each delivered one attributed batch that was read through the authenticated Owner query route with three closed-vocabulary records and truncated=false. macos26 later held at 2 batches/5 records with last receipt 12:21:01Z before its 12:21:41Z endpoint-authoritative expiry. macos27 held at 1 batch/3 records with last receipt 12:20:06Z before explicit revision-2 disable at 12:20:48Z. At 12:24:52Z both daemons retained post-install PIDs 20959/61891, both endpoints remained active, and last_seen_at continued advancing; no restart or cadence change was used for the stop proof. Reachable review Mediums remain independently gated in BMC-0005.01, BMA-0003.01 and BMA-0003.02; the audit-mode retention Medium is unreachable because production configure hardcodes diagnostic and service rejects audit.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Parked before implementation: Wave 37 source inspection proved BMA-0003 necessarily crosses the signing/XPC boundary forbidden by goal §8. No product source changed and no acceptance criterion is proven; the implementation resumes only after a dedicated endpoint-log-batch-v1 signing-purpose prerequisite is explicitly authorised, reviewed, and wired.

Wave 38 cleared the reviewed signing prerequisite and produced focused endpoint/control-plane experiments, but no BMA-0003 acceptance criterion is claimed. Parked before landing on durable endpoint state, receipt/loss lifecycle, compressed transport, atomic server custody/replay/retention, integration wiring, full gates, and live proof. WIP is preserved uncommitted in both worktrees.

Wave 39 parked Tier 1 on an adversarial security BLOCK. The implementation and generated artifacts remain uncommitted in control-plane and macos-agent. Resume at the three review findings recorded in the implementation notes, rerun the full review and exact-SHA gates, then deploy and prove a real attributed batch plus expiry. No live batch reached the control plane.

Security-review addendum: the resume boundary has four findings, not three; the unbounded pre-outbox Task backlog is also blocking.

Wave 40 closed the prior four findings and passed both repository gates locally, but the mandatory integrated adversarial re-review BLOCKED on four new Medium data-loss, consent, and publication-liveness findings. No BMA-0003 source was committed or deployed, and no real attributed batch reached the control plane. The full Wave 40 WIP remains staged in both consumer worktrees at the recorded resume boundary.

Wave 41 completed the cross-pipeline invariant sweep and the integrated implementation passes both local repository gates, but the mandatory review boundary remains blocked before landing. The implementation closes all four Wave 40 findings and every enumerated producer path is covered by a named test. Two cross-lifecycle security contracts remain unfrozen: retention deletes the only accepted/refused replay identity, and Owner configuration has no revision/precondition or idempotency identity to reject delayed stale consent updates. No BMA-0003 source was committed or deployed, and no real attributed batch reached the control plane. Resume only after C19/C20 semantics are authorised and tested, then repeat the adversarial review before commit, exact-SHA CI, schema-bearing stage deploy, re-enrolment and live proof.

Correction to the preceding Wave 41 summary: the security review proved C19 is PASS for the current diagnostic lifecycle because retry authority expires at least six days before replay identity retention. The final security verdict remains BLOCK on C20 alone: delayed stale Owner enable can reverse a later disable without a revision/precondition. Resume at C20 only.

Wave 41 final evidence: control-plane local `make check PROTOCOL_CONTEXT=/tmp/brewmdm-wave41-protocol-5690f072` passed after one transient advisory-test retry and a complete clean rerun; the macOS complete repository gate passed, including the serial endpoint-log suite and packaging checks. The repin CI debt is paid at the code-identical markdown heads: control-plane 7566e62 run 32044513939 attempt 2 SUCCESS; macos-agent b089f8f run 32044516095 attempt 2 SUCCESS. Later current heads contain tracker Markdown only and are workflow-path-filtered, so no exact-SHA run exists for them. The blocked product WIP remains staged as exactly 27 control-plane paths and 23 macOS paths, zero unstaged product paths, and is preserved in pushed annotated tags `bma-0003-wave41-wip` at snapshot commits 6eb55468847d9ca01c5f6ea32cbf2c9454e3a860 and 9e180f5e7be020bfd4cafaee4547ce4fce7dbd95 respectively. No source landed and no stage deploy or live batch proof was attempted after the security BLOCK.

Wave 42 reimplemented the post-rename two-repository product diff and closed C20 locally. Both complete local gates passed and both final CodeRabbit passes returned zero findings. The mandatory integrated security review nevertheless BLOCKED landing on one Medium AC #11 defect: sustained recorder failure can make the nominally bounded in-memory admission queue grow without bound because requeue does not reapply aggregate capacity or account overflow. No product source landed, no product CI or stage deploy ran, and no real attributed batch reached the control plane. Resume at the bounded aggregate plus sustained-failure/concurrent-admission test recorded in the implementation notes, then repeat the full macOS gate and security review.

Wave 43 parked BMA-0003 on a mandatory adversarial security BLOCK: retryable authentication-authority loss can be misclassified as terminal HTTP 400 and delete an immutable batch, and endpoint-log audit storage has no bounded retention path. Resume only after both defects have focused regression coverage, both complete repository gates pass, and a fresh integrated adversarial review returns PASS. No product commit, deploy, re-enrolment, live batch, expiry or opt-out proof occurred; exact staged WIP is preserved under bma-0003-wave43-security-blocked in both repositories.

Wave 44 completed BMA-0003. The two repository halves landed after sliced security PASS verdicts, exact-SHA CI is green, the schema-bearing control plane is deployed to stage, and signed current agents on both lab endpoints delivered attributed closed-vocabulary batches visible through the Owner API. Natural expiry on macos26 and explicit revisioned opt-out on macos27 stopped further streaming while endpoint authority/liveness and daemon processes remained healthy. Follow-up Mediums are recorded in BMC-0005.01, BMA-0003.01 and BMA-0003.02 with independent gates.
<!-- SECTION:FINAL_SUMMARY:END -->
