# Endpoint-log local status persistence design

## Decision and scope

BMA-0041 requires one durable, daemon-owned projection of endpoint-log status.
It remains local endpoint state. It is not a control-plane report, an IPC
mechanism, a retry owner, an authorization input, or a second copy of the
endpoint-log outbox.

The existing local status vocabulary is not large enough. This design adds
three cases to `BrewMDMDaemonEndpointLogStreamState` (with the exact XPC raw
values shown):

- `neverConfigured` / `never-configured`: no authenticated endpoint-log
  configuration has ever been established.
- `constructionFailed` / `construction-failed`: the bounded daemon
  outbox-construction attempts were exhausted.
- `statusUnavailable` / `status-unavailable`: no trustworthy current or
  persisted status can be presented.

One new case is not sufficient. `neverConfigured` is required to prevent a
first run from looking policy-disabled. `constructionFailed` is independently
required to separate construction exhaustion from a verified disablement that
retains `signingUnavailable`. `statusUnavailable` is independently required so
an absent, unreadable, corrupt, or unsupported artifact cannot silently become
any legitimate endpoint-log state.

The existing `disabled`, `enabled`, and `expired` cases remain. No protocol
schema changes. No control-plane route changes. No new Mach service, XPC
method, privilege path, root-helper operation, Secure Enclave use, sidecar,
queue, ledger, counter, allocator, or retained retry owner is introduced. The
existing authenticated read-only daemon-status XPC service carries the new
local enum values in its existing `endpointLogStream.state` field.

## Security invariants

1. Only a successfully decoded, structurally valid version-1 artifact may be
   used as restart fallback. Absence and every validation failure publish
   `statusUnavailable`, never `disabled`, `neverConfigured`, or a zero-valued
   legacy default.
2. The artifact never authorizes configuration, recording, signing, upload,
   acknowledgement, or retention. The verified outbox remains authoritative
   for all endpoint-log behavior. Persisted status is presentation evidence
   only.
3. A legitimate state is committed durably before it replaces the in-memory
   endpoint-log presentation. If the mutation cannot be committed, the current
   process presents `statusUnavailable`.
4. Construction exhaustion presents and persists `constructionFailed`. It
   cannot be encoded as `disabled` plus an overloaded delivery-health value.
5. A verified disabled configuration presents and persists `disabled`, even
   when its retained delivery health is `signingUnavailable`.
6. The daemon begins each launch with `statusUnavailable`. A valid artifact is
   held as restart fallback, not exposed as a legacy default, until endpoint-log
   bootstrap either reconciles it with the successfully constructed outbox or
   needs it because the first outbox status read fails.
7. The file is never watched, polled as IPC, or accepted as an instruction from
   another process. Changes become visible only through daemon-owned status
   transitions or a later daemon launch.
8. Unknown future formats are preserved byte-for-byte and never overwritten by
   an older reader. They present `statusUnavailable` to that reader.
9. No persisted field contains policy bodies, endpoint identifiers, server
   origins, credentials, keys, signatures, log records, loss data, or error
   text.
10. Unknown XPC enum values continue to reject the entire secure-coded reply.
    An older local client must fail the read; it must not coerce a new state to
    `disabled`.

## Artifact contract

The fixed production paths are:

- Record: `/private/var/db/brewmdm/endpoint-log-status.v1`
- Lock: `/private/var/db/brewmdm/.endpoint-log-status.v1.lock`
- Temporary record: `/private/var/db/brewmdm/.endpoint-log-status.v1.tmp`

The existing service home `/private/var/db/brewmdm` remains owned by user
`brewmdm`, group `brewmdm`, mode `0700`. The record, lock, and temporary record
must each be a regular file with one hard link, owned by `brewmdm:brewmdm`, mode
`0600`. The account identifiers are the dynamically allocated IDs read from the
running daemon's effective user and group; no numeric UID or GID is persisted
or compiled.

Every open is descriptor-relative to a verified directory descriptor and uses
`O_CLOEXEC`, `O_NOFOLLOW_ANY`, and `O_RESOLVE_BENEATH`. Reads also use
`O_NONBLOCK`. The directory must be a real directory with the exact owner,
group, and `0700` mode. The files must reject symlinks, FIFOs, devices,
sockets, directories, additional hard links, wrong ownership, and any mode
other than `0600`. The complete record is bounded to 4096 bytes and must be
non-empty.

