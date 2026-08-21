# Endpoint log streaming

## Status and boundary

This is the frozen design for macos-agent#43.  The wire format is **OTLP
logs**.  It is not a format comparison and it does not authorize an
implementation.

The first delivery is a temporary, Owner-enabled diagnostic stream.  The same
ingestion, custody, integrity and query model also supports a later audit
retention class without replacing the data path.  It does not make an endpoint
a general-purpose log exporter.

This design requires a protocol revision and therefore stops here.  The new
schemas, limits, generated bindings, route registration, and consumer pin
updates must be cut together with macos-agent#42 and control-plane#57.  The
protocol repository is fenced for this wave.

## Non-negotiable properties

- A record contains only closed-vocabulary fields.  It contains no message
  body, path, origin, credential, manifest, package content, identifier,
  digest, version, or arbitrary attribute.
- The daemon alone owns network delivery.  The root helper gains neither a
  network client nor a new service.  A failure in recording, buffering,
  signing, or uploading is never allowed to delay or alter enrolment,
  inventory, containment, update, or a brew invocation.
- An Owner action is the only enable/extend/disable authority.  The endpoint
  applies an absolute expiry locally and exposes the active state and expiry
  through its existing local status surface.  There is no employee consent
  workflow and no new Mach service.
- Device and tenant attribution come from the authenticated device session at
  the control plane.  The endpoint does not put either identity in OTLP.
- Every accepted batch is integrity-verifiable.  A batch whose signature cannot
  be verified is not accepted as audit-capable data.

The source boundary is intentionally stricter than the current unified-log
record.  `BrewMDMEndpointLogRecord` has fields useful for local diagnosis that
are not closed vocabulary (`digest`, versions, package and team identifiers).
The streaming translator must be a whitelist, not a serializer of that type.

## OTLP contract

### Resource

Each OTLP `ResourceLogs` has exactly these resource attributes:

| OTLP resource attribute | Value | Cardinality rule |
| --- | --- | --- |
| `service.name` | `brewmdm.endpoint` | one fixed value |
| `service.namespace` | compiled product identifier prefix | `uk.brewmdm` for test; `app.brewmdm` for production |
| `telemetry.sdk.name` | `brewmdm` | one fixed value |
| `telemetry.sdk.language` | `swift` | one fixed value |

No resource attribute may contain a tenant, device, serial number, hostname,
user, installation, package, process ID, OS version, agent version, protocol
revision, or an arbitrary key/value pair.  In particular,
`service.instance.id` is absent.  The authenticated ingest principal supplies
tenant and device custody server-side; neither is eligible for an OTLP label.

The control plane may index the fixed resource attributes and the server-held
tenant/device keys for its own bounded device query.  It must not promote any
log attribute, device identifier, or event timestamp to a fleet-wide label.
This is the cardinality boundary: dimensions are the fixed resource values plus
the five enumerated fields below; all identity and time-range filtering is a
control-plane query predicate, not a metrics label.

### Log record

The OTLP log-record body is absent.  The severity number and text are derived
only from the existing event severity: `DEBUG`, `INFO`, or `ERROR`.

| OTLP log attribute | Required | Source and allowed values |
| --- | --- | --- |
| `brewmdm.component` | yes | `daemon`, `containment`, or `root-helper` |
| `brewmdm.event` | yes | a member of `BrewMDMEndpointLogEvent` |
| `brewmdm.stage` | no | a member of `BrewMDMEndpointLogStage` |
| `brewmdm.cause` | no | a member of `BrewMDMEndpointLogCause`, including only its closed HTTP-status form |
| `brewmdm.disposition` | no | a member of `BrewMDMEndpointLogDisposition` |

No other log attribute is permitted.  The protocol validator rejects unknown,
missing-required, duplicate, wrongly typed, or out-of-vocabulary attributes.
It also rejects a body.  The timestamp is the producer's event timestamp; the
control plane separately records receipt time and never substitutes it for the
event time.

