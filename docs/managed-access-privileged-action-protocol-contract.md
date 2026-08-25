# Managed-access and privileged-action protocol contract

Status: Wave 69 design freeze for BMA-0061.01. This document authorises no schema cut, generated
binding change, consumer repin, endpoint implementation, release, or activation. It narrows none of
`docs/least-privilege-managed-brew-access.md`; that reviewed design remains the behavioral authority.

## Decision

Wave 70 cuts one immutable, additive protocol family for managed access. Every object is closed,
every enum is closed, unknown cases fail decoding, and exact canonical bytes are retained for replay.
The only initial privileged action is `managedAccessGroupReconcileV1`. It reconciles the fixed
`brewmdm-access` group and can never carry a command, executable, path, file descriptor, environment,
shell text, generic arguments, group name, GID, account database record, or signing request.

The signed effective-policy payload gains optional `managedAccess`. Absence means the feature is not
commissioned and makes no local change. Presence requires exactly:

```text
managedAccess {
  mode: disabled | eligible-local-humans | named-local-humans
  namedLocalUsers: [canonical local short name]
}
```

`disabled` and `eligible-local-humans` require an empty `namedLocalUsers`; the named mode requires
a non-empty, bytewise-sorted, duplicate-free list. Policy names are operator input. Runtime status
never returns names, UIDs, SecureToken state, home paths, shells, or raw directory records.

## Wave 70 schema delta

Add `schema/managed-brew-access.v1.schema.json`, identified by
`urn:brewmdm:protocol:managed-brew-access:v1`, with a top-level `oneOf` over these exact closed
definitions. UUID is canonical lowercase text; digests are 32-byte SHA-256 encoded as 43-character
unpadded base64url; timestamps and UID/GID/PID/generation/count fields are non-negative safe integers;
every named field below is required unless a conditional variant explicitly says null:

- `privilegedActionEnvelope`: `schemaId`, `protocolVersion`, `requestId`, `action`, `intent`,
  `generation`, `payloadBytes`, and `payloadDigest`. It is the bounded stable decode prefix.
- `privilegedActionPresentRequest`: the exact envelope plus `trigger`, `policyIdentity`,
  `desiredMembers`, and `desiredMemberSetDigest`. Trigger excludes uninstall.
- `privilegedActionAbsentRequest`: the exact envelope plus `trigger=uninstall`,
  `ownedGroupRecordDigest`, and `installReceiptDigest`. It has no policy identity or member array.
- `durableActionReply`: envelope coordinates plus `outcome`, `durableDisposition=true`, non-null
  `receiptDigest`, and nullable `refusalReason`.
- `auditUnavailableReply`: envelope coordinates plus `outcome=audit-unavailable`,
  `durableDisposition=false`, `receiptDigest=null`, and `refusalReason=audit-unavailable`.
- `privilegedActionReply`: a structural `oneOf` over those two reply variants.
- `privilegedActionPresentReceipt`: envelope coordinates, trigger, policy identity, canonical whole
  `requestDigest`, peer-requirement digest, numeric OS-derived UID/GID/PID/audit session,
  desired-member count/digest, before/after projection digests, monotonic start/end values, outcome
  and receipt digest. It contains no member identity.
- `privilegedActionAbsentReceipt`: envelope coordinates, trigger, canonical whole `requestDigest`,
  `ownedGroupRecordDigest`, `installReceiptDigest`, peer/runtime context, before/after projection
  digests, monotonic values, outcome and receipt digest. It has no policy identity or member data.
- `privilegedActionReceipt`: a structural `oneOf` over those exact receipt variants.
- `managedAccessEndpointStatus`: common required `schemaId`, `protocolVersion`, `instanceId`,
  `deviceId`, `observedAt`, `policyIdentity`, `mode`, `generation`, `brokerState`, `revocationState`,
  bounded `refusalCounters`, bounded `receiptHistory`, plus required structural `observation` and
  `lastAction`. `brokerState` is `disabled | deny-only | active | unavailable`; revocation state
  is `not-required | pending | complete | incomplete`. Each refusal counter is closed
  `{ reason, count }`; each receipt-history entry is closed `{ generation, receiptDigest, outcome,
  observedAt }` and contains no local peer context.

`observation` is exactly one of: known `{ kind=known, state, eligibleCount, grantedCount,
refusedCount, groupProjectionDigest, accessProjectionDigest }`, with integer counts and non-null
digests; or unavailable `{ kind=unavailable, state, eligibleCount=null, grantedCount=null,
refusedCount=null, groupProjectionDigest=null, accessProjectionDigest=null }`. Unavailable state is
`classification-unavailable | group-conflict | projection-readback-failed`; every other endpoint
state uses known only. `lastAction` is exactly `none { kind=none }`, durable
`{ kind=durable, outcome, receiptDigest }`, or non-durable
`{ kind=audit-unavailable, outcome=audit-unavailable, receiptDigest=null }`. Negative vectors reject
zero-filled unavailable observations, missing known digests, a receipt on none/non-durable, and null
durable receipts.