The version-1 encoding is a closed binary frame:

1. the eight ASCII bytes `BMDMELS1`;
2. a four-byte unsigned big-endian payload length;
3. one canonical UTF-8 JSON object; and
4. a 32-byte SHA-256 digest over the magic, length, and payload.

The JSON object has exactly these keys, sorted lexicographically, with no
insignificant whitespace:
`deliveryHealth`, `expiresAt`, `lastAcknowledgedSequence`, and `state`.
Every object contains every key. `expiresAt` is either JSON `null` or a
canonical unsigned-decimal string.
`lastAcknowledgedSequence` is a canonical unsigned-decimal string. Strings are
bounded by their closed enum vocabularies and existing protocol limits. No
unknown or duplicate key, non-canonical integer, trailing byte, invalid UTF-8,
or inconsistent state tuple is accepted.

`statusUnavailable` is an in-memory presentation state and is never a valid
record payload. Its presence on disk is corruption. This is what keeps a
missing or invalid artifact observably different from every durable legitimate
state.

For `neverConfigured` and `constructionFailed`, `expiresAt` is present as JSON
`null`, `lastAcknowledgedSequence` is zero, and `deliveryHealth` is canonically
`healthy`. Delivery health is structurally inapplicable before a configured,
constructed stream exists; clients must branch on `state` and must not render
that placeholder as a positive health claim. `disabled` has no expiry and
therefore also carries JSON `null`; `enabled` and `expired` carry one bounded
absolute expiry string.
Those three configured states retain every existing closed delivery-health
value and the last acknowledged sequence.

The SHA-256 digest detects torn or accidental modification; it is not a keyed
authenticator. A process already running as `brewmdm`, or root, can forge a
syntactically valid artifact. The artifact is therefore prohibited from being
an authority input. Preventing one same-UID BrewMDM executable from modifying
another's file would require a different process identity, sandbox, keyed
custody contract, or privilege surface and is not part of this design.

## Atomic write and durability semantics

The store follows the descriptor-relative atomic-store precedent used by
`DarwinAtomicPolicyTrustStore`, with a nonblocking fixed-name lock and explicit
commit semantics:

1. Take one process-local lock, open the fixed lock file safely, validate it,
   and take `flock(LOCK_EX | LOCK_NB)`. Lock contention is a persistence
   failure; the status read path must not wait on another process.
2. Encode and validate the complete successor in memory.
3. Remove a stale temporary record, create the temporary file with
   `O_CREAT | O_EXCL`, set and read back exact ownership and mode, write all
   bytes, `fsync` it, rewind it, decode it through the ordinary bounded reader,
   and compare the decoded tuple with the intended successor.
4. Atomically `renameat` the verified temporary record over the record name.
   The rename is the visibility commit point. Readers holding the same lock
   observe either the old complete record or the new complete record, never a
   partial frame.
5. `fsync` the parent directory after rename. Success is returned only after
   this sync succeeds.

A failure before rename removes the temporary file and leaves the previous
durable record intact. A failure at or after rename is commit-indeterminate:
the store must not claim rollback, retry the same transition blindly, or
publish the proposed legitimate state. It publishes `statusUnavailable` for
the running process and lets the next locked read determine whether a complete
valid record committed. This matches the existing atomic-store rule that a
visible rename cannot truthfully be reported as an uncommitted mutation.

The prior record is only last-durable presentation evidence. It is never
served as the launch default. The bootstrap rule below prevents a failed prior
mutation from making a new process immediately report a stale disabled state.
No software can promise persistence after the filesystem itself reports an
`fsync` failure; the fail-closed result in that case is `statusUnavailable`.

## Startup and reconciliation

`BrewMDMDaemonStatusStore` must initialize endpoint-log presentation to
`statusUnavailable`, replacing the current implicit `.disabled` default. The
status listener may activate without delaying primary daemon work, but it can
only return `statusUnavailable` until the independent endpoint-log bootstrap
establishes a trustworthy result.

At launch the daemon reads the artifact once under the store lock:

- A valid version-1 record becomes an unexposed restart fallback.
- Absence, unsafe metadata, I/O failure, current-version corruption, or lock
  contention leaves the presentation `statusUnavailable`.