`root-helper` remains a valid protocol vocabulary value so the contract stays
total over the logging type.  Version one does not make the root helper a
stream producer: it remains unified-log-only.  The daemon and containment
processes are the initial producers.  Forwarding root-helper records through a
root-to-daemon store or a helper RPC would be a new privilege-adjacent local
seam and needs its own review; it must not be added under this design.

## Authority, visibility and diagnostics levels

The protocol batch adds an authenticated device configuration document with a
closed state (`disabled` or `enabled`), issue time, absolute expiry, and a
retention class (`diagnostic` or `audit`).  It is delivered from one fixed
agent route on the existing device-session transport.  It is ordinary
authenticated configuration rather than a signed policy: it has no arbitrary
destination, selector, payload field, or privilege effect.  The destination
is the enrolled reporting origin and the schema fixes the route and
vocabulary.  Every Owner mutation is audited with actor, target, prior state,
new state and expiry.

The control plane resolves targeting before serving the device document.  The
endpoint receives one effective result and never implements fleet, group, or
device precedence.  The server refuses an expiry outside the new protocol
limits file.  The endpoint is independently authoritative for expiry:

1. It begins collection and upload only after decoding a valid, unexpired
   enabled document.
2. It stops collection and upload when its local clock reaches the expiry,
   even if it cannot refresh.
3. A previously valid document can remain effective only until that absolute
   expiry; a failed refresh cannot extend it.
4. Disabling or expiry deletes unsent diagnostic payloads.  The control plane
   already knows the authorization end and its last acknowledged sequence, so
   it represents that tail as uncollected rather than receiving data after
   consent has ended.

The existing local status interface shows `disabled`, `enabled until <time>`,
or `expired`, plus fixed delivery health and the last acknowledged sequence.
It shows no log data.  This is visibility of an Owner-controlled diagnostic
mode on the device, without a new user control channel.

Diagnostics level and streaming are separate gates:

- The diagnostics configuration decides which existing closed records are
  emitted locally for each component.  It never changes an event's severity or
  makes a record richer.
- A valid stream configuration decides whether an emitted daemon/containment
  record is also copied to the local stream outbox.
- Streaming never raises a diagnostics level.  A raised level with streaming
  therefore increases volume, while either gate being inactive limits it.
- The current default level remains `info`; neither configuration preserves a
  raised state past its own expiry.  Stream collection must not read the macOS
  log store, so persistence configuration is not a prerequisite for upload.

## Durable outbox, backpressure and loss

The daemon owns a durable, service-account-only outbox.  It stores the
sanitized OTLP payload and fixed delivery metadata, never the source log
message.  It is append-only until an accepted receipt, survives daemon restart,
and is bounded exclusively by new protocol limits.  Those limits define total
bytes, records, batch bytes, batch records, batch age, retry delay, and the
maximum retained loss-ledger entries; no duplicate numeric cap belongs in
agent or control-plane source.

The outbox assigns a monotonic local sequence to each accepted sanitized
record.  A batch is an immutable contiguous sequence interval.  Batching is a
commit boundary: an upload sends the retained bytes for one complete batch;
the sender never rebuilds an unacknowledged batch or resumes in its middle.

When capacity is exhausted, eviction is deterministic:

1. discard the oldest queued `DEBUG` record or batch first;
2. then discard the oldest queued `INFO` record or batch;
3. discard `ERROR` only when no lower-severity queued data can make room, and
   then discard the oldest error data;
4. never discard an error in favour of retaining lower-severity data.

Records that cannot be sanitized, exceed a protocol bound, age out, lose their
authorization, cannot be signed, or receive a terminal server refusal are
also dropped rather than blocking product work.  Each removal atomically adds
a durable loss-ledger entry with the lost sequence interval, severity bucket,
and one closed reason: `buffer-pressure`, `record-invalid`, `record-oversize`,
`batch-oversize`, `authorization-expired`, `batch-expired`,
`signing-unavailable`, or `server-refused`.  The ledger is itself bounded and
coalesces adjacent equal-reason/severity intervals; if it must coalesce more,
it records the wider interval rather than silently forgetting loss.

