# Containment endpoint-log durable ingress journal

## Scope

This design replaces the containment executor's direct writes to the endpoint-log
outbox. It is an internal durability boundary only. It changes no protocol
record, numeric bound, signing purpose, helper capability, Mach service, or
network path.

The containment executor remains a one-shot process. The daemon remains the
only owner of outbox batching, signing, upload, receipts, and retry. Local
unified logging remains synchronous and independent of streaming.

## Required invariants

1. Returning from a successful ingress append means the sanitized record or
   loss count has a durable local owner.
2. A producer retry uses the same identity and cannot allocate a second outbox
   sequence for the same work.
3. The executor never awaits an outbox or network recorder. A stalled daemon,
   signer, uploader, or receipt path cannot delay the containment result.
4. The daemon owns all retry after a segment is visible. Executor exit or
   cancellation cannot abandon a visible segment.
5. Records remain ordered by their invocation-local ordinal. Concurrent
   admission cannot move a later record before an earlier one.
6. Memory, segment bytes, retained segment count, and overflow accounting use
   generated endpoint-log limits. No new numeric bound is duplicated here.
7. An ambiguous publish is reconciled by identity and exact bytes. It is never
   converted into either a blind retry or an assumed success.

## Identities and records

Each containment invocation creates one random `journalID` before its first
endpoint-log record. Every admitted item has the stable identity
`(journalID, ordinal)`, where ordinal starts at zero and advances once per raw
record or represented overflow interval. The identity is local metadata and is
not added to OTLP or any shared protocol type.

One immutable segment contains:

- a closed internal schema/version;
- `journalID` and the next ordinal;
- sanitized endpoint-log records in ordinal order;
- severity-bucketed overflow entries with their first ordinal and count;
- a canonical payload digest covering every preceding field; and
- a state of `open` or `sealed`.

The segment contains no source message, pathname, command argument, package,
credential, device identifier, or arbitrary attribute. Sanitization happens
before journal ownership is accepted.

The existing in-memory admission capacity remains the first bound. When it is
full, a new record advances the ordinal and increments the matching loss
bucket rather than extending retained records. Counts saturate only at their
generated representation bound; reaching that bound makes the segment
unpublishable rather than wrapping or silently forgetting cardinality.

## Producer transaction

The journal lives in a service-account-only directory beside the endpoint-log
outbox, but it has its own lock and files. It never takes the outbox lock. A
shared-outbox lock holder therefore cannot prevent an invocation from creating
its ingress segment.

`record` always writes the ordinary local log first. Under the buffer lock it
then assigns one ordinal, updates the bounded snapshot, and captures one
generation. Only one publisher may own a generation. A later arrival either
joins a not-yet-sealed generation or advances the next generation; it never
mutates bytes already handed to the filesystem transaction.

Publication is descriptor-relative and follows this order:

1. open and validate the journal directory with no-follow semantics, exact
   owner/group, and owner-only mode;
2. take the journal lock and reload any segment for this `journalID`;
3. if the exact generation and digest already exist, return idempotent success;
4. reject the same generation with different bytes, any older generation, an
   unsafe file, or a second live writer for the same `journalID`;
5. write a unique owner-only temporary regular file, read it back, and verify
   the canonical digest;
6. fsync the file, atomically rename it over this invocation's segment, fsync
   the directory, and read back the published identity, generation, digest,
   and bytes; and
7. only then release the in-memory generation.

If an error occurs after rename, the publisher reloads by `journalID` and
compares exact generation, digest, and canonical bytes. An exact visible match
is left for daemon reconciliation; it is not rewritten. A mismatch is terminal
for that publisher. Directory durability still belongs to the daemon until a
directory fsync succeeds, so read-back alone is not reported as durable.

The first record is published when admitted, not deferred until process exit.
The terminal record seals and republishes the same invocation segment before
the executor presents its result. `flush` performs no downstream recording; it
only retries an unowned local generation and waits for the bounded local
journal transaction already in progress. Cancellation stops waiting, but does
not delete a visible segment or start another publisher.

Local storage failure cannot be turned into a product failure or an unbounded
wait. A bounded handoff expiry leaves the exact generation in memory while the
process lives and emits the ordinary local diagnostic. If no segment became
visible before the one-shot process is killed, durable streaming cannot be
claimed; the failure tests must distinguish that unavailable-storage boundary
from recorder, lock-contention, retry, and ambiguous-commit paths. The design
does not claim that finite storage can durably represent events during a
permanent filesystem outage.

## Daemon import and retry