- A recognizable `BMDMELS` frame with an unsupported version sets a
  process-lifetime incompatible-format latch. The bytes are preserved and no
  status mutation is attempted by that build.

Endpoint-log outbox construction continues in its independent bounded task and
does not delay policy convergence, inventory, or operation handling:

- If construction exhausts its existing attempt and wall-clock limits, the
  daemon durably replaces the artifact with `constructionFailed` and then
  publishes it. If that write fails, it publishes `statusUnavailable`.
- If construction succeeds and its first status read succeeds, the daemon
  derives the exact configured status from the outbox, persists it, and then
  publishes it. An enabled expiry at or before the current time is normalized
  to `expired` before persistence and publication.
- If construction succeeds but the first durable outbox status read fails,
  fallback selection is state-gated. Only a valid version-1 record whose state
  is configured `enabled` or `expired` is eligible, with its expiry invariant
  rechecked and an `enabled` record normalized to `expired` when its absolute
  expiry has elapsed. This is the specific Medium requirement: a persisted
  enabled or expired status survives restart even when the first verification
  read throws. A `constructionFailed`, `neverConfigured`, `disabled`, or
  `statusUnavailable` fallback is ineligible, as are an absent, invalid,
  unsupported, or unreadable artifact; each leaves the result
  `statusUnavailable` unless current live reconciliation proves a successor.
- An awaiting-approval snapshot is not a successful live reconciliation. It
  must remain `statusUnavailable`, and repeated reads of that snapshot must
  preserve `statusUnavailable` until current live reconciliation proves a
  successor. Awaiting approval must not be interpreted as `neverConfigured`,
  `disabled`, or an eligible fallback; repeating the same failed read does not
  promote an ineligible state.
- If construction succeeds, the outbox read succeeds, and it proves that no
  authenticated configuration has ever existed, the daemon persists and then
  publishes `neverConfigured`.

After bootstrap, every existing status publication becomes one
persist-then-publish transaction. A refresh failure before any authenticated
configuration retains `neverConfigured`; it does not publish `disabled`.
Verified configuration, expiry, delivery-health, and acknowledgement changes
are projected from the outbox and replace the artifact. A failed projection
read preserves the in-memory last trustworthy status. A failed artifact write
publishes `statusUnavailable` instead of the uncommitted successor.

The persisted fallback is never written back into the outbox and never
changes whether a batch is authorized. Successful live reconciliation always
supersedes fallback presentation.

## State histories and transitions

| Prior history or event | Required presented state | Durable action | Security consequence |
|---|---|---|---|
| Launch before artifact validation | `statusUnavailable` | None | No legacy disabled default is observable. |
| No artifact | `statusUnavailable` | None until live reconciliation | Absence is distinct from every legitimate state. |
| Corrupt, unsafe, unreadable, or contended artifact | `statusUnavailable` | Preserve the record; remove only a stale temp owned by this store during a later mutation | Invalid local bytes cannot fabricate policy disablement. |
| Unsupported future artifact | `statusUnavailable` | Preserve all bytes; latch read-only incompatibility | A downgrade cannot destroy newer state. |
| Constructed outbox proves no verified configuration | `neverConfigured` | Persist exact tuple, then publish | First run cannot look verified-disabled. |
| Later configuration refresh fails with no verified configuration, after live bootstrap reconciliation | `neverConfigured` | Persist only if the tuple changed | Failure does not invent disablement; this is not the first-read fallback case. |
| Verified disabled configuration | `disabled` | Persist exact health and acknowledgement, then publish | Disablement has authenticated provenance. |
| Verified enabled configuration before expiry | `enabled(expiresAt)` | Persist exact tuple, then publish | Absolute expiry is retained across restart. |
| Enabled configuration reaches absolute expiry | `expired(expiresAt)` | Persist exact tuple, then publish | Restart cannot extend authorization. |
| Bounded construction retries exhaust | `constructionFailed` | Persist canonical fault tuple, then publish | Construction failure cannot collide with disablement. |
| Construction later succeeds | outbox-derived state | Persist and publish only after live reconciliation | A stale fault cannot override the outbox. |
| Signing fails, then a verified disable arrives | `disabled` with `signingUnavailable` | Persist exact tuple, then publish | Distinct from `constructionFailed` by state, even when acknowledgement is zero. |
| Current construction succeeds but the first outbox status read throws | configured `enabled` or `expired` fallback only; otherwise `statusUnavailable` | No fallback-to-outbox write | `constructionFailed`, `neverConfigured`, `disabled`, unavailable, absent, invalid, and unsupported fallback never becomes current status; live reconciliation may prove a successor. |
| Awaiting-approval snapshot or repeated read before live reconciliation | `statusUnavailable` | None | A snapshot is not evidence; only current live reconciliation may promote it. |
| Any legitimate-state write fails | `statusUnavailable` | Leave pre-commit record or resolve commit-indeterminate bytes on next read | The running daemon never claims an uncommitted state. |
| Clean uninstall | no state | Remove record, lock, and temp as part of teardown | A later install cannot inherit endpoint state. |