Loss accounting travels in the next authorized batch as structured batch
metadata, not as a synthetic endpoint log record.  The control plane persists
the gap and reason beside the stream sequence, making an absence auditable.
After an authorization expires, no new transport is permitted merely to report
loss; the control plane records the known expiry and last receipt as the
terminal gap boundary.

Delivery failure is deliberately out of band.  The outbox updates a bounded
health record using fixed codes such as authentication unavailable, transport
retrying, signing unavailable, terminal refusal, and backpressure.  It is
shown through local status and sent in the next normal authenticated agent
report when one exists.  It must never emit another endpoint log event, create
an unbounded retry log, or feed a failed batch back into itself.

### Construction and configuration discovery

The read-only daemon status surface deliberately distinguishes a verified
policy disablement from a failed first configuration refresh: an authenticated
disabled configuration is `disabled` with healthy delivery, while an initial
refresh that did not yield a verified configuration is `disabled` with
`transport-retrying` delivery.  The latter is not a claim that the Owner
disabled streaming.

Outbox construction has the same local `transport-retrying` indication after
its bounded construction attempts exhaust.  The control plane does not read
daemon status over its device transport and this design adds no such surface.
Instead, its existing configuration record is the compensating detection:

| Control-plane configuration record | Endpoint observation | Interpretation |
| --- | --- | --- |
| No stream configuration issued | No stream is expected | Never-yet-configured endpoint |
| Verified disabled configuration | No stream is expected | Policy disablement |
| Verified enabled configuration, then no batch or receipt after the endpoint's bounded startup window | Configured-but-silent | Construction failure is discoverable for investigation |

The final row is a documented residual, not a retry owner or a new reporting
channel.  It preserves the existing bounded attempts and local status while
letting the control plane distinguish configured silence from expected
absence using configuration data it already holds.  It does not infer a
construction fault from silence where no enabled configuration was issued.

## Integrity, receipts and retries

Every batch is signed with the endpoint's existing device-identity P-256
signing key.  The protocol batch adds a dedicated
`endpoint-log-batch-v1` signing purpose to the already restricted signing
purpose enum and root-helper signing API.  The signed input is a canonical
envelope containing the schema identity, batch identifier, sequence interval,
record count, loss-ledger digest, and SHA-256 of the exact uncompressed OTLP
payload, domain-separated as `brewmdm endpoint-log-batch v1`.  The payload is
then compressed for transit; compression bytes are not the signature subject.

The control plane verifies the signature against the device public key already
bound at enrolment, recomputes each digest, validates the closed OTLP mapping,
and binds the batch to the device and tenant resolved from the session.  It
does not accept a claimed device identity from the payload.  This gives the
future audit class device-origin and tamper-evidence without introducing a new
key, Secure Enclave path, signing service, command capability, or remote root
operation.

The upload route uses the existing canonical reporting origin and an
in-memory device session.  A delivery cycle may reuse an already-valid session
from reporting transport; it must not persist the bearer, create a second
origin, follow redirects, retain cookies, or establish a parallel background
channel.  The endpoint reuses the existing hardened HTTP behavior and adds one
fixed log-batch route.

The batch identifier is the idempotency key.  On an ambiguous failure, `429`,
or `503`, the daemon retains and resends exactly the same signed payload and
batch identifier after the protocol-defined retry policy.  A `401` permits
fresh session acquisition before resending the same bytes; it never recollects
or re-signs a retained batch.  Malformed receipts, mismatched identifiers,
signature rejection, invalid mapping, and unauthorized device state are
terminal for that batch and enter the loss ledger.

An accepted or replayed receipt contains the batch identifier, accepted
sequence interval, server receipt time, and stream receipt identifier.  It is
strictly decoded.  A receipt commits the whole batch only; partial acceptance
is invalid.  This is the protocol resume boundary: after restart or retry, the
endpoint resumes at the first unreceipted batch, while the control plane treats
the same batch identifier and signed bytes as replay rather than a second
event set.

