# Unified-log persistence for selected diagnostics levels

Issue [macos-agent#55](https://github.com/brewmdm/macos-agent/issues/55) asks for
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
([`agent-diagnostics-configuration.v1.schema.json`](../../protocol/schema/agent-diagnostics-configuration.v1.schema.json)).
The current service-account-owned `diagnostics-levels.json` is consequently
safe for filtering emitted records, but must never be treated as authorization
to configure the system log.

The protocol cut must instead add a signed effective-policy directive containing
only the three closed levels, its immutable policy/revision identity, and an
absolute expiry. The root owner independently validates the effective-policy
signature and endpoint binding before acting. It reads no network data and
never accepts the unsigned diagnostics file, a daemon request, an XPC request,
or command-line input. Invalid, stale, unavailable, replayed, or
endpoint-mismatched authority is equivalent to no directive.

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

## Wave 39 authority-delivery addendum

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

### Independent projection authority

Each build variant compiles one exact P-256 public key and fingerprint for the
purpose `diagnostics-root-trust-projection-v1` into the fixed-purpose root owner.
Test and production variants use different keys. This key is not a policy root,
device key, endpoint-update key, or general document-signing key. Its only power
is to authenticate a diagnostics root-trust projection or an explicit reset for
one enrolled endpoint.

The corresponding private key remains in a purpose-scoped OpenBao signing
broker. The control plane may request a signature over the fixed projection
frames; it never stores or exports the private key. The endpoint contains only
the public key. Rotation of this compiled projection authority requires the
normal signed package ceremony with an overlap release that contains both old
and new public keys; ordinary network data can never replace it.

The projection is a new closed protocol value with exactly these fields:

- schema and protocol version;
- `kind`, exactly `current`, `revocation`, `reenrollment`, or `reset`;
- instance and device UUIDs;
- positive enrollment generation and projection revision;
- baseline and effective revision floors;
- active policy signing epoch, uncompressed P-256 public key, and its SHA-256
  fingerprint, absent only for `reset`;
- a strictly ordered list of existing `PolicyTrustTransitionV2` values;
- a sorted unique list of revoked policy epochs;
- the SHA-256 digest and byte length of the exact diagnostics-persistence
  directive, or the all-zero digest and zero length for `reset`;
- the SHA-256 digest of the prior root-owned state, required for `revocation`
  and `reenrollment` and all-zero only for first enrollment;
- issued-at and absolute expiry; and
- one low-S P1363 signature by the compiled projection authority.

The unsigned projection bytes are canonical UTF-8 JSON: no whitespace, no
duplicate or unknown members, integer tokens in shortest decimal form, arrays
in their stated order, and object keys in lexical UTF-8 order. The signature is
over two-byte-length-prefixed frames in this exact order:

1. ASCII domain `brewmdm.diagnostics-root-trust-projection.v1`;
2. schema identifier;
3. one-byte closed `kind` discriminator;
4. instance UUID bytes;
5. device UUID bytes;
6. enrollment generation as unsigned 64-bit big-endian;
7. projection revision in the same encoding;
8. baseline revision floor in the same encoding;
9. effective revision floor in the same encoding;
10. active signing epoch in the same encoding, zero only for `reset`;
11. active policy-root fingerprint, all zero only for `reset`;
12. SHA-256 of the canonical ordered transition list;
13. SHA-256 of the canonical sorted revoked-epoch list;
14. exact directive SHA-256;
15. exact directive length as unsigned 64-bit big-endian;
16. prior root-owned-state SHA-256;
17. issued-at as unsigned 64-bit big-endian; and
18. absolute expiry in the same encoding.

The root owner recomputes every digest, fingerprint, length, and frame. A
projection signature never substitutes for the existing directive signature:
for an apply, both layers must validate independently.

### Producer and authenticated delivery route

The control-plane policy service is the sole producer. In one transaction it
locks the endpoint, enrollment generation, active policy state, root history,
revocations, and resolved diagnostics levels. It emits the existing
`DiagnosticsPersistenceDirectiveV1` under the active policy key, then obtains
the purpose-scoped projection signature over the exact binding above. It emits
`reset` when no privileged persistence selection is active. A caller cannot
supply levels, coordinates, keys, revisions, paths, or projection fields.

The fixed route is `GET /agent/v1/diagnostics-persistence-delivery`. It uses the
existing device-session bearer authority and derives the device from that
session; there is no device identifier in the URL. It accepts no body, query,
content type, content encoding, or idempotency header. A successful response is
exactly `application/json`, uncompressed, `Cache-Control: no-store`, and bounded
by the generated delivery limit. It contains exactly the signed projection and,
for a non-reset projection, the exact existing signed directive. An authenticated
reset is a signed `reset` projection, not an unsigned `204` or missing document.

Authentication, database, or signing failure returns the existing retriable
dependency response and never deletes a still-live local slot. The daemon keeps
the last authenticated delivery only until its absolute expiry. A route failure
cannot extend authority. The control plane does not push to the root owner and
the root owner has no network client.

### Fixed service-to-root handoff slot

The package creates one inbox directory at the fixed implementation path
`/private/var/db/brewmdm/diagnostics-persistence-inbox`, owned by root and the
dedicated service group, mode `0730`. Its only permitted leaf is `delivery.v1`,
owned by the service account and group, mode `0600`, with a generated maximum
size. The directory is deliberately an untrusted drop slot: the service account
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

Before any host mutation, the root owner enforces the future generated byte,
depth, node, count, lifetime, and text limits; rejects duplicate, unknown, or
noncanonical JSON; validates the compiled projection key and low-S signature;
and recomputes all canonical bytes and digests. It then applies these stateful
rules against one root-owned state record:

1. With no state, only a compiled-authority projection with a positive first
   enrollment generation and all-zero prior-state digest can establish trust.
   An ordinary directive, an existing service-owned policy file, missing state,
   or corrupt state can never bootstrap or repin it.
2. Within an enrollment generation, projection revision, baseline floor, and
   effective floor never decrease. Exact byte-identical retry is idempotent;
   equal coordinates with different bytes are equivocation and force reset.
3. A policy epoch change is exactly the next epoch and carries the existing
   `PolicyTrustTransitionV2`, including the old-root signature and new-key proof.
   The root validates the complete ordered chain from its pinned root. Skipped,
   reordered, old-only, or partially valid transitions force reset.
4. Revoked epochs are monotonic. A compiled-authority `revocation` projection
   must bind the exact prior-state digest. If it revokes the applied or directive
   epoch, reset occurs before the successor state is published.
5. Re-enrollment requires `kind=reenrollment`, enrollment generation exactly
   one greater, and an exact prior-state digest under the compiled authority.
   The owner resets first, atomically replaces instance, device, floors, and
   pinned policy root, and only then may apply the accompanying directive.
   Ordinary bootstrap or a changed service-owned enrollment file cannot perform
   this transition.
6. For apply, projection and directive instance, device, baseline, effective
   revision, signing epoch, exact digest, and length must match. The directive
   epoch must be active and not revoked. Its independent policy signature,
   canonical bytes, levels, and absolute expiry must validate. The effective
   expiry is the earlier of projection and directive expiry.
7. For reset, the directive must be absent, the signed digest and length must be
   zero, and all three categories are restored before successor state is
   published. Expiry, invalidity, absence, clock rollback, or uncertainty takes
   this same path.

The root-owned mode-`0600` state stores only the accepted identity, enrollment
generation, projection revision, revision floors, pinned key epoch/public-key
fingerprint, revoked-epoch digest, exact projection and directive digests,
effective expiry, applied three-level disposition, and the digest of the whole
record. It is written by fixed descriptor-relative file sync, read-back,
same-directory rename, and directory sync. It contains no private key, session,
network response history, free text, command output, or general queue. Mutation
and state publication remain idempotent: a crash before publication repeats the
fixed operation, while a published state is independently revalidated on launch.

### Package ordering, downgrade, and cleanup

Installation orders the pieces as follows: install the root owner containing the
variant-derived projection key; create and validate the root-owned state and
inbox directories; install the launchd job without a Mach service; start it in
reset-only state; then install a daemon capable of writing the new slot. The
control-plane route is enabled only for an advertised compatible agent build.
This prevents delivery bytes from preceding their verifier.

An upgrade replaces and validates the root owner before enabling a delivery
format or projection-key successor. A downgrade to a build that cannot validate
the current format first stops the owner, performs the fixed reset, and removes
the inbox and root-owned state; it never leaves the raised mode or asks an old
binary to interpret new bytes. Uninstall uses the same stop, reset, absence
proof, and removal order. Re-enrollment resets before accepting the next
generation. Any failed reset, state removal, ownership check, or service removal
makes package cleanup fail rather than claim success.

No part of this addendum changes effective-policy signed frames or verification,
extends the root helper, adds a Mach service, uses the unsigned diagnostics
configuration as authority, or permits a literal launchd identifier. The job
label and logging subsystem remain derived from the compiled build variant.

## §5.0a disposition record

**Branch taken: stop at design.** Implementation is not authorised in this
wave.

| Finding | Evidence | Result |
| --- | --- | --- |
| A new privilege path is required | `log config` requires root; current daemon runs as `brewmdm` in [`<prefix>.daemon.plist`](../Launchd/uk.brewmdm.daemon.plist). | A new fixed root LaunchDaemon would require explicit approval. |
| A protocol change is required | The current diagnostics schema expressly forbids privileged effect for its unsigned document. | A signed effective-policy directive is required before root reads any diagnostics selection. |
| A new Mach service is not required | The proposed worker has no clients, no listener and no request/reply operation. | No `MachServices` entry or XPC API. |

## Review decision

Rob must approve the new fixed root LaunchDaemon and the associated signed
effective-policy directive as one privilege-boundary change. The recommended
choice is **approve the bounded owner above, then cut the protocol before any
implementation**. If not approved, leave diagnostics at their existing
non-privileged filtering behavior; do not let the unsigned configuration reach
a root process.