The new states separate the audit's exact collision: construction exhaustion
is `constructionFailed`, while enabled, signing failure, then verified
disablement is `disabled` plus `signingUnavailable`. A zero acknowledgement no
longer participates in that distinction. `neverConfigured` also separates the
first-run refresh history from verified disablement. Persistence separates a
valid pre-restart enabled or expired history from the ephemeral startup
default.

The following collisions deliberately remain:

- All causes of bounded construction exhaustion share `constructionFailed`.
  The local reader learns that construction failed, not whether the signer,
  lock, metadata, or another local operation caused it.
- Absence, corruption, unsafe metadata, lock contention, unsupported version,
  and read/durability failure share `statusUnavailable`. Detailed causes stay
  in local diagnostic logs; the status surface does not expose filesystem
  internals.
- Construction failure after different earlier configurations shares one
  current fault state. The unusable outbox cannot safely assert that an earlier
  configuration remains current.
- Equivalent verified-disabled histories with the same current health and
  acknowledgement remain equivalent. They have the same operational meaning
  and criterion 1 does not require provenance beyond verified disablement.

No required BMA-0041 history remains collided under this model.

## Process access and file threat model

The `brewmdmd` daemon is the sole logical reader and writer. The companion app
and CLI remain read-only consumers through the existing code-signature-pinned
daemon-status XPC service; neither opens this file. The user agent and root
helper do not read or write it. The installer creates only the private service
home. The root uninstaller removes the record and its two fixed siblings.

At the POSIX layer, both the daemon and containment executor run as the same
`brewmdm:brewmdm` identity. Consequently either process has kernel-level access
to a `0600` file in the shared `0700` home, even though containment has no
logical use for it. Root can also access it. Unix ownership cannot distinguish
two executables with the same UID. This is an explicit residual, bounded by the
artifact's non-authoritative role: forged status can mislead the local status
presentation but cannot enable streaming, authorize a batch, change policy, or
obtain signing service. The independent adversarial review must assess this
residual; implementation must not answer it by expanding the root helper or
adding IPC.

An ordinary local user cannot list or open the service home or record and
learns no file contents. Such a user may observe that the fixed service-home
path exists. A correctly signed BrewMDM app or CLI allowed by the existing
status listener learns only the already-defined endpoint-log presentation:
state, `expiresAt` (JSON `null` when it is not applicable), delivery health,
and last acknowledged sequence. The three new states reveal only
never-configured, construction-failed, or status-unavailable. No precise
error, path, server identity, policy body, log content, or key material is
added.

Threats handled by the store are path substitution, symlinks, FIFOs and other
blocking special files, hard-link substitution, wrong owner/group/mode,
oversized or truncated input, malformed and non-canonical encoding, torn
writes, stale temp files, concurrent cooperating access, accidental bit
corruption, and old-reader destruction of a newer format. Root compromise,
same-UID malicious code, offline disk modification followed by valid digest
recomputation, and denial by repeated lock acquisition are outside the
artifact's authenticity boundary. Each yields, at best, false presentation or
`statusUnavailable`; none gains product authority.

## Install, upgrade, downgrade, and uninstall

Fresh install does not place a seed record in the package payload. The service
account lifecycle creates and verifies the private home. The first daemon
launch begins unavailable and creates `neverConfigured` only after a
successfully constructed outbox proves that no verified configuration exists.

Normal same-variant upgrades preserve the service home and version-1 artifact.
A version-1-aware build accepts a valid version-1 record written by any older
or newer build; file-format compatibility, not agent-version ordering, governs
the read. The writer build version is deliberately not stored and no second
version comparator is introduced.