## Control-plane custody, querying and retention

The control plane is the sole custodian.  Ingest authenticates the device,
validates/signature-checks the batch before durable commit, assigns tenant and
device custody from that authentication, and stores the immutable payload,
normalized closed fields, sequence interval, loss ledger, signature, and
receipt metadata.  It never forwards an endpoint directly to an observability
vendor and it does not make the endpoint choose a destination.

Owner queries are tenant-scoped and device-scoped by default.  They require a
bounded time interval and filters drawn only from the five closed fields; query
and export actions are audited.  Fleet-wide queries are aggregated counts over
the fixed vocabulary or explicitly paginated device results, never an
unbounded raw-log scan.  The control plane applies server retention regardless
of endpoint availability and records deletion as a retention action, not as a
silent disappearance.

Retention has two server-enforced classes defined by protocol limits and
control-plane policy:

- `diagnostic` is short-lived, tied to the explicit diagnostic authorization,
  and is deleted at the applicable diagnostic retention boundary;
- `audit` uses the separately configured audit retention boundary and retains
  the signature, receipt, loss intervals and custody metadata with the record.

The initial Owner UI may enable only the diagnostic class.  Enabling audit
collection is a later explicit Owner authorization surface; it reuses this
format, signing and custody contract but is not implied by a diagnostic toggle.
Quota enforcement happens before accepting a batch.  Server quota refusal is
an explicit terminal receipt outcome so the endpoint accounts for loss rather
than retrying forever.  Cost controls are therefore: fixed vocabulary, no
identity labels, bounded agent batches/outbox, authenticated device scoping,
bounded queries, class retention, per-tenant storage quota, and explicit
over-quota loss.

## Required protocol cut and implementation sequence

The shared protocol revision must freeze, in one batch with #42 and
control-plane#57:

1. endpoint-log stream configuration and its effective/expiry semantics;
2. OTLP envelope, resource and log-attribute allowlists, and strict validator;
3. limits for outbox, batch, retry, loss ledger, retention and query windows;
4. batch signature purpose, canonical signed envelope, receipt and replay
   semantics; and
5. generated Go, Swift and TypeScript bindings plus conformance fixtures for
   valid data, unknown attributes, dynamic-field rejection, loss gaps,
   duplicate delivery, partial-receipt rejection and signature failure.

Only after that revision is green may a follow-up wave add the daemon outbox
and uploader, the control-plane ingest/custody/query/retention path, the
existing local-status presentation, and the narrowly extended signing-purpose
mapping.  Both consumers then repin the one protocol SHA and prove no old SHA
remains in a hidden-file search.

## Disposition

| Finding | Disposition |
| --- | --- |
| New privilege path | no — daemon delivery uses the enrolled reporting origin and existing device session; the helper remains signing-only |
| Protocol change | yes — configuration, OTLP allowlist/envelope, limits, signature purpose, receipts and replay semantics are shared contracts |
| New Mach service | no — local visibility uses the existing status surface and delivery has no local RPC service |
| Stopping branch | stop at design — cut the protocol once with macos-agent#42 and control-plane#57, then implement against that immutable revision |

### Existing anchors

- `Sources/BrewMDMLogging/BrewMDMEndpointLog.swift` owns the existing component,
  event, stage, cause, disposition and severity vocabularies.
- `Sources/BrewMDMDiagnostics/DarwinDiagnosticsLevelStore.swift` implements the
  existing local, absolute-expiry diagnostics-level behavior.
- `Sources/BrewMDMReportingTransport/` and `docs/reporting-transport.md` define
  the existing canonical origin, in-memory device session, strict receipt and
  retry constraints to reuse.
- `Sources/BrewMDMDeviceIdentity/DeviceIdentityKeyProvider.swift` owns the
  existing P-256 device-identity signing abstraction and purpose separation.