The same schema family adds local-only `managedAccessBrokerRequest` with exact `schemaId`,
`protocolVersion`, `requestId`, `generation`, `operation`, `packageKind`, and
`canonicalPackageIdentity`. Operation is `formula-install | formula-uninstall | cask-uninstall` and
must agree with package kind. `managedAccessBrokerReply` is a structural union: accepted
`{ requestId, generation, outcome=completed, containmentReceiptDigest, presentationOutput }` or
refused `{ requestId, generation, outcome=refused, refusalReason, presentationOutput }` with null
containment digest. Refusal reason is closed: `access-disabled | peer-ineligible | generation-stale |
policy-refused | group-readback-failed | root-action-unavailable | rate-limited | queue-full |
deadline-exceeded | unsupported-operation | invalid-request | containment-unavailable`. No broker
variant carries argv, environment, path, executable, peer identity or arbitrary operation.

`policyIdentity` is the exact closed tuple `instanceId`, `deviceId`, `baselineRevision`,
`effectiveRevision`, `signingKeyEpoch`, and `canonicalEnvelopeDigest`. `desiredMembers` is a bounded,
canonically ordered array of closed `{ shortName, uid }` objects and is legal only for `present`.
It exists only in the local action transport; it is never accepted by or emitted to the control
plane. The generated cross-language model must make that local-only disposition explicit.

The action enum contains exactly `managedAccessGroupReconcileV1`. Intent is `present | absent`.
Triggers are `boot | verified-policy-change | local-account-change | repair | disable | uninstall`.
Endpoint states are `disabled | reconciling | active | classification-unavailable | group-conflict |
action-refused | action-rate-limited | projection-readback-failed | broker-unavailable |
managed-shell-configuration-present | revocation-incomplete`.

Reply outcomes are `succeeded | no-change | denied-peer-credentials | denied-caller-intent |
invalid-request | unsupported-version | replayed | rate-limited | stale-generation |
replay-conflict | provenance-mismatch | group-conflict | member-resolution-failed | directory-mutation-failed |
readback-failed | audit-unavailable | deadline-exceeded | partial`.

`refusalReason` is null for `succeeded`, `no-change`, and `replayed`; otherwise it is the matching
closed outcome. `audit-unavailable` is the sole non-durable reply. The structural variants above,
not unrelated optionals, enforce the distinction in all generated languages.

Admission order is exact. The shared connection cap and launchd/designated-signature peer check run
first. A failed signature peer, excess connection, handshake timeout, malformed/over-bound envelope, or bytes ending before the
complete envelope invalidates the connection with no reply, no request object, no durable reservation
and no rate event. Once a complete envelope passes its byte/digest/header bounds, runtime UID/GID is
checked after durable reservation; a correctly signed peer with wrong runtime credentials receives
durable `denied-peer-credentials` and consumes budget. The action store
reserves the attempt before payload decode or ordinary domain dispatch. Unsupported payload version,
payload digest/length mismatch, unknown member, invalid conditional shape and same request ID with
different bytes therefore receive durable `unsupported-version`, `invalid-request`, or
`replay-conflict` respectively and consume rate budget. Store reservation failure returns the exact
non-durable audit-unavailable variant and enters deny-only recovery.

Add `schema/managed-brew-access-limits.v1.json` and generate
`ManagedBrewAccessRuntimeLimitsV1` in Swift plus matching Go and TypeScript surfaces. It is the only
numeric source for these exact symbols:

```text
privilegedActionRequestBytes
privilegedActionReplyBytes
privilegedActionMaximumLiveConnections
privilegedActionHandshakeFirstRequestDeadlineSeconds
privilegedActionAttemptsPerWindow
privilegedActionRateWindowSeconds
privilegedActionDeadlineSeconds
privilegedActionReplayEntries
privilegedActionAuditEntries
privilegedActionAuditBytes
privilegedActionAuditUnavailableMetricMaximum
desiredMemberRecords
accountShortNameUtf8Bytes
accountHomePathUtf8Bytes
accountShellPathUtf8Bytes
classifierAccountRecords
humanAccountMinimumUid
namedLocalUserEntries
openDirectoryReadbackRecords
openDirectoryAttributeValuesPerRecord
openDirectoryAttributeValueUtf8Bytes
openDirectoryReadbackBytes
secureTokenAdapterOutputBytes
secureTokenAdapterRuntimeSeconds
groupIdentifierCandidateMinimum
groupIdentifierCandidateMaximum
groupIdentifierSearchAttempts
brokerRequestBytes
brokerReplyBytes
canonicalPackageIdentityUtf8Bytes
brokerAttemptsPerPeerPerWindow
brokerAttemptsPerDevicePerWindow
brokerRateWindowSeconds
brokerPendingRequests
brokerDeadlineSeconds
brokerPresentationOutputBytes
uninstallContainmentDrainSeconds
bootEpochDigestBytes
endpointStatusBytes
endpointRefusalCounters
endpointReceiptHistoryEntries
```