A future format change must use a new frame version and a reviewed migration.
A reader may migrate only a format it explicitly understands, under the same
lock and atomic durability rules. There is no silent reset migration. A
version-1 build encountering a future version publishes `statusUnavailable`,
does not remove or replace it, and thereby permits re-upgrade to recover it.

### Endpoint-update admission contract

The first persistence-capable boundary is the later implementation release
coordinate, denoted `P` in this design. `P` means the exact agent semantic
release coordinate (including its prerelease coordinate) of the first package
whose implementation reads or writes this artifact. It is deliberately not
assigned a concrete version here. Let `F` mean the exact `UInt64`
`rollback_floor` dispatched in the signed manifest for `P`.

`P` and `F` are implementation-release coordinates that must be frozen before
implementation dispatch. The package for `P` must not be admitted to the
supported endpoint-update path, registered, or assigned to an endpoint until
the actual dispatched `rollback_floor` for that package is recorded as the
programme floor in `docs/endpoint-update-release.md`. Every later supported
manifest must carry a `rollback_floor` greater than or equal to that recorded
floor; a lower value is never admitted. This programme-floor rule is a release
coordination contract, while each endpoint's stored floor remains a monotonic
per-endpoint `UInt64` enforced by the existing root-side apply gate. Historical
dispatch rows do not supply `P` or `F`; the implementation release's actual
dispatched row is the source of this programme floor.

These are two independent endpoint-update gates. The existing forward-apply
gate first parses the manifest release version and compares it with the
installed release using full semantic-version precedence: an equal version is
`alreadyInstalled`, an older candidate is rejected as `notForward`, and only a
strictly newer candidate proceeds. Only then does it advance the endpoint's
numeric rollback floor: a value below the stored floor is rejected, an equal
value is accepted without changing it, and a greater value is accepted while
advancing it. A newer semantic version does not bypass a lower numeric floor,
and a higher numeric floor does not authorize an older semantic version.

Normal forward update therefore means a strictly newer candidate whose
`rollback_floor` is at least the endpoint's stored floor. An older candidate
is rejected by the semantic forward-only gate even when its numeric floor is
high. Endpoint-update downgrade is not supported. A same-format,
version-1-aware package that an operator force-installs may still read and
preserve a version-1 artifact; that is format compatibility only, not
endpoint-update downgrade support. An operator with root can force arbitrary
old product bytes and bypass endpoint security invariants; that privileged
action remains outside the local threat model. No root apply authorization
change, downgrade exception, or new privilege path is proposed.

The persistence boundary is also explicit: a candidate immediately below `P`
is pre-persistence and is not admitted as a supported package after `P`; the
candidate at `P` is the first persistence-capable package and must carry `F`;
and a candidate immediately above `P` must be persistence-capable and carry a
floor at least `F`. A same-format operator-forced package is compatible only
when it is version-1-aware; the compatibility promise does not extend to a
pre-persistence build that would resurrect the old ephemeral default. A
downgrade from a future artifact format to a version-1-aware build remains
read-only and fail-closed as described above.

#### Boundary acceptance cases

Once `P` and `F` are frozen, the acceptance witnesses use `I` for the installed
semantic version and `C` for the candidate. `C−`, `C=`, and `C+` mean versions
immediately below, equal to, and immediately above `I` under the existing
semantic comparator. `F−`, `F=`, and `F+` mean `F - 1`, `F`, and `F + 1` (with
`F−` exercised when representable). These cases keep the semantic and numeric
gates separate:

| Candidate versus `I` | `rollback_floor` `F−` | `rollback_floor` `F=` | `rollback_floor` `F+` |
|---|---|---|---|
| `C−` (immediately below) | Reject `notForward`; numeric gate is not reached | Reject `notForward`; numeric gate is not reached | Reject `notForward`; numeric gate is not reached |
| `C=` (at) | `alreadyInstalled`; do not apply or advance the floor | `alreadyInstalled`; do not apply or advance the floor | `alreadyInstalled`; do not apply or advance the floor |
| `C+` (immediately above) | Reject `rollbackFloor` | Apply; floor is unchanged | Apply; floor advances to `F+` |

