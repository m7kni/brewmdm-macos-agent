# Unified-log persistence for selected diagnostics levels

Issue [macos-agent#55](https://github.com/m7kni/brewmdm-macos-agent/issues/55) asks for
the missing persistence half of endpoint diagnostics. This document is a design
boundary, not implementation authority.

## Decision and boundary

The privilege owner would have to be a new, fixed-purpose root LaunchDaemon, proposed as
`<prefix>.unified-log-persistence`. It is not the root helper. The existing
root helper is custody/signing-only and its two closed XPC surfaces must not
grow a log-configuration or command-execution operation.

The owner has no `MachServices`, no listener, no network client, no device-key
access, no caller-supplied path or argument, and no general command execution.
Its only host mutation is a compiler-fixed invocation of `/usr/bin/log config`
for the variant-derived `<prefix>` subsystem and exactly these existing categories:

| Diagnostics member | Unified-log category | Requested mode |
| --- | --- | --- |
| `daemon` | `daemon` | `persist:error`, `persist:info`, or `persist:debug` |
| `containment` | `containment` | `persist:error`, `persist:info`, or `persist:debug` |
| `rootHelper` | `root-helper` | `persist:error`, `persist:info`, or `persist:debug` |

The local macOS `log(1)` contract establishes that `log config` requires root,
supports subsystem/category-scoped `persist:<off|default|info|debug>`, and
resets a subsystem to default with `--reset`. The current endpoint logger uses
the same subsystem and precisely those categories
([`BrewMDMEndpointLog.swift`](../Sources/BrewMDMLogging/BrewMDMEndpointLog.swift)).

The existing `<prefix>.apply` job is not an alternative owner: it is the
endpoint-update apply boundary. Combining log configuration with package
installation would widen that already privileged operation. The installer is
also not an alternative: it can establish and remove a default state, but it
cannot honour a changing expiry or repair a crash/reboot during a live grant.

## Authority input

The existing `agent-diagnostics-configuration:v1` document cannot be input to
the root owner. Its schema deliberately says it is unsigned because it cannot
reach a privileged path
([`agent-diagnostics-configuration.v1.schema.json`](../../brewmdm-protocol/schema/agent-diagnostics-configuration.v1.schema.json)).
The current service-account-owned `diagnostics-levels.json` is consequently
safe for filtering emitted records, but must never be treated as authorization
to configure the system log.

The protocol supplies a separate signed diagnostics-persistence directive
containing only the three closed levels, its immutable policy/revision identity,
and an absolute expiry. The root owner independently validates that directive's
policy signature and the projection-bound endpoint identity before acting. It
reads no network data and never accepts the unsigned diagnostics file, a daemon
request, an XPC request, or command-line input. Invalid, stale, unavailable,
replayed, or endpoint-mismatched authority is equivalent to no directive. This
does not change the effective-policy signed frames or verifier.

This is intentionally stricter than the existing diagnostics delivery. The
same levels acquire privileged effect once they change system persistence, so
they require signed policy authority rather than an unsigned response.

## State machine and recovery

The owner keeps a root-owned, mode-`0600` fixed record of the last successfully
applied signed-directive digest, expiry, and the three category dispositions.
It is implementation state, not a queue and not authority. A descriptor-relative
temporary-file write, file sync, validation and rename make it crash safe.

On launch, on a validated directive change, and at the directive's absolute
expiry, it follows this state machine:

1. With a live, independently verified directive, configure every category to
   its exact `persist:<level>` value and then publish the applied record.
2. With no live directive, reset every one of the three categories to the
   platform default and then publish the restored record.
3. A crash before recording completion repeats the fixed operation on restart.
   Repeating either an exact mode set or reset is idempotent; no partial state
   authorizes a different action.
4. A reboot runs the owner before any claim of an active diagnostics grant. It
   revalidates the directive and either reapplies it or resets to default.
5. Uninstall stops this owner before deleting its executable and receipt, runs
   the same three-category default restoration, and proves the service and
   root-owned state are absent. A failed reset makes uninstall fail rather than
   claim cleanup it did not perform.

The worker is continuously resident only to wait for a verified directive
replacement or expiry; launchd restarts it after a crash. It has no Mach
endpoint. It must reset on any uncertain state rather than preserve elevated
persistence. The contract restores the platform default, not an arbitrary
pre-existing local override; managed endpoints require that explicit default
postcondition.

## Closed observability

The owner emits only closed-vocabulary endpoint-log records. A later
implementation adds fixed events for `persistence-applied`,
`persistence-restored`, and `persistence-failed`, with a closed cause such as
`authority-invalid`, `authority-expired`, `configuration-failed`, or
`cleanup-failed`. It may include the signed directive digest already admissible
to the endpoint logger, but must not log command output, `log config --status`
text, paths, or an OS error string.

The exit status of each fixed operation determines the corresponding event.
The operator observes the actual mode with the existing local command:

```sh
identifier_prefix=app.brewmdm # production; use uk.brewmdm for test
/usr/bin/log config --status --subsystem "$identifier_prefix"
```

That command is evidence for a person, not parsed free text that grants or
changes authority. There is no new reporting route, no endpoint mutation
acknowledgement, and no new XPC/Mach channel. A failure is visible as the fixed
error record and as a non-default/unknown result in the on-device status check;
it does not silently leave a raised mode asserted as active.

## Required persisted-and-retrievable proof

Run this only against a signed candidate on a disposable enrolled endpoint;
this design does not authorize live installation or policy changes.

1. Record the initial category status using `/usr/bin/log config --status
   --subsystem "$identifier_prefix"`.
2. Deliver a signed, short-lived directive setting `daemon` to `debug` and the
   other two members to their baseline levels. Verify the owner emits its fixed
   applied record and the status command reports daemon `PERSIST_DEBUG`.
3. Allow a real daemon reconciliation cycle to emit its existing debug
   `event=policy-reconciliation-attempt`, then restart the daemon and reboot
   the endpoint.
4. After reboot, query the store—not a stream—with a bounded time window:

   ```sh
   /usr/bin/log show --predicate 'subsystem == "app.brewmdm" AND category == "daemon" AND eventMessage CONTAINS "event=policy-reconciliation-attempt"' --last 24h --style compact --debug
   ```

   The record must be returned after the producing process and the OS have both
   restarted. A live `log stream`, a `Logger.debug` call, or an applied event
   alone is insufficient.
5. Let the directive expire without replacement, verify the restored record
   and status default, reboot again, and run a normal daemon cycle. The former
   debug event must not be emitted under the fallback logger level. This proves
   expiry and reboot recovery do not leave debug persistence active.
6. Repeat with an injected fixed-operation failure. The proof passes only if
   the closed `persistence-failed`/`cleanup-failed` record is queryable and the
   status result is not reported as an active applied directive.

[`endpoint-diagnostics.md`](endpoint-diagnostics.md) remains the operator
guide: it already requires `/usr/bin/log show`, `--info` for retained info
records, and `--debug` when inspecting debug records. The proof above extends
that guide only after implementation is approved.

## Wave 40 authority-delivery addendum (third-attempt revision)

The standalone diagnostics-persistence directive is necessary but not sufficient
authority for a root process. The daemon's enrollment binding and policy trust
state are owned by the unprivileged service account. A root process that trusted
either file would let that account replace the trust anchor and the signed
directive together. This addendum replaces that unsafe assumption with the
complete delivery contract below.

This is a design freeze, not implementation authority. The delivery and trust
projection types do not exist in the current protocol pin. A future reviewed
protocol cut and both consumer implementations are prerequisites. This wave does
not change the protocol, effective-policy verifier, root helper, package, launchd
jobs, or a host.

### Independent projection authority and exact wire values

Each build variant compiles a closed table of P-256 projection-authority keys
for the sole purpose `diagnostics-root-trust-projection-v1` into the fixed root
owner. Test and production tables differ. A table row is identified by the
exact pair `(projectionAuthorityEpoch, projectionAuthorityKeyId)`, where the
key ID is the lower-case hexadecimal SHA-256 of the uncompressed SEC1 public
key. The corresponding private keys remain in a purpose-scoped OpenBao signing
broker. They are not policy roots, device keys, endpoint-update keys, or general
document-signing keys.

A package overlap release may compile the current and exactly-next table rows.
Network data cannot add a row. `projectionAuthorityEpochFloor` is monotonic in
root state. Raising it requires a projection signed by the compiled key at the
new floor, so the old key cannot retire itself or name an uncompiled successor.
After that state is published, the old overlap row is refused even while the
binary still contains it. The control plane uses the new row only for agents
that advertise the overlap release, and a later signed package may remove the
retired row.

The successful delivery body is one canonical JSON object with exactly these
members and no others:

| Member | Exact value |
| --- | --- |
| `deliverySchema` | String `diagnostics-persistence-delivery:v1`. |
| `directive` | The exact existing signed `DiagnosticsPersistenceDirectiveV1` JSON value, or JSON `null` only when `projection.payload.kind` is `reset`. |
| `projection` | The signed projection envelope defined below. |

The projection envelope has exactly `payload` and `signature`. `signature` has
exactly `algorithm`, `keyId`, and `value`; `algorithm` is the string
`p256-sha256-p1363-low-s`, `keyId` equals
`payload.projectionAuthorityKeyId`, and `value` is unpadded base64url of the
fixed-width P1363 signature. `payload` has exactly these member names:

| Member | Type and canonical rule |
| --- | --- |
| `acceptedPriorAuthorityStateDigests` | Non-empty, sorted, unique array of lower-case 64-character SHA-256 hex strings. |
| `activePolicySigningEpoch` | Positive unsigned integer. |
| `activePolicySigningKeyId` | Lower-case SHA-256 hex of `activePolicySigningPublicKey`. |
| `activePolicySigningPublicKey` | Unpadded base64url of an uncompressed SEC1 P-256 public key. |
| `activeRootBindingKeyId` | Lower-case SHA-256 hex of `activeRootBindingPublicKey`. |
| `activeRootBindingPublicKey` | Unpadded base64url of an uncompressed SEC1 P-256 public key. |
| `authorityStateRetirementProjectionRevision` | Positive unsigned integer not greater than `projectionRevision`; the predecessor-retirement floor described below. |
| `baselineRevisionFloor` | Unsigned integer. |
| `deviceId` | Lower-case canonical UUID string. |
| `directiveDigest` | Lower-case SHA-256 hex of the exact canonical directive bytes, or the all-zero SHA-256 for `reset`. |
| `directiveLength` | Unsigned byte length of those exact bytes, or zero for `reset`. |
| `effectiveRevisionFloor` | Unsigned integer. |
| `enrollmentGeneration` | Positive unsigned integer. |
| `expiresAt` | Unsigned Unix-seconds integer. |
| `instanceId` | Lower-case canonical UUID string. |
| `issuedAt` | Unsigned Unix-seconds integer. |
| `kind` | Exactly `bootstrap`, `current`, `revocation`, `reenrollment`, `reset`, or `binding-rotation`. |
| `nextRootBindingKeyId` | JSON `null`, except the lower-case SHA-256 hex of `nextRootBindingPublicKey` for `binding-rotation`. |
| `nextRootBindingPublicKey` | JSON `null`, except unpadded base64url of the locally advertised pending uncompressed SEC1 P-256 key for `binding-rotation`. |
| `policyTrustTransitions` | Array of canonical existing `PolicyTrustTransitionV2` values, in ascending successor epoch order. |
| `projectionAuthorityEpoch` | Positive unsigned integer identifying a compiled authority row. |
| `projectionAuthorityEpochFloor` | Positive unsigned integer, not greater than `projectionAuthorityEpoch`. |
| `projectionAuthorityKeyId` | Lower-case SHA-256 hex identifying that compiled row. |
| `projectionRevision` | Positive unsigned integer. |
| `projectionSchema` | String `diagnostics-root-trust-projection:v1`. |
| `revokedPolicyEpochs` | Complete sorted unique array of positive unsigned policy epochs, not a digest or delta. |

Canonical JSON means UTF-8, no BOM or whitespace, no duplicate or unknown
members, object keys in lexical UTF-8 order, shortest decimal unsigned integer
tokens, the exact string spellings above, and arrays in their stated canonical
order. The same rules apply recursively to the envelope and delivery wrapper.
The future protocol cut must generate and enforce the named limits
`DiagnosticsPersistenceDeliveryMaxBytes`,
`DiagnosticsProjectionCanonicalPayloadMaxBytes`,
`DiagnosticsProjectionMaxAcceptedPriorStates`,
`DiagnosticsProjectionMaxPolicyTransitions`, and
`DiagnosticsProjectionMaxRevokedPolicyEpochs`; prose does not duplicate their
numeric values.

The kind-to-byte mapping is exact: `bootstrap` = `0x01`, `current` = `0x02`,
`revocation` = `0x03`, `reenrollment` = `0x04`, `reset` = `0x05`, and
`binding-rotation` = `0x06`. The signed input is the concatenation of these
four frames in order, each encoded as unsigned 32-bit big-endian byte length
followed by the exact frame bytes:

1. ASCII `brewmdm.diagnostics-root-trust-projection.v1`;
2. ASCII `diagnostics-root-trust-projection:v1`;
3. the single mapped kind byte; and
4. the canonical UTF-8 bytes of `payload`.

The signature is P-256 ECDSA over SHA-256 of that concatenation, encoded as a
fixed-width low-S P1363 value. The root recomputes the canonical payload,
mapping, key ID, signature, directive digest, directive length, and policy-key
fingerprint. A projection signature never substitutes for the directive's
independent policy signature.

### Root-held endpoint bootstrap binding

On the first start after installation, before reading the inbox and only while
no authority state exists, the root owner creates an extractable software P-256
key pair for this fixed purpose. The fixed directory
`/private/var/db/brewmdm/diagnostics-persistence-state` is root-owned, mode
`0700`; its only durable leaves are `state.v1`, `binding-active.v1`, and
`binding-pending.v1`, each root-owned, mode `0600`. It also creates one pending
successor pair. The active binding file persists the last advertisement
revision, and the server persists the greatest accepted revision for each pin;
either side refuses a lower or equal revision unless the complete envelope is
byte-identical. The private keys never enter the
service-readable inbox, a network request, the root helper, or the device-key
store. If authority state exists but either required local private key is
missing or corrupt, the owner resets and refuses; it never silently creates a
replacement binding.

The owner publishes a non-authoritative advertisement at the fixed path
`/private/var/db/brewmdm/diagnostics-persistence-binding/advertisement.v1`.
The directory is root-owned and service-group-readable, mode `0750`, and the
leaf is a root-owned, service-group-readable regular file, mode `0440`. Both are
opened descriptor-relative
with the same no-follow, ownership, link-count, mode, sync, and rename rules as
the inbox. The advertisement envelope has exactly `payload` and `signature`.
Its payload has exactly `activeRootBindingKeyId`,
`activeRootBindingPublicKey`, `advertisementRevision`, `issuedAt`,
`nextRootBindingKeyId`, `nextRootBindingPublicKey`, and `schema`, whose value is
`diagnostics-root-binding-advertisement:v1`. Revisions are positive and
monotonic; `issuedAt` is unsigned Unix seconds. Its signature object uses the
same three member names and encoding as the projection signature and is made by
the active local binding key, with `keyId` equal to
`payload.activeRootBindingKeyId`, over the same
unsigned-32-bit-length-prefixed
frames: ASCII domain
`brewmdm.diagnostics-root-binding-advertisement.v1`, ASCII schema, and canonical
payload. The first advertisement is therefore self-signed proof of possession,
not authority.

The daemon base64url-encodes the exact bounded advertisement envelope into the
single request header `BrewMDM-Diagnostics-Root-Binding` on the fixed delivery
GET. The generated limit `DiagnosticsRootBindingAdvertisementMaxBytes` is the
only size bound. The server rejects an advertisement whose `issuedAt` is later
than request time plus `DiagnosticsRootBindingAdvertisementMaxFutureSkewSeconds`
or whose checked age exceeds
`DiagnosticsRootBindingAdvertisementMaxAgeSeconds`. Device-session
authentication supplies instance and device identity; the header cannot choose
them. On first enrollment the control plane
accepts a self-signed advertisement only when that authenticated enrollment has
no binding, pins the active key ID globally to that instance, device, and
enrollment generation under a uniqueness constraint, and obtains an OpenBao
`bootstrap` projection containing the same active public key. Root accepts it
only with no authority state, an exact local private-key match, and exactly the
all-zero digest as the sole accepted predecessor. A service-account key
substitution can therefore cause refusal but cannot establish root authority.
The server re-emits that exact bootstrap projection and pauses later policy
delivery through `DiagnosticsProjectionRecoveryWindowSeconds`; root that has
already published it recognizes the envelope as an exact retry. After the
signed retirement floor closes that window, a root that never accepted it must
use explicit enrollment replacement rather than a zero-predecessor shortcut.

After every accepted projection the active root key remains unchanged except
for `binding-rotation`. Rotation is prepared locally: the advertisement's
pending public key is signed by the active local key, the control plane verifies
that signature against its pin, and OpenBao emits `binding-rotation` naming
both exact keys. Root accepts only when the active key matches current root
state and the next key matches its locally held pending private key. It then
publishes the successor authority state, deletes the old private key, promotes
the pending pair, creates one new pending pair, and republishes the
advertisement. The server makes the next pin primary in the same locked
transition but retains the old pin through
`DiagnosticsProjectionRecoveryWindowSeconds`; during that overlap it accepts
an advertisement signed by either exact key and re-emits the same
`binding-rotation` projection. Root at the old predecessor rotates; root at the
new predecessor accepts that byte-identical projection idempotently. After the
signed retirement floor and recovery window retire the old predecessor, the
server deletes the old pin and refuses it. No ordinary `current`, `reset`, or
`revocation` projection may change either binding field.

Re-enrollment uses `reenrollment`, generation exactly one greater, the old
generation's permitted authority-state digest, and the existing active root
binding. It resets logging before replacing instance, device, enrollment
generation, policy root, floors, and revocations. Binding rotation, if wanted,
is a separate transition before re-enrollment. The server retains the prior
generation and re-emits the exact re-enrollment projection, with later policy
delivery paused, through `DiagnosticsProjectionRecoveryWindowSeconds`; an
already-transitioned root accepts only the exact retry. After retirement, a
root still at the old generation resets and requires explicit re-enrollment.
Loss of all root state requires a new local key and an explicit server-side
enrollment replacement; the server refuses to overwrite an existing pin merely
because a fresh advertisement arrives.

A delivery copied to another normally provisioned endpoint is refused because
its locally held private key and key ID differ. The server also refuses one
binding key ID under two authenticated instance/device/generation tuples and
refuses an old binding after rotation. A bit-for-bit clone that includes the
binding private key and device-session credential is not distinguishable by
software at this layer; it is subject to the existing enrollment-clone
revocation path. This design makes that limit explicit and never treats a
projection key, hostname, serial number, or service-owned file as a hardware
identity.

### Producer and authenticated delivery route

The control-plane policy service is the sole producer. In one transaction it
locks the endpoint, enrollment generation, active policy state, binding pin,
emitted-authority-state ledger, revocations, and resolved diagnostics levels.
It emits the existing
`DiagnosticsPersistenceDirectiveV1` under the active policy key, then obtains
the purpose-scoped projection signature over the exact binding above. It emits
`reset` when no privileged persistence selection is active. A caller cannot
supply levels, coordinates, keys, revisions, paths, or projection fields.

The fixed route is `GET /agent/v1/diagnostics-persistence-delivery`. It uses the
existing device-session bearer authority and derives the device from that
session; there is no device identifier in the URL. It accepts no body, query,
content type, content encoding, or idempotency header. Its only contract-specific
request header is the bounded `BrewMDM-Diagnostics-Root-Binding` advertisement.
A successful response is status `200`, exactly `application/json`, uncompressed,
`Cache-Control: no-store`, and bounded by
`DiagnosticsPersistenceDeliveryMaxBytes`. It is the exact wrapper defined
above. An authenticated reset is a signed `reset` projection with a JSON-null
`directive`, not an unsigned `204` or missing document.

Authentication, database, or signing failure returns the existing retriable
dependency response and never deletes a still-live local slot. The daemon keeps
the last authenticated delivery only until its absolute expiry. A route failure
cannot extend authority. The control plane does not push to the root owner and
the root owner has no network client.

### Bounded recovery without observing root-only state

The signed predecessor is `acceptedPriorAuthorityStateDigests`, not a digest of
the whole root-owned record. Each value is the deterministic authority-state
digest defined below. It contains only canonical signed transition results that
the producer already knows; it excludes the root private keys, clock high-water,
local integrity digest, host-mutation result, and every service-owned value.
The producer therefore never needs to read or trust root-only state.

For every successfully emitted projection the control plane computes the one
possible successor authority object with the same canonical algorithm as root
and records its digest, projection revision, creation time, and predecessor
digests in the locked emitted-authority-state ledger. Emission does not assert
that root applied it. A later projection includes every still-permitted digest
from that ledger from which its complete transition can safely advance. Root
selects its exact current digest from the signed sorted set and validates the
entire successor transition; it does not accept a service-selected index,
receipt, or claimed current state. A missed response, failed slot publication,
root crash before publication, or repeated delivery therefore leaves root at a
digest that a subsequent projection can still name.

The set is bounded by `DiagnosticsProjectionMaxAcceptedPriorStates`. The
producer retains an emitted digest for at least
`DiagnosticsProjectionRecoveryWindowSeconds` and may advance
`authorityStateRetirementProjectionRevision` only in a projection that still
accepts every state it is retiring. An endpoint that accepts that projection
moves above the floor. An endpoint that misses the entire recovery window is
no longer a permitted floor: later projections omit its digest, root resets,
and only explicit re-enrollment can recover it. The producer never truncates a
set merely to fit; if the named limit would be exceeded before lawful
retirement, delivery fails closed and requires re-enrollment.

For `bootstrap`, the predecessor set is exactly the all-zero digest and no
authority state may exist. For `current`, `reset`, `revocation`, and
`binding-rotation`, every predecessor is a nonzero digest from the same
instance, device, and enrollment generation. For `reenrollment`, every
predecessor is a nonzero permitted digest from the immediately preceding
generation. No kind other than `bootstrap` accepts zero. `current` may change
the directive and revision floors and may advance the policy signing key only
through the complete transition chain; it cannot change a binding, revocation
set, or enrollment identity. `reset` has null directive/zero digest/zero length
and preserves all trust and binding state. Those rules make both ordinary and
reset recovery independent of which permitted delivery root last published.

### Fixed service-to-root handoff slot

The package creates one inbox directory at the fixed implementation path
`/private/var/db/brewmdm/diagnostics-persistence-inbox`, owned by root and the
dedicated service group, mode `0730`. Its only permitted leaf is `delivery.v1`,
owned by the service account and group, mode `0600`, with a generated maximum
size of `DiagnosticsPersistenceDeliveryMaxBytes`. The directory is deliberately
an untrusted drop slot: the service account
may replace or remove the leaf but cannot create authority because every byte is
validated against the compiled projection key and projected policy key.

The daemon writes only an authenticated route response. It opens the fixed
directory descriptor with no-follow and beneath-resolution protections, writes
one exclusive fixed-name temporary regular file, verifies owner, group, mode,
link count, and bounded length, syncs it, atomically renames it over
`delivery.v1`, and syncs the directory. It retains no alternate, queue, backup,
symlink, hard link, caller path, or caller-selected filename. A failed write
leaves the prior slot unchanged.

The root owner watches the directory with a filesystem notification and also
arms its own expiry timer. Neither is an IPC listener or authority channel. It
opens only the fixed directory and leaf with the same descriptor-relative
no-follow checks. Missing, malformed, oversized, substituted, expired, or
unverifiable content means no directive and triggers the fixed three-category
reset. The service account can therefore cause only denial/reset, never raised
persistence.

### Strict root validation and state transitions

Before any host mutation, root enforces the generated limits
`DiagnosticsPersistenceDeliveryMaxBytes`,
`DiagnosticsProjectionCanonicalPayloadMaxBytes`,
`DiagnosticsProjectionMaxJSONDepth`, `DiagnosticsProjectionMaxJSONNodes`,
`DiagnosticsProjectionMaxTextBytes`,
`DiagnosticsProjectionMaxAcceptedPriorStates`,
`DiagnosticsProjectionMaxPolicyTransitions`, and
`DiagnosticsProjectionMaxRevokedPolicyEpochs`. It rejects duplicate, unknown,
or noncanonical JSON and recomputes every canonical byte sequence, digest,
length, key ID, and signature.

The transition rules are exact:

1. With no authority state, only `bootstrap` signed by a compiled projection
   authority may proceed. Its predecessor set is solely zero; its active binding
   must match the local private key; and its instance/device/generation must be
   the authenticated server binding carried inside the OpenBao-signed payload.
   Existing service-owned enrollment or policy files are never consulted.
2. With authority state, root first compares the candidate envelope digest with
   `lastProjectionDigest`. An exact byte-identical retry returns the already
   published result without requiring the successor digest to appear in its own
   predecessor set. Otherwise root requires its exact nonzero authority digest
   in `acceptedPriorAuthorityStateDigests`. Projection revision, baseline floor,
   effective floor, authority-state retirement floor, and projection-authority
   epoch floor never decrease. Different bytes at an equal projection revision
   are equivocation and force reset.
3. Within a generation, instance, device, generation, and active binding remain
   exact except for `binding-rotation`. That projection accepts the old
   predecessor for the one-way local-key transition and its own already-published
   successor only as an exact idempotent retry. It changes no policy identity,
   policy key, revocation set, directive, or revision floor other than projection
   revision; other policy delivery pauses during the bounded overlap.
4. A policy epoch change carries one complete ordered chain of existing
   `PolicyTrustTransitionV2` values from the oldest active policy key among its
   accepted predecessors to the projected active key. Each root locates its
   exact persisted public key in that chain and validates the remaining suffix,
   including every old-root signature and new-key proof. A predecessor whose
   key is absent from the chain cannot be listed. Epochs advance one at a time;
   skipped, reordered, old-only, or partially valid chains force reset. The full
   active uncompressed public key and key ID are persisted, so validation never
   relies on a fingerprint standing in for the prior verifier.
5. Within a generation, `revokedPolicyEpochs` must be a superset of the complete
   persisted set for every accepted predecessor. Only `revocation` may enlarge
   it, and no kind may remove an entry. The projected active epoch and any
   accompanying directive epoch must not be revoked. If the newly complete set
   revokes the applied directive, the three categories are reset before the
   successor state is published.
6. `reenrollment` requires generation exactly one greater than every accepted
   predecessor and a predecessor from the immediately prior generation. Root
   resets first, retains the active local binding, atomically replaces instance,
   device, generation, floors, active policy public key, and the complete
   revoked set, and only then may apply an accompanying directive. An ordinary
   bootstrap, `current`, service-owned enrollment change, or zero predecessor
   cannot perform re-enrollment.
7. For non-reset apply, projection and directive instance, device, generation,
   baseline floor, effective floor, active policy epoch, exact digest, and exact
   length match. The directive's independent signature and canonical bytes
   validate under the persisted/projected active public key. Its three members
   are exactly `daemon`, `containment`, and `rootHelper`, with only the existing
   closed levels. `effectiveExpiresAt` is the earlier absolute expiry.
8. For `reset`, `directive` is JSON null, digest is all-zero, length and
   `effectiveExpiresAt` are zero, and the successor `appliedLevels` is null.
   Reset preserves identity, binding, projection-authority floor, policy key,
   complete revocations, and revision floors. The categories are restored
   before successor state publication. Missing, malformed, expired, untrusted,
   retired-predecessor, or uncertain input takes the same host-reset path but
   cannot fabricate a successor authority state.

### Canonical root state and non-self-referential digests

The deterministic `authorityState` object has exactly these members:

| Member | Exact persisted value |
| --- | --- |
| `activePolicySigningEpoch` | The accepted positive epoch. |
| `activePolicySigningKeyId` | SHA-256 key ID of the complete persisted public key. |
| `activePolicySigningPublicKey` | Unpadded base64url uncompressed SEC1 public key. |
| `activeRootBindingKeyId` | SHA-256 key ID of the complete persisted local binding public key. |
| `activeRootBindingPublicKey` | Unpadded base64url uncompressed SEC1 public key. |
| `appliedLevels` | JSON null after reset; otherwise an object with exactly `containment`, `daemon`, and `rootHelper` and their accepted closed level strings. |
| `authorityStateRetirementProjectionRevision` | Accepted retirement floor. |
| `baselineRevisionFloor` | Accepted floor. |
| `deviceId` | Accepted canonical UUID. |
| `directiveDigest` | Exact accepted directive digest, or all-zero after reset. |
| `directiveLength` | Exact accepted directive length, or zero after reset. |
| `effectiveExpiresAt` | Earlier accepted expiry, or zero after reset. |
| `effectiveRevisionFloor` | Accepted floor. |
| `enrollmentGeneration` | Accepted generation. |
| `instanceId` | Accepted canonical UUID. |
| `lastProjectionDigest` | SHA-256 of the exact canonical projection envelope. |
| `lastProjectionAuthorityEpoch` | Epoch of the compiled key that signed the accepted envelope. |
| `lastProjectionAuthorityKeyId` | Exact key ID paired with that epoch in the compiled table. |
| `lastProjectionKind` | Exact accepted kind string. |
| `projectionAuthorityEpochFloor` | Accepted compiled-key retirement floor. |
| `projectionRevision` | Accepted revision. |
| `revokedPolicyEpochs` | Complete sorted unique accepted set, never merely its digest. |
| `stateSchema` | String `diagnostics-root-authority-state:v1`. |

The authority-state digest is SHA-256 of the concatenation of three unsigned
32-bit-big-endian-length-prefixed frames: ASCII domain
`brewmdm.diagnostics-root-authority-state.v1`, ASCII schema
`diagnostics-root-authority-state:v1`, and the exact canonical UTF-8 bytes of
`authorityState`. No digest member occurs in `authorityState`, so this digest is
non-self-referential. Both producer and root derive the same successor bytes
solely from signed projection/directive inputs and the transition rules.

The persisted root record is canonical JSON with exactly
`authorityState`, `authorityStateDigest`, `localStateDigest`, `stateSchema`, and
`wallClockHighWaterUnixSeconds`. `stateSchema` is exactly
`diagnostics-root-persisted-state:v1`. `authorityStateDigest` is the digest
above. `localStateDigest` is SHA-256 over length-prefixed domain
`brewmdm.diagnostics-root-persisted-state.v1`, that schema string, and a
canonical object containing exactly `authorityState`, `authorityStateDigest`,
`stateSchema`, and `wallClockHighWaterUnixSeconds`—that is, the persisted
record with `localStateDigest` excluded. It is therefore also
non-self-referential while detecting changes to the root-only clock state.

The mode-`0600` record and separate binding private-key files are written by
fixed descriptor-relative file sync, read-back, same-directory rename, and
directory sync. They contain no session, network response history, free text,
command output, or queue. The public key and complete revoked set are bounded by
the named protocol limits and are sufficient to validate every old-root
transition and prove monotonic revocation. A digest-only key or revoked-set
representation is forbidden.

### Lifetime and clock-rollback semantics

All lifetime validation uses generated protocol limits, never prose constants.
For a projection, `expiresAt` is greater than `issuedAt`, their checked
difference does not exceed `DiagnosticsProjectionMaxLifetimeSeconds`, and
`issuedAt` is not later than effective time plus
`DiagnosticsProjectionMaxFutureSkewSeconds`. The existing directive must obey
`DiagnosticsPersistenceDirectiveMaxLifetimeSeconds` and
`DiagnosticsPersistenceDirectiveMaxFutureSkewSeconds`. The handoff is live
only until the earlier valid expiry. Recovery
retention uses `DiagnosticsProjectionRecoveryWindowSeconds`; binding
advertisement freshness uses `DiagnosticsRootBindingAdvertisementMaxAgeSeconds`.

On every launch, filesystem event, timer event, and candidate validation, root
computes `effectiveNow = max(systemWallClockUnixSeconds,
wallClockHighWaterUnixSeconds)`. Before applying or continuing any raised mode,
it atomically persists `wallClockHighWaterUnixSeconds = effectiveNow` with a
valid local-state digest. A backward wall-clock step therefore never lengthens
authority; time remains at the high-water mark until the system clock catches
up. A forward step may expire authority immediately. If the high-water value,
local digest, checked time arithmetic, or persistence is unavailable or
invalid, root resets and refuses to apply. Expiry is reached when
`effectiveNow` is equal to or later than `effectiveExpiresAt`.

Mutation and state publication remain idempotent. A crash before publication
leaves the prior permitted authority digest and repeats the fixed operation on
restart. A published state is independently revalidated, including its complete
public key, revoked set, authority digest, local digest, and clock high-water,
before it can sustain raised persistence.

### Package ordering, downgrade, and cleanup

Installation orders the pieces as follows: install the root owner containing the
variant-derived projection key; create and validate the root-owned state and
binding directories and the inbox; install the launchd job without a Mach
service; start it in reset-only state so it creates the local binding pairs and
advertisement; then install a daemon capable of reading that advertisement and
writing the new slot. The control-plane route is enabled only for an advertised
compatible agent build. This prevents delivery bytes from preceding their
verifier.

An upgrade replaces and validates the root owner before enabling a delivery
format or projection-key successor. A downgrade to a build that cannot validate
the current format first stops the owner, performs the fixed reset, and removes
the inbox and root-owned state; it never leaves the raised mode or asks an old
binary to interpret new bytes. Uninstall uses the same stop, reset, absence
proof, and removal order, then removes the binding advertisement and private
keys. A later install creates a new binding and requires the explicit enrollment
replacement described above; it cannot reclaim the old server pin by itself.
Re-enrollment resets before accepting the next generation. Any failed reset,
state or binding removal, ownership check, or service removal makes package
cleanup fail rather than claim success.

No part of this addendum changes effective-policy signed frames or verification,
extends the root helper, adds a Mach service, uses the unsigned diagnostics
configuration as authority, or permits a literal launchd identifier. The job
label and logging subsystem remain derived from the compiled build variant.

### Closure of the Wave 39 adversarial findings

| Finding | Frozen resolution |
| --- | --- |
| Root-held bootstrap binding | Root creates and retains the active/pending private keys; the device-session route and OpenBao projection bind the active public key to instance/device/generation; rotation, re-enrollment, reinstall, copied-delivery refusal, and full-clone limits are explicit. |
| Verifiable monotonic root state | Canonical digest-excluded authority and local record bytes are exact; the full active policy public key and complete bounded revoked set persist; both digests are non-self-referential. |
| Producer recovery | Every projection signs a bounded set of deterministic permitted authority-state predecessors; the producer computes them from its own emitted bytes, retains them through the named recovery window, and never observes or trusts root-only state. |
| Exact bytes and time semantics | Wrapper and member names, kind bytes, current/reset predecessors, named limits, projection-authority overlap identity/floor, root-state digest frames, and wall-clock high-water behavior are frozen above. |

## §5.0a disposition record

**Branch taken: stop at design.** Implementation is not authorised in this
wave.

| Finding | Evidence | Result |
| --- | --- | --- |
| A new privilege path is required | `log config` requires root; current daemon runs as `brewmdm` in [`<prefix>.daemon.plist`](../Launchd/uk.brewmdm.daemon.plist). | A new fixed root LaunchDaemon would require explicit approval. |
| A protocol change is required | The current diagnostics schema expressly forbids privileged effect for its unsigned document. | The separate signed diagnostics-persistence directive and reviewed projection contract are required before root reads any diagnostics selection. |
| A new Mach service is not required | The proposed worker has no clients, no listener and no request/reply operation. | No `MachServices` entry or XPC API. |

## Review decision

The fixed root LaunchDaemon direction is approved, but this revised authority
model still requires an adversarial design PASS. Only after that PASS may the
separately authorised protocol cut encode these exact values. Implementation,
package mutation, launchd changes, and endpoint proof remain unauthorised by
this document. A BLOCK parks the cut; it never permits the unsigned
configuration, service-owned trust, the root helper, or a new Mach service to
bridge the gap.