The daemon opens the ingress directory before starting the optional network
stream and scans it again on every endpoint-log retry wake. Scanning and import
continue when session acquisition or upload is unavailable. Only safe regular
files with a valid schema, bound, canonical digest, and exact owner/mode are
eligible. Unknown, malformed, oversized, symlinked, multiply linked, or
identity-conflicting files are quarantined as a closed local health condition;
they are never decoded permissively or deleted as though delivered.

The outbox state gains an internal import receipt keyed by `journalID`. The
receipt stores the segment digest and the next ordinal. Import applies the
remaining records and loss counts in ordinal order in the same locked outbox
mutation that advances the receipt. Record sequences and loss intervals are
allocated only inside that mutation.

On retry:

- the same digest and an already imported ordinal are a no-op;
- the same `journalID` with different bytes is refused;
- a higher valid generation resumes at the receipt's next ordinal; and
- a post-rename outbox error reloads the receipt before deciding whether to
  retry, so a visible commit cannot duplicate a record or loss interval.

After a sealed segment is completely imported, the daemon fsyncs the ingress
directory, unlinks the exact segment, fsyncs the directory again, and then
retires the import receipt. A crash before unlink replays idempotently. A crash
after unlink but before receipt retirement leaves a harmless receipt; reload
may retire it only after proving the segment is absent from a freshly synced
directory. Import receipts are therefore bounded by live or not-yet-reconciled
segments rather than by the lifetime count of invocations.

An open segment is importable through its published generation, but is not
deleted. This preserves a start record across executor death while allowing a
later terminal generation to append without reimporting the start record.

## Capacity and overflow

The journal directory admits at most the generated outbox record cardinality
in live invocation segments. One reserved aggregate file, protected by the
journal lock, holds severity-bucketed counts for work refused because every
segment slot is occupied. Updating that file uses the same exact-byte,
file-fsync, rename, directory-fsync, and ambiguous-commit reconciliation as a
segment. The daemon imports its counts as loss intervals before clearing it.

The reserved aggregate is not optional capacity: the last segment slot is
never allocated to an invocation. A full directory therefore retains a place
to represent pressure. If the aggregate itself cannot be durably updated, the
producer reports local-storage-unavailable and does not claim conservation.
Tests and task evidence must report that boundary separately; a bounded store
cannot promise conservation through permanent failure of the store that owns
the conservation record.

## Startup and reload reconciliation

Daemon startup performs these steps before network delivery:

1. validate and fsync the ingress directory;
2. reconcile visible temporary files by exact target identity and digest,
   deleting only a safe temporary whose target is absent or byte-identical;
3. load import receipts from the outbox;
4. import every eligible segment in stable `(journalID, ordinal)` order;
5. reconcile sealed-segment deletion and stale receipts; and
6. start ordinary batch construction and upload.

The outbox lock and ingress lock are never held together. Import reads and
validates one immutable ingress snapshot, releases the ingress lock, commits it
to the outbox, then reacquires the ingress lock for exact cleanup. This removes
lock-order deadlock. A changed generation is detected at cleanup and simply
gets another import pass.

## Required failure tests

Implementation is test-first and must prove all of these against production
file-operation seams and main-shaped lifetimes:

- the existing implementation fails under real shared-outbox lock contention;
- unique ingress publication succeeds while the outbox lock is held, and the
  daemon later imports the record and overflow count once;
- recorder, signer, uploader, or receipt work that never returns cannot delay
  executor presentation after the local segment is durable;
- executor cancellation and exit after a start-only generation leave it
  reloadable, and a later sealed generation does not duplicate the start;
- file write, file fsync, rename, directory fsync, and exact read-back failure
  are injected at each producer and importer boundary;
- post-rename directory-fsync failure is reconciled after reload without a
  second segment, record sequence, or loss interval;
- concurrent arrival during publication preserves ordinal order and the
  generated memory bound;
- segment saturation updates the reserved aggregate without dropping or
  wrapping counts;
- daemon restart before outbox commit, after outbox commit, after segment
  unlink, and before receipt retirement converges to one import; and
- malformed, unsafe, oversized, conflicting-identity, and digest-mismatched
  journal files fail closed without being deleted.

The final implementation review must cover failure, timeout, cancellation,
one-shot exit, ordering, boundedness, stable identity, lock ordering,
ambiguous commit, reload, and no-duplicate behavior. Any source correction
after that verdict requires a fresh review.

## Superseded work

The preserved two-path buffer-only repair is not an implementation of this
design. After this design receives a security PASS, those two paths are
deliberately reverted before test-first journal work begins. If the design is
blocked, they remain evidence until the task is parked with the review's exact
resume boundary.