The separate persistence-boundary witnesses must also cover a candidate
immediately below `P` (pre-persistence, not admitted), exactly at `P` (the first
implementation package, carrying the dispatched `F` only after the programme
floor is documented), and immediately above `P` (version-1-aware and carrying
at least `F`). The same-format operator-forced read witness covers a
version-1-aware older package without treating it as a supported endpoint-update
downgrade. If a reviewer considers concrete values for `P` or `F` mandatory
before accepting this design, that is an uncovered decision for the programme;
this document must not guess a future version or numeric floor, and
implementation dispatch remains unauthorised until those coordinates are
explicitly frozen.

Uninstall must stop the daemon and containment jobs before state removal. It
must remove and prove absence of the record, lock, and temporary paths
explicitly, in addition to the existing exact service-home removal when the
installer owns that account. Removal must not follow links or broaden to a
recursive `/private/var/db/brewmdm` shell deletion. A successful uninstall
leaves no status artifact that a later install can inherit. An upgrade must not
remove any of the three paths.

## Implementation acceptance

Implementation is acceptable only when all of the following are demonstrated:

1. The three new local state values round-trip through the existing secure
   daemon-status reply, have closed expiry/health/acknowledgement invariants,
   and unknown values reject the reply. No protocol package or XPC method is
   added.
2. The default daemon status is `statusUnavailable`, and a production-wired
   first run never exposes `disabled` before authenticated disablement.
3. A production-wired bounded construction exhaustion persists and publishes
   `constructionFailed`; the enabled, signing-failure, verified-disablement
   history persists and publishes `disabled` plus `signingUnavailable`; both
   remain distinct with acknowledgement zero.
4. Restart tests cover persisted `neverConfigured`, `disabled`, unexpired
   `enabled`, time-normalized `expired`, and `constructionFailed`. A forced
   first outbox status-read failure restores only configured enabled or expired
   fallback; `constructionFailed`, `neverConfigured`, `disabled`, unavailable,
   absent, invalid, and unsupported fallback remains `statusUnavailable`, and
   awaiting-approval snapshots plus repeated reads remain unavailable until
   live reconciliation.
5. Absence, empty input, truncation at every frame boundary, digest mismatch,
   duplicate/unknown keys, unknown enum strings, non-canonical integers,
   oversize input, wrong owner/group/mode, extra hard link, symlink, directory,
   FIFO, lock contention, read error, and unsupported format all produce
   `statusUnavailable`. None produces `neverConfigured` or `disabled`.
6. Unsupported-version input remains byte-identical after attempted status
   transitions by the older build.
7. File-write tests witness failure before rename, successful atomic
   replacement, readback mismatch, file `fsync` failure, rename failure, and
   directory `fsync` failure. No partial successor is accepted, and a
   commit-indeterminate mutation is never reported as its proposed legitimate
   state.
8. Live reconciliation supersedes a valid persisted fallback, while persisted
   fallback never mutates the outbox or authorizes an upload.
9. Filesystem integration proves the production names, `brewmdm:brewmdm`
   ownership, `0600` file modes, `0700` directory requirement, bounded
   nonblocking reads, and descriptor-relative no-follow behavior.
10. Packaging tests prove ordinary upgrade preserves the artifact and clean
    uninstall removes and proves absence of the record, lock, and temporary
    paths, including when the service home is retained because the installer
    did not create the pre-existing exact account.
11. Supported update tests prove the frozen endpoint-update admission contract:
    normal updates are strictly forward under semantic version ordering and
    meet the monotonic numeric floor; older candidates fail the semantic gate;
    candidates immediately below, at, and above both boundaries exercise the
    complete matrix; the later `P` release's dispatched `F` is documented before
    admission; and a same-format operator-forced version-1-aware package can
    read the artifact without adding endpoint-update downgrade support or
    changing root apply authorization.
12. App and CLI presentation tests render the three new states without
    interpreting the canonical placeholder delivery health as healthy, and an
    unprivileged filesystem test cannot list or read the record.
13. The complete change receives an independent adversarial security review
    before implementation lands, specifically covering same-UID tampering,
    downgrade preservation, startup ordering, and commit-indeterminate writes.

Testing must use focused store, daemon composition, XPC, presentation,
installer, and packaging witnesses before the proportionate repository gate.
This document itself authorizes no implementation.
