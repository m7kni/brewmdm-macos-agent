---
kind: design
reader: contributor
design_status: approved
---

# Tap execution authority, receipt, and production-cycle design

This page records a design. For how it works today, see [managed tap trust](tap-trust-policy-and-endpoint-contract.md)
and the [Homebrew containment boundary](architecture.md#homebrew-containment-boundary).

Status: design only. This document is the BMA-0047 implementation contract. It
does not authorise source work, tap dispatch, server routing, a release, or an
`operationtransport.Config.Taps` change. A later implementation task may be
commissioned only after an independent security review returns a non-BLOCK
verdict on this design.

## Scope and existing contracts

This design replaces the endpoint seam that was rejected across waves 27, 29,
30, 32, 33, 34, and 62. It does not resume either retained implementation. The
retained attempts are evidence of failure modes; this document is complete
without them.

The following landed contracts remain binding:

- tap execution is non-root, uses the existing containment coordinator, and
  adds no root-helper method, Mach service, or privilege path;
- an offer binds the exact operation, delivery attempt, offer digest, endpoint
  key and authority version, selected policy identity, canonical tap name,
  canonical public HTTPS remote, connection trust, and
  `credentialHandoff: none`;
- acknowledgement, start, failure, containment report, and result bytes are
  durable before send and replay byte-for-byte;
- `launch-intent` is durable before the only irreversible launch and is never
  launch authority after restart;
- public Git execution uses the dedicated empty, owner-verified home and cannot
  consume ambient or repository-local credential or transport configuration;
- the pinned protocol's `vectors/tap-public-remotes-v1.json` is the one remote
  verdict corpus; and
- tap dispatch remains disabled until a separately authorised implementation
  and integrated security review permit enablement.

Private-tap credential selection and delivery are outside this design.

### BMA-0047 acceptance coverage

| Criterion | Design section |
|---|---|
| AC1 | Sealed final-spawn authority makes an unbound or replayed permit unconstructible and binds policy, target, and freshness through the syscall. |
| AC2 | Terminal evidence and receipt algebra makes an impossible succeeded target state unrepresentable. |
| AC3 | Production lifecycle and required production witnesses admit restart/crash evidence only through production `runCycle`. |
| AC4 | Dynamic authoritative remote corpus and test-double disclosure rule close the empty-label and modified-double gaps. |
| AC5 | Numbered disposition of all seven blocked waves distinguishes structural closure, retained boundaries, and later implementation proof. |
| AC7 | This scope and the implementation commission boundary prohibit production code, routing, server, and release changes. |

## Threat and authority model

### Threats in scope

The endpoint must fail closed against:

1. policy revocation, policy replacement, target-key rotation, re-enrolment, or
   offer expiry racing the final process spawn;
2. a permit constructed by an ordinary package peer, copied, detached from its
   target, retained after use, or replayed for another attempt;
3. a validly shaped but semantically impossible receipt, especially
   `targetState: succeeded` for a refusal, failed launch, or unknown outcome;
4. a crash at every durable-write, latch, network, and mutation boundary;
5. recovery code or a test helper acquiring launch authority that production
   `runCycle` would not acquire;
6. divergent URL parsing, including omission of an empty DNS label; and
7. test doubles that accept a transition their production counterpart refuses.

Authenticated transport does not make response bytes trusted. Every response
is untrusted until it has entered the endpoint's closed receipt algebra.

### Trust and linearization points

The authenticated offer and start receipt prove server decisions, but neither
is a perpetual launch capability. Current local policy, current local target
binding, and freshness are re-established at one final linearization point.

`FinalTapSpawnAuthority` is the sole production owner of that point. It owns a
writer-preferring authority fence shared by:

- effective-policy activation and invalidation;
- endpoint-binding installation, rotation, invalidation, and removal; and
- the final tap spawn read-side transaction.

An authority writer that has arrived before a spawn reader is serviced first.
The writer commits its new local state and increments a monotonic
`authorityGeneration` while holding the exclusive fence. The spawn transaction
holds the read fence from its final snapshot through return from the
`posix_spawn` call. Therefore revocation cannot commit between final validation
and the irreversible syscall. “Current” means current at this documented
linearization point, not at an earlier asynchronous read.

Offer freshness has two bounds. The authenticated absolute `leaseExpiresAt` remains
the cross-restart authority. Within a live boot, the receiver also derives a
continuous-clock deadline from the smaller of the received remaining lease and
the protocol bound; wall-clock rollback cannot extend it. Both bounds must be
live inside the fenced final transaction. A restart before launch derives a new
continuous-clock deadline from the still-live authenticated absolute bound and then
repeats start/current-authority checks. A restart at or after durable
`launch-intent` never mints authority.

The containment coordinator's sole-operation gate remains held for the whole
launch transition. It prevents another managed mutation from interleaving. The
accepted start pre-state and fixed plan are rechecked immediately before the
authority fence and are bound into the permit; a mismatch produces typed
no-launch evidence.

Root or kernel compromise, mutation by an administrator outside the managed
operation path, repository-content immutability, and private credentials are
not claims of this design.

## Sealed final-spawn authority

### Authority coordinates

A permit binds all of the following as one value:

| Coordinate | Bound value |
|---|---|
| Attempt | operation ID, delivery-attempt ID, offer digest, immutable custody digest |
| Target | endpoint ID, device-key ID, key fingerprint, authority version |
| Tap | canonical name, canonical remote, connection-trust mode, credential-handoff mode |
| Policy | effective revision, authenticated-envelope digest, positive allow verdict for this exact tap |
| Execution | accepted start pre-state digest, fixed plan digest, dedicated execution-home identity, fixed argv and protected environment |
| Freshness | authenticated lease expiry, continuous-clock deadline, current authority generation |
| Use | one launch-intent generation and one private consumption cell |

The permit contains the spawn specification. No method accepts a permit plus
separate `name`, `remote`, arguments, or environment that could disagree with
it.

### Construction and consumption API

The implementation must preserve this shape, even if names change:

```text
FinalTapSpawnAuthority.authorizeAndSpawn(liveLaunchIntent)
  await all fallible preparation that does not grant authority
  recheck accepted pre-state and fixed plan
  enter the authority read fence
    synchronously read policy, target, generation, and both freshness bounds
    require exact equality with the durable attempt
    construct private noncopyable TapSpawnPermit
    POSIXTapSpawner.spawn(consuming: permit)
  leave the authority fence
```

`TapSpawnPermit` is nested under the final authority implementation, has a
private initializer, is noncopyable, is not `Codable`, and has no package or
test initializer. `@testable` must not make it constructible. The only tap
variant accepted by `POSIXTapSpawner` consumes that value. Generic process
specifications cannot express tap argv, and the tap spawner cannot be called
with raw argv.

The consumption cell changes irreversibly before the syscall. A syscall error
therefore yields a failed launch, not permission to retry. No permit crosses an
`await`, enters a detached task, is stored in the journal, or survives the
call. Code can represent either a durable launch intent with no authority or a
live single-use permit inside the fenced syscall scope; it cannot represent an
unbound, stale, reusable permit.

The journal also distinguishes the live process that persisted the intent from
a later reader. `persistLaunchIntent` returns a private, noncopyable,
non-`Codable` `LiveTapLaunchIntent` only after file and directory fsync succeed.
That value is the only input to `authorizeAndSpawn`. Reading the same durable
bytes after restart constructs `RecoveredTapLaunchIntent`, whose API exposes
reconciliation only. Raw journal records cannot call the authority owner. A
copied or restored `launch-intent` therefore cannot be promoted back into a
mint request.

If any final coordinate is unavailable or unequal, no permit exists. The
coordinator replaces the reserved unknown evidence with the appropriate typed
no-launch outcome and continues through terminal delivery. It does not call a
launcher to discover that authority was invalid.

### Authority lifecycle

| Stage | Durable state | Launch authority |
|---|---|---|
| Offer through start request | Exact attempt bytes and pre-state/plan predecessors | None |
| Start accepted | Exact start receipt | None |
| Unknown reserved | Durable latch report | None |
| `launch-intent` fsynced | One irreversible-attempt marker | Eligible to request one permit in this live transition only |
| Final fenced check | Same durable intent plus current authority snapshot | One private, noncopyable permit |
| Syscall entered | Consumption cell spent | None, including on syscall failure |
| Restart from `launch-intent` | Durable unknown/reconcilable latch evidence | None; recovery has no mint or spawn API |

## Terminal evidence and receipt algebra

The protocol wire receipt remains a closed `succeeded | failed` value. The
endpoint must stop carrying it as generic receipt bytes plus an independently
decoded containment outcome. Instead, its tap domain projects wire messages
into a closed algebra whose constructors are private.

### Evidence variants

```text
TapTerminalEvidence
  succeeded(SucceededExecution)
  failed(FailedExecution)

SucceededExecution
  outcome = executed-contained
  post-state digest is present
  spawn was entered and returned success

FailedExecution
  launched failure: execution-failed-contained
  no-launch: pre-state-changed | policy-unavailable-or-corrupt | target-denied
  uncertain: containment-unknown
  protocol failure route: prelaunch | post-start
```

Only `SucceededExecution` can construct `SucceededResultPending`, and only a
wire receipt with `targetState: succeeded` can complete it. Every other variant
constructs `FailedResultPending` or `FailedFailurePending`, and only a wire
receipt with `targetState: failed` can complete it. Coordinate and digest
checks remain mandatory in both branches.

The durable journal mirrors these variants with a discriminated union; it has
no `completed` case containing arbitrary optional `resultReceipt` or
`failureReceipt` bytes. Its strict decoder first reconstructs the evidence
variant, then the matching pending or completed variant. Thus an unknown or
no-launch report paired with a succeeded receipt has no in-memory or durable
state constructor. The response is refused while the exact failed submission
remains pending for replay. It cannot be stored and “validated away” later,
and it cannot retire the attempt.

The outcome mapping is exhaustive:

| Terminal evidence | Submission | Only admissible receipt |
|---|---|---|
| `executed-contained` with post-state | result | succeeded |
| `execution-failed-contained` | result | failed |
| `pre-state-changed` | result | failed |
| `policy-unavailable-or-corrupt` | result | failed |
| `target-denied` | result | failed |
| `containment-unknown` | result | failed |
| prelaunch or post-start failure request | failure | failed |

This requires no new wire member. The real server already derives target state
from accepted containment/failure evidence; the endpoint's typed projection
makes the same rule constructive rather than advisory.

## Production lifecycle

The journal remains separate from the package-operation journal. A request is
durable before send, a receipt is durable before the next transition, and
retirement is durable before successor polling.

| State | One production-cycle action | Crash/restart action |
|---|---|---|
| no record | poll through `HomebrewRemoteOperationWorker.runCycle` | same |
| offer received | persist acknowledgement request | rebuild composition; continue one transition |
| acknowledgement pending | replay exact request | same |
| acknowledged | persist fixed plan, accepted pre-state, and start request | same |
| start pending | replay exact request | same |
| start accepted | reserve unknown report and durably write `launch-intent` | same until intent; after intent use recovery row |
| launch intent | in the original live transition only, request fenced permit and consume it at spawn | never mint or launch; reconcile latch/unknown evidence |
| typed terminal evidence | persist the matching typed result/failure submission | replay only that exact submission path |
| succeeded/failed pending | deliver containment as required, then send exact request | same |
| typed completed | durably retire | same |

Each call to production `runCycle` starts at most one tap transition and always
performs its policy-convergence opportunity. A suspended transition can block a
successor, but not convergence. Recovery never loops through several private
transitions inside one cycle.

There is no witness-only lifecycle API. `runThrowing`, `drainThrowing`, or an
equivalent helper that drives the tap worker directly must be removed from the
production target. Unit tests may test pure encoders and algebra constructors,
but lifecycle, crash, restart, polling, convergence, launch, and retirement
claims enter through `HomebrewRemoteOperationWorker.runCycle`.

## Required production witnesses

### Restart and crash matrix

The crash harness constructs the same top-level production composition used by
the daemon. Each simulated restart discards and reconstructs the operation
worker, tap worker, client, coordinator, authority fence, policy reader, target
reader, state collector, report sink, latch handle, and process runner. Only
declared durable external state survives: journal/latch files and the durable
server-double state. Reusing an actor, provider, sink, binding object, or
in-memory sequence across restarts invalidates the witness.

For every occurrence, not merely every boundary name, inject immediately
before and after journal write/fsync/rename/directory-fsync, latch
retain/replace/clear, acknowledgement/start/result/failure transport,
launch-intent durability, final authority acquisition, permit consumption,
the spawn syscall, containment delivery, and retirement. Drive cycles until a
typed terminal receipt is durably retired or a named unavailable predecessor
correctly prevents polling. Assert:

- at most one spawn syscall for the attempt;
- no spawn after reconstruction from `launch-intent`;
- no network or syscall boundary before its exact durable predecessor;
- no unequal replay at any coordinate;
- no successor polling before durable retirement; and
- one policy-convergence opportunity per production cycle, including while a
  transition is suspended.

### Authority race matrix

Use production policy activation and endpoint-binding mutation paths against
the shared authority fence. Queue policy revocation, policy replacement,
target rotation, target removal, expiry, and authority-generation change at
every final-check boundary. A mutation queued first must commit first and
produce zero spawn calls. A spawn whose read transaction linearizes first may
make exactly its one bound syscall before the writer commits. No test may
simulate this by changing a synchronous sequence double outside the production
fence.

### Dynamic authoritative remote corpus

Load the complete pinned protocol corpus and assert its whole-file identity;
do not maintain a shortened endpoint copy. For every row, deliver an offer via
production `runCycle` and advance it to the final authority/spawn boundary.
Accepted rows reach the syscall observer once. Rejected rows, including
`interior-empty-label` (`https://a..b/...`), cannot construct the canonical tap
target and produce zero syscall observations. A static decoder,
`isCanonicalPublicRemote`, or process-specification construction test does not
satisfy this witness.

Endpoint intake must immediately project a protocol-strict decoded offer
through one `CanonicalPublicTapTarget` constructor. Every later endpoint stage,
including final spawn preparation, carries that value rather than reparsing its
strings. There is no duplicate final validator that can split labels
differently. The protocol decoder and this projection both consume the same
authoritative corpus. A separate syscall-boundary test proves that only a
consumed sealed permit can reach the real POSIX path.

## Test-double disclosure rule

Every introduced or modified double in the later implementation must have a
review-visible disclosure adjacent to its declaration and one row in a single
test manifest. Each disclosure names:

1. the production counterpart;
2. every production rule the double enforces;
3. every relevant production rule it omits;
4. the narrower fact the test may claim; and
5. the production witness that compensates for each omission.

“Behaves like production” is not a disclosure. The implementation diff's list
of introduced or modified conformers must equal the manifest's list; an
unlisted double fails the gate.

The rejected wave-62 diff already identifies the minimum manifest rows:

| Double | Required omission disclosure | Permitted claim only |
|---|---|---|
| `CompositionTapTransport` | device authentication, lease/current-authority checks, custody, durable transaction, unequal-replay rules | selected server receipt mapping |
| `CompositionTapReportSink` | authenticated delivery, durable server acceptance, retry behavior | report submission observation |
| `RecordingTapLauncher` | authority fence, private construction, one-use consumption, host/repository/home checks, real syscall | fixed argv/environment observation |
| `TapLaunchCounter` | all runner and syscall rules plus authority and corpus enforcement | launch count |
| `ProductionMatrixTapLauncher` | all runner and syscall rules plus authority, corpus, isolated-home, and repository checks | launch count in crash ordering |

The production `runCycle`, authority-race, dynamic-corpus, and real-syscall
witnesses are the compensating evidence. Comments alone do not compensate for
an omitted rule.

## Numbered disposition of all seven blocked waves

Legend: **structural** means this design removes the unsafe constructor or
parallel path. **Implementation** means a later task must build and prove the
contract. **Retained** means an accepted landed boundary is not redesigned but
must remain covered.

1. **Wave 27.** The unreachable server fallback and unequal-journal race are
   retained server obligations; the accepted server store must continue to
   distinguish not-found from refusal and commit one canonical receipt. The
   missing containment input is already closed by the landed tap target/plan
   vocabulary. Evidence binding, current policy/target authority, and the
   absent restart journal are structurally closed by the immutable attempt
   coordinates, fenced permit, typed terminal algebra, and production-cycle
   lifecycle. Implementation must prove exact cross-side replay and the full
   restart matrix before routing changes.

2. **Wave 29.** The changing journal digest is structurally replaced by one
   immutable custody root. Ordered containment evidence, the fixed plan,
   accepted pre-state, recoverable latch/result ordering, terminal refusal,
   and durable retirement are structural lifecycle/type-state requirements.
   Empty execution home and repository-local transport refusal are retained
   production constraints. The hard-coded fsync recorder and convergence
   starvation gaps become implementation obligations of the occurrence-based
   `runCycle` matrix. Permissive receipt doubles are covered by the receipt
   algebra and mandatory disclosure/negative witnesses.

3. **Wave 30.** Composition-bypassing restart, latch/journal crash windows, and
   per-write rather than global ordering are structurally excluded by the
   `runCycle`-only lifecycle and complete reconstruction rule. Accepted
   pre-state is bound into the sealed permit. The remote-set disagreement is
   structurally excluded by one canonical target constructor and one pinned
   corpus. Repository-local Git configuration refusal is retained. Bounded
   one-transition cycles and all repeated-occurrence injections remain later
   implementation obligations.

4. **Wave 32.** The policy/target race is structurally closed by the shared
   authority fence and consuming permit. Decoder/final-validator divergence is
   structurally closed by `CanonicalPublicTapTarget`; the empty-label and
   punycode rows remain dynamic-corpus implementation evidence. Deduped crash
   occurrences, unrelated-fsync satisfaction, and a permissive terminal double
   remain implementation obligations of the production matrix, receipt
   algebra, and disclosure gate.

5. **Wave 33.** Separation of authority from `posix_spawn`, impossible success
   receipts, helper-driven restart evidence, and the duplicate empty-omitting
   validator are each structurally closed respectively by the fenced sealed
   permit, terminal algebra, `runCycle`-only witnesses, and single canonical
   target. The authority races, real receipt mismatch, complete reconstruction,
   and dynamic corpus are mandatory later implementation evidence.

6. **Wave 34.** The four repeated boundaries receive the same structural
   closure: authority and spawn share one fenced transaction; no-launch/unknown
   cannot construct succeeded completion; all restarts use production
   `runCycle`; and the full authoritative corpus reaches the dynamic spawn
   boundary. The landed empty-label hardening remains a retained increment,
   not evidence that the dynamic witness has run. All four witnesses remain
   implementation obligations.

7. **Wave 62.** A package-constructible name/remote permit is replaced by a
   private, noncopyable, target/policy/freshness-bound value consumed at the
   syscall. Generic receipt bytes are replaced by the closed terminal algebra.
   `runThrowing`/`drainThrowing` and in-memory restart reuse are forbidden.
   The full corpus must reach the dynamic final boundary, and the five known
   modified doubles plus every later one must satisfy the disclosure manifest.
   These are structural closures in this design and concrete implementation
   and proof obligations in the later task.

## Implementation commission boundary

A later task may implement this design only as one integrated authority,
receipt, and production-cycle change. Splitting off a freely constructible
permit, a generic completed receipt, or a witness-only recovery path would
recreate the rejected seam and is not a partial delivery.

That task must explicitly own every policy/binding writer needed by the shared
fence, the final POSIX tap-spawn surface, the tap journal type-state migration,
production composition, and all affected tests/doubles. Because the product is
pre-v1, an incompatible old tap journal is not migrated or reset automatically.
Its bytes remain in place, tap recovery and successor polling fail closed, and
enablement is blocked until an operator-authorised recovery disposition exists.
It must never be guessed into a new state.

Before any routing or release decision, the implementation must pass focused
tests, the repository gate, an integrated cross-side receipt/failure fixture,
the production witnesses above, and a fresh independent security review.
Source/CI evidence does not prove dispatch, deployment, or live endpoint
execution. `operationtransport.Config.Taps` remains unset throughout this
design and its implementation review.