The cut is incomplete unless generated-consumer tests prove every symbol is read and enforced. In
particular, the combined action listeners share `privilegedActionMaximumLiveConnections`; the timer
from accepted connection through one complete request is bounded by
`privilegedActionHandshakeFirstRequestDeadlineSeconds`; the volatile audit-reservation metric
saturates at `privilegedActionAuditUnavailableMetricMaximum`; and package identity is measured as
UTF-8 bytes against `canonicalPackageIdentityUtf8Bytes` before normalization or copying.

`humanAccountMinimumUid` is enforced by the daemon classifier and independently by the root action's
member resolver; Swift tests exercise both boundaries and Go/TypeScript prove the generated constant
is exposed but never reinterpret local eligibility. `namedLocalUserEntries` bounds signed-policy
validation/signing in Go, strict policy decode/classification in Swift, and owner authoring/readback in
TypeScript. The limits file also carries ordinary byte-ingress, nesting, aggregate-node, UUID, digest,
safe-integer, policy-entry, name/member and receipt-history bounds. Wave 70 must freeze reviewed
values in the batch document before schema work; no consumer-local default is permitted.

## Local action endpoints and authority

The generated constants `privilegedActionPresentEndpointSuffix` and
`privilegedActionAbsentEndpointSuffix` have exact values `.root-helper.action.present-v1` and
`.root-helper.action.absent-v1`. The variant-derived identifier prefix is prepended at composition.
The present endpoint accepts the exact daemon peer, resolved `brewmdm` UID and primary GID, and
`present` only. The absent endpoint accepts the exact install-lifecycle peer, UID and primary GID both
root, the absent structural request, and `uninstall` only. It authenticates teardown with the
root-owned group record and install receipt; it never fabricates or requires policy provenance when
policy is unavailable. Both delegate to one process-wide
serial admission domain, generation/replay/rate/audit store, and shared live-connection pool. One
authenticated connection carries one request. A second, late, partial, wrong-intent, or excess
request never reaches action dispatch.

Both root-action and daemon-broker stores persist a digest of the kernel boot-session identifier,
monotonic window start, exhaustion bit and recovery marker. Same digest resumes the persisted bucket.
Missing/invalid identifier or store, a changed digest, or an absent/invalid recovery marker enters
deny-only and marks the corresponding action or broker bucket exhausted. While the identifier remains
unavailable no recovery clock starts. Once valid, the store durably writes a recovery marker and
monotonic start, fsyncs/readbacks it, then waits one complete corresponding generated window before
admitting. Restart resumes that wait; it never refreshes allowance.

## Control-plane and endpoint dispositions

The control plane validates and signs `managedAccess`, persists only authored policy plus the
`managedAccessEndpointStatus` uplink and its identity-free receipt-history summaries, and returns
owner readback without local identities. The complete local `privilegedActionReceipt` is not a network
type and the Go/TypeScript uplink decoder has no constructor for it. The control plane must reject any
runtime payload containing account names, UIDs, SecureToken material, raw group records, peer process
data, policy bytes, or command arguments.

The endpoint strictly decodes the signed term, classifies locally, invokes only the fixed action,
requires exact receipt/readback before broker admission, and reports the bounded status. Offline use
may retain a last-known-good signed policy under the existing trust rules; missing/corrupt local
projection remains deny-only. A repin proves compilation only. Focused production-path tests must
prove policy, action reply, receipt, status, refusal, and every limit are actually read.

## Future MDM attachment

A future MDM imperative action attaches only as a new compile-time privileged-action enum case with
a new exact payload, separately named caller and policy authority, its own bounds, provenance,
blast-radius statement, refusal states, consumer dispositions, tests, and fresh independent SECURITY
review. It never widens or reinterprets `managedAccessGroupReconcileV1`, and it never adds a generic
command, path, executable, argument, environment, data blob, or runtime handler registry.

## Review and wave 70 acceptance evidence

The design-review criterion is evidenced only after an independent SECURITY reviewer returns an
ALLOW verdict against this exact document. Any later edit to a trust boundary invalidates that
verdict. The wave 70 protocol task must then evidence: the batch document was frozen first; schemas,
limits and all three generated languages agree; strict negative vectors cover unknown fields/enums,
oversize values and impossible reply combinations; both consumers read every field; and no schema,
pin, release or implementation file was changed by Wave 69.
