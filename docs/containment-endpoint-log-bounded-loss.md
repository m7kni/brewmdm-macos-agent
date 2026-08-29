# Containment endpoint-log bounded loss

Containment writes its ordinary local diagnostic log before endpoint streaming. After the
containment result is known, endpoint streaming gets the named limits
`maximumFlushAttempts = 3` and `maximumFlushDuration = 250 ms`. Endpoint streaming cannot delay
stdout, stderr, or the containment exit status beyond that budget.
Each nonblocking recorder-construction failure consumes one of those attempts and is retried only
while the wall-clock budget remains. A transient outbox lock refusal therefore does not become a
permanently nil recorder.

The endpoint buffer holds at most `EndpointLogStreamLimitsV1.batchRecords` records (currently 1,000).
That is the worst-case number of retained records that a permanently failed flush can discard.
Arrivals beyond that retained-record bound are not retained as records: their exact cardinality is
accumulated by severity in non-overlapping windows of at most 250 ms and included in the
corresponding loss representation. Thus criterion #3's explicit bound is at most 1,000 retained
records per operation, with overflow cardinality reported separately, over a worst-case
persistence-uncertainty and per-operation observation interval of 250 ms. The buffer splits retained
records and same-severity overflow at that interval before it makes an operation, rather than
merely waiting 250 ms after a result is available. Each marker carries the exact first and last
observation times for its operation, in Unix nanoseconds.

## Admission and the three pre-admission paths

Once a containment operation is admitted to the endpoint outbox, the recorder reserves the
operation's complete sequence range as a structured loss marker before starting the cancellable
record replacement. The marker names the stable operation id, total count, first observation, and
last observation. A successful atomic replacement removes that marker and stores the records plus
any already-counted overflow. Rename followed by directory-fsync failure is an ambiguous commit:
reload visibility is not itself a durability acknowledgement, and a later retry must complete its
own marker persist before the buffer releases memory. The stable operation id then resolves the
state to either the loss marker or the records, without appending a second copy. The stored identity
is also bound to a canonical digest of the streamed record and overflow payload, so reusing the UUID
for different content fails closed. A loss interval already frozen into a signed or in-flight batch
is never replaced by records.

The pre-admission paths are separate from that admitted-operation contract:

1. A nil recorder requires no sequence reservation. The control plane selected that state through
   policy revision, so absence while endpoint streaming is disabled is expected absence, not silent
   loss.
2. An inactive stream requires no sequence reservation for the same reason: the control plane set
   the disabled state through policy revision, so absence during that disabled window is expected,
   not silent loss.
3. Lock refusal uses the existing bounded lock-contention retry. If that retry is exhausted before
   admission, the residual loss is accepted as unattributable. It is nevertheless bounded by the
   criterion #3 worst-case bound: at most 1,000 retained records per operation, with any overflow
   cardinality represented separately, over at most 250 ms.

Every discard path makes one best-effort structured marker attempt through the
`containment-endpoint-log-loss` unified-log category. That attempt is deliberately not a durability
acknowledgement and never extends the named containment deadline. The nil-recorder and inactive
stream cases do not need a sequence gap; the exhausted lock-refused residual is the documented
unattributable exception. No counter, sidecar, ledger, queue, second allocator, retained retry
owner, or other external ownership mechanism is authorised for it.

Where a sequence range was admitted, the resulting sequence gap is a TELEMETRY-INTEGRITY mechanism,
not tamper evidence. A local administrator can deliberately hold the lock, delete state, or stop
the daemon; no endpoint-only mechanism can make containment loss adversarially attributable.
BrewMDM does not claim complete containment on user-controlled machines.

There is an independent second detection channel: the control plane knows that it issued a
containment command. Absence of any containment signal is therefore itself a detection signal,
independent of the outbox. Device log streaming can be enabled afterward to investigate.

Concurrent arrivals do not expand retained memory while a flush is in progress. They remain in the
bounded buffer when space exists; otherwise their severity and exact count are added to the next
loss operation. Buffered record order is stable. Anything that cannot retain that order is emitted
as loss rather than silently reordered. Before a one-shot flush returns, it seals admission and
turns every in-flight remainder into a best-effort structured loss marker. Later arrivals receive
their own marker immediately, so no mutable overflow window remains only in memory for process exit
to erase.
