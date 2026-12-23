---
kind: design
reader: contributor
design_status: proposed
---

# Least-privilege managed Homebrew access

This page records a design. For how it works today, see the
[Homebrew containment boundary](architecture.md#homebrew-containment-boundary)
and [local brew commands](local-brew-commands.md).

Status: BMA-0061 design for independent SECURITY review. This document authorises no
implementation, activation, release, protocol cut, or endpoint mutation.

## Decision

Standard users never receive write permission to the Homebrew prefix. The prefix remains owned by
the unprivileged `brewmdm` service identity, and supported package mutations continue through the
existing containment coordinator, operation gate, immediate policy recheck, post-state
classification, and report latch. A local `brewmdm-access` group is an administrator-readable
projection of who may ask for those operations. It is not the prefix group and owns no persistent
product path.

The previously signing-only root helper gains one deliberately bounded privileged-action service.
The initially shipped action enum contains exactly one case:

```text
managedAccessGroupReconcileV1
```

That action may reconcile only the fixed `brewmdm-access` local group. It cannot execute a command
or mutate Homebrew. The enum is closed in each shipped revision: there is no string action name,
plugin registration, generic payload, unknown-case fallback, or caller-selected handler. Adding a
future case is a protocol and security-boundary change, not configuration.

This resolves the missing executable owner in the earlier draft without making the non-root daemon
an OpenDirectory writer and without turning root-helper XPC into a command runner.

## Retained boundaries

- Secure Enclave is categorically excluded. There is no preferred path, fallback, OS-version
  branch, migration experiment, or future hook for it in this design.
- Humans are never added to the `brewmdm` service group and receive no ACL or group-write permission
  over `/opt/homebrew`, BrewMDM state, the containment gate, or the service account home.
- The companion is a user tool that may gain write actions through existing bounded channels; it is
  not a privileged-action peer.
- Cask install is fail-closed. Cask upgrade runs only as a policy-admitted remote operation on an
  installed, outdated cask, through the containment coordinator. Tap mutation and arbitrary or
  external Homebrew commands remain unavailable.
- The new root action does not replace the containment coordinator. Group reconciliation is root
  work; every package mutation remains non-root containment work.
- A local administrator remains outside the containment threat claim. Detected prefix, launcher,
  group, or broker drift is reported as unavailable or noncompliant, never hidden.

## The privileged principal and its callers

The privileged principal is the installed, root-running root-helper executable. It exposes two, and
only two, separately named variant-derived privileged-action Mach endpoints:

- `<prefix>.root-helper.action.present-v1`, whose listener has one exact designated requirement for
  the daemon identifier and accepts only `present`;
- `<prefix>.root-helper.action.absent-v1`, whose listener has one exact designated requirement for
  the install-lifecycle identifier and accepts only `absent` with the `uninstall` trigger.

There is no listener whose designated requirement is a disjunction of those identifiers. The
listener selected by launchd is therefore the caller-class evidence; application code never tries
to determine which alternative matched. In particular, it never re-opens a PID, looks up a process
by PID, or treats PID re-resolution as identity evidence. PID remains bounded audit context derived
from the accepted XPC connection only. Each listener derives UID, primary GID, PID, and audit-session
identifier from that connection; none may be supplied in request bytes.

Both action listeners expose their own secure-coded interface and exported service type but delegate
to the same process-wide serial `ManagedBrewPrivilegedActionAdmissionDomain` and the same root-owned
generation/replay/rate/audit store. They cannot race group state, generations, replay decisions, or
rate accounting through separate domains. The existing status and device-signing interfaces,
signing purposes, key custody, and client sets do not change. Neither action listener nor the shared
action domain has a reference to the signing custody object.

There are two caller classes and no others. The complete caller/intent matrix is:

| Exact endpoint and OS requirement | Required runtime identity | Allowed lifecycle intent | Required trigger and payload |
| --- | --- | --- | --- |
| `present-v1`; exact signed daemon identifier only | resolved `brewmdm` service UID and primary GID | `present` only | any daemon trigger; desired members may be non-empty or empty |
| `absent-v1`; exact signed install-lifecycle identifier only | UID and primary GID both root | `absent` only | `uninstall` only; desired members must be empty |

Every other combination is refused. In particular, the daemon cannot request `absent`; an empty
`present` set is disablement and keeps the owned projection available for later policy changes. The
install-lifecycle peer cannot request `present`, cannot use another trigger, and cannot grant or add
a member.

The CLI, companion, PATH launcher, containment process, arbitrary root process, and a same-team
binary with another identifier are not action peers. One exported service object belongs to one
authenticated connection and accepts one request. A second request on that connection is refused.
An intent received on the wrong endpoint is refused before action-domain dispatch even if its bytes
would otherwise form a valid request.

Keeping the action services inside the existing root helper is the deliberate opening authorised for
this design. Isolation inside that process is still mandatory: two separately named action Mach
endpoints with intent-specific request/reply classes and authorizers, one shared serial action
executor/domain/store, no action/signing exported protocol, and no path from an action payload to
signing code.

That isolation is enforced by SwiftPM dependency direction, not naming convention. A dedicated
`BrewMDMPrivilegedActionXPC` target owns only the action interface and secure-coded transport types.
A dedicated `BrewMDMPrivilegedAction` target owns the authorizer, reconciliation domain,
OpenDirectory adapter, and root-only store, and may depend on the action-XPC target, generated
protocol limits, logging, Foundation/Darwin, and OpenDirectory only. It may not import or depend on
the device-identity signing/custody target, the general root-helper service target, Security key
custody, or a type-erased dependency container. The root-helper executable composition is the sole
target allowed to depend on both action and signing modules. It constructs separate present-action,
absent-action, status, and signing listeners/interfaces/test doubles; the two action listeners alone
receive the same action domain/store, while no action object receives a signing reference and no
signing object receives an action reference. Package-policy and production-composition tests enforce
this graph, the two exact non-disjunctive listener requirements, shared action-domain/store identity,
and action/signing object separation.

## Closed action: `managedAccessGroupReconcileV1`

The request has one secure-coded, versioned shape:

- request UUID and schema version;
- compile-time action enum, whose only initial value is `managedAccessGroupReconcileV1`;
- lifecycle intent: `present` or `absent`;
- monotonically increasing managed-access generation;
- closed trigger: boot, verified-policy-change, local-account-change, repair, disable, or uninstall;
- verified policy baseline/effective coordinates and canonical signed-envelope digest;
- desired local members as canonical short-name/UID pairs when intent is `present`;
- canonical desired-member-set digest.

The request never carries a group name or GID, node name, record type, record attribute, executable,
path, file descriptor, environment, shell text, script, arbitrary arguments, URL, credential,
signing purpose, key selector, or free-form audit text. `absent` rejects a non-empty member list.

The helper re-resolves every requested pair against the local OpenDirectory node and requires exact
name/UID agreement. It accepts no nested group, network directory record, duplicate name, duplicate
UID, root identity, service identity, underscore-prefixed identity, or identity below the classifier
floor. These are a root-side safety floor, not a second policy classifier. The daemon remains
responsible for the complete human-account decision described below.

The root helper maintains a root-owned record of the group GUID it created. An existing group with
the fixed name and no matching ownership record is `group-conflict`; it is never adopted, renamed,
rewritten, or deleted. A missing group with a stale ownership record is also a conflict until a
reviewed repair proves disposition. No caller chooses the numeric GID.

### What the privileged action may do

For the fixed local group only, it may:

1. inspect absence or exact BrewMDM-created identity;
2. create the group with a locally allocated unused GID and persist its GUID provenance;
3. remove members not in the desired set before adding desired members;
4. add only members whose submitted canonical name/UID pair independently resolves;
5. independently read back group name, GID, GUID, attributes, and exact direct membership;
6. delete the group only for `absent`, only when the ownership record matches, and only after exact
   empty-membership readback;
7. write its own fixed root-only generation, replay, rate-limit, and audit state.

All OpenDirectory calls are direct API calls against the fixed local node. The helper never shells
out to account-management tools.

### What the privileged action may never do

It may never:

- spawn or execute any process, shell, script, package manager, installer, or caller-selected code;
- accept or construct generic argv, environment, path, URL, file descriptor, or executable input;
- run Homebrew, alter the Homebrew prefix, or change any prefix owner, group, mode, ACL, or content;
- modify the `brewmdm` user or group, an administrator group, a login user's primary group, nested
  group membership, passwords, authentication authority, SecureToken, sudoers, authorization
  policy, a shell profile, a user home, or a management declaration;
- query, create, migrate, export, select, or use a Secure Enclave key;
- fetch policy, contact the control plane, use a device session, or treat request provenance as a
  remote authorization token;
- write anywhere except its fixed descriptor-confined root-only action state;
- make an unknown action succeed, reinterpret a newer payload, dispatch through a registry, or
  widen `managedAccessGroupReconcileV1` to perform another kind of mutation.

## Provenance, replay, rate, and blast-radius bounds

Before any directory mutation the helper reserves a durable attempt in a fixed root-owned,
descriptor-confined store outside the service-owned state directory. The directory is root-only;
records are mode `0600`, framed, digested, atomically replaced, fsynced, and independently read back.
A terminal update records completion or the exact partial/refused state only after that reservation
succeeds.

If durable reservation is unavailable, no mutation or ordinary action-domain dispatch occurs. The
helper returns the exact `audit-unavailable` reply with `durableDisposition=false` and no receipt
digest. It increments a process-local `auditReservationUnavailable` metric that saturates at the
generated `privilegedActionAuditUnavailableMetricMaximum`, but
does not call that volatile observation an audit record or durable disposition. The shared action
domain immediately enters deny-only recovery and treats every persisted action rate bucket as
exhausted. While the store is unavailable, all later application invocations receive the same
non-durable refusal. On store recovery, the helper must validate generation, boot epoch, replay, and
rate state and durably persist an exhaustion/recovery marker before replying ready; it then refuses
for one complete generated action rate window. A restart cannot clear this state: failure to validate
the store or recovery marker starts deny-only and exhausted. The system never reconstructs a
per-request durable record for an invocation whose reservation failed.

Each attempt records bounded provenance:

- request UUID, action, schema, lifecycle intent, trigger, access generation, and request digest;
- peer bundle/team requirement digest plus OS-derived UID, GID, PID, and audit session;
- policy coordinates and signed-envelope digest supplied by the authenticated daemon;
- desired member count and member-set digest, never member names or UIDs;
- prior group identity/member-set digest and final readback digest;
- monotonic receipt/start/end measurements;
- closed outcome and refusal cause;
- a receipt digest binding all of the above.

The root helper does not claim to independently validate the signed policy envelope; the exact
signed daemon peer supplies that provenance after its normal verification. The helper does enforce
strictly increasing generations. An exact retry of the same request UUID and digest returns the
stored receipt without repeating mutation; reuse with different bytes is refused. Uninstall teardown
uses a distinct closed caller/intent rule and still receives an ordinary receipt.

Every numeric bound is frozen first in the protocol repository's generated privileged-action and
managed-access limits files; it is not duplicated as a prose number here. The generated Swift
surface is `ManagedBrewAccessRuntimeLimitsV1`, with matching Go and TypeScript names. The contract
must define and every applicable consumer must enforce these exact symbols:

- `privilegedActionRequestBytes`, `privilegedActionReplyBytes`,
  `privilegedActionMaximumLiveConnections`,
  `privilegedActionHandshakeFirstRequestDeadlineSeconds`,
  `privilegedActionAttemptsPerWindow`, `privilegedActionRateWindowSeconds`,
  `privilegedActionDeadlineSeconds`, `privilegedActionReplayEntries`,
  `privilegedActionAuditEntries`, `privilegedActionAuditBytes`, and
  `privilegedActionAuditUnavailableMetricMaximum`;
- `desiredMemberRecords`, `accountShortNameUtf8Bytes`, `accountHomePathUtf8Bytes`,
  `accountShellPathUtf8Bytes`, and `classifierAccountRecords`;
- `openDirectoryReadbackRecords`, `openDirectoryAttributeValuesPerRecord`,
  `openDirectoryAttributeValueUtf8Bytes`, and `openDirectoryReadbackBytes`;
- `secureTokenAdapterOutputBytes` and `secureTokenAdapterRuntimeSeconds`;
- `groupIdentifierCandidateMinimum`, `groupIdentifierCandidateMaximum`, and
  `groupIdentifierSearchAttempts`;
- `brokerRequestBytes`, `brokerReplyBytes`, `canonicalPackageIdentityUtf8Bytes`,
  `brokerAttemptsPerPeerPerWindow`,
  `brokerAttemptsPerDevicePerWindow`, `brokerRateWindowSeconds`, `brokerPendingRequests`,
  `brokerDeadlineSeconds`, and `brokerPresentationOutputBytes`;
- `uninstallContainmentDrainSeconds`, `bootEpochDigestBytes`,
  `endpointStatusBytes`, `endpointRefusalCounters`, and `endpointReceiptHistoryEntries`.

The following table states where those generated values apply:

| Bound | Enforcement |
| --- | --- |
| encoded privileged-action request and reply bytes | XPC decode refuses over-bound data before domain construction |
| live privileged-action connections and handshake/time to first complete request | the two action listeners share one process-wide `privilegedActionMaximumLiveConnections` slot pool; excess connections are invalidated before export or request dispatch, and an accepted connection that has not completed listener handshake and delivered exactly one complete request by `privilegedActionHandshakeFirstRequestDeadlineSeconds` is invalidated and releases its slot |
| classifier scan count, account fields, desired members and short names | daemon and root helper apply the named record/value limits before retaining results |
| OpenDirectory query and readback records, attribute values and aggregate bytes | partial or over-bound account/group reads refuse; zero means exact empty, never truncated empty |
| SecureToken adapter output and runtime | fixed adapter is terminated/refused at the generated byte or runtime bound; output is never logged |
| GID candidate range and search attempts | fixed local allocation refuses when the bounded candidate search cannot prove an unused GID |
| one action in flight | a process-wide serial action gate; no parallel OpenDirectory mutation |
| attempts per monotonic rate window | every accepted, refused, replayed, and failed invocation after durable reservation consumes budget; reservation failure instead forces the exhausted recovery rule |
| action deadline | expiry returns a closed failure; broker admission remains deny-only |
| retained replay IDs and audit records/bytes | fixed-capacity root-owned store; no unbounded append or in-memory set |
| broker request/reply and canonical package-identity bytes | the whole encoded request is bounded first; the canonical identity is then independently bounded at `canonicalPackageIdentityUtf8Bytes` before normalization, copying, or admission, and exact canonical re-encoding/readback must match rather than truncate |
| per-peer and device-wide broker attempts per monotonic window | refusals consume budget; restarting a user process does not select a new bucket |
| pending broker requests and captured presentation output | `brokerPendingRequests` and `brokerPresentationOutputBytes`; an existing containment output limit remains an additional stricter bound where applicable |
| uninstall containment drain | deadline expiry leaves action state/group intact and reports uninstall drain incomplete |
| endpoint status body, refusal counts, and receipt history | generated protocol bounds in Swift, Go, and TypeScript |

The privileged action's mutation blast radius is structurally limited to one fixed local group and
at most the generated member bound. Before either action listener exports a service object it must
atomically reserve a slot from their shared process-wide live-connection pool. An excess connection
is invalidated without request decode, domain construction, audit reservation, or rate event. A
reserved slot starts the monotonic handshake/first-request timer immediately after OS admission and is released
on invalidation, interruption, or the sole reply. Idle, partial, late, and second requests never
reach action dispatch. Deterministic tests saturate the combined pool from each endpoint, prove the
next connection fails closed, advance the first-request deadline, prove slots are recovered, and
prove neither endpoint bypasses the shared cap.

The broker allows at most its generated pending capacity and the existing containment gate still
permits only one package mutation. Rate limiting never grants
authority: exhausted or unavailable rate state refuses closed. In both the root action store and the
daemon broker store, persisted monotonic timestamps are bound to a fixed OS boot-epoch digest of
exactly `bootEpochDigestBytes`. A process restart in the same boot continues the persisted buckets.
Missing, malformed, or different boot epoch resets every bucket to the conservative exhausted state
and refuses until one complete corresponding generated rate window has elapsed; it never resets to a
fresh allowance. Root-helper or daemon restart begins deny-only until its durable generation, boot
epoch, rate, and replay state is validated.

Required closed action reply outcomes are `succeeded`, `no-change`, `denied-peer-credentials`,
`denied-caller-intent`, `invalid-request`,
`unsupported-version`, `replayed`, `rate-limited`, `stale-generation`, `provenance-mismatch`,
`group-conflict`, `member-resolution-failed`, `directory-mutation-failed`, `readback-failed`,
`audit-unavailable`, `deadline-exceeded`, and `partial`. An invocation dispatched after successful
durable reservation consumes application rate budget and has a durable audit disposition.
`audit-unavailable` is the intentionally different pre-dispatch non-durable reply described above;
it consumes the volatile failure metric and forces conservative exhausted recovery, but never claims
a receipt or durable per-request disposition.

Refusal layers are deliberately distinct:

| Layer | Example | Application invocation? | Root action audit/rate budget? |
| --- | --- | --- | --- |
| OS/launchd pre-connection admission | designated code-signature requirement rejects the connecting process before the listener receives it | no | no; no application request or peer record exists to attribute |
| application peer admission | accepted signed identifier presents the wrong service UID/GID or root UID/GID | yes | yes, `denied-peer-credentials` |
| application caller/intent admission | daemon sends `absent`, or install lifecycle sends `present`, a non-uninstall trigger, or members | yes | yes, `denied-caller-intent` |
| application request/domain admission after durable reservation | malformed, over-bound, replayed, stale-generation, rate-limited, or conflicting state | yes | yes, its corresponding closed outcome |
| durable reservation unavailable | store cannot reserve the attempt before dispatch | yes | no durable per-request disposition; exact non-receipted reply, saturating volatile metric, deny-only/exhausted recovery |

The product never fabricates a durable `denied-signature` action record for an OS rejection it did
not observe.

## Human-account classification and access policy

The signed policy has three closed modes:

- `disabled`;
- `eligible-local-humans`;
- `named-local-humans`, containing bounded canonical local short names.

The daemon's bounded classifier requires all of the following from one coherent local-account read:

- a local user with a non-negative UID at or above the generated human-account floor;
- not root, `brewmdm`, an underscore-prefixed identity, or another fixed excluded service identity;
- not hidden;
- an interactive shell and an absolute local login home outside service/product state;
- SecureToken present according to one frozen, tested macOS adapter.

Query failure, partial results, ambiguous records, duplicate identity, rename during classification,
or SecureToken uncertainty is ineligible, never eligible by default. The adapter uses only a fixed
API or fixed executable without a shell, bounds output and time, and is frozen only after recording
actual macOS 27-or-later result shapes. Authentication-authority data and account database output are
not logged. SecureToken is only a human-account heuristic; it is not authorization, key custody, or
a reason to use Secure Enclave.

Named policy keys are canonical short names rather than UIDs because UIDs may be reused. Each
generation binds current short name and UID. Rename, deletion, UID reuse, loss of SecureToken, hidden
state, shell/home drift, or policy removal advances to deny-only and reconciles again.

## Group reconciliation and revocation

Enabling access is ordered:

1. verify policy and derive the next immutable access generation;
2. enumerate/classify accounts within generated bounds;
3. advance the single admission synchronization domain to deny-only for that generation and
   invalidate older queued broker requests at its generation CAS;
4. invoke `managedAccessGroupReconcileV1(present)` with complete provenance;
5. require a successful root-helper receipt and independently re-read the group projection;
6. atomically publish the owner-only daemon access record containing the generation and canonical
   name/UID pairs;
7. enable broker admission for exactly that generation.

The group and daemon record are projections of verified policy; neither can widen it. At boot the
broker starts deny-only. Corrupt, missing, over-bound, or disagreeing group/action/access state stays
deny-only. Last-known-good signed policy may govern offline only under the existing policy trust
rules.

Revocation and disablement are ordered:

1. atomically advance the single admission synchronization domain to a new deny-only generation;
2. invalidate pending requests from older generations;
3. allow only a containment operation already past its final mutation boundary to complete; no later
   operation starts;
4. invoke the root action with the reduced or empty desired set;
5. require exact group readback and root-helper receipt;
6. replace/remove the daemon access record and report terminal state.

Supplemental groups cached in an already-running shell are never sufficient authority. Every broker
request rechecks OS peer identity, current directory membership, daemon access record, verified
policy, and generation. Therefore step one revokes immediately even if OpenDirectory cleanup later
fails. Such a device reports `revocation-incomplete`; it never reports successful revocation from
deny-only admission alone.

Uninstall closes broker admission and drains the containment gate before the signed root
install-lifecycle peer requests `absent`. It removes root action/access state only after the exact
group is absent, then continues service-account removal and prefix restoration. A retry resumes the
fixed order. It never deletes an unowned or foreign group.

## User broker and package mutation boundary

The PATH launcher is the user entry point only after BMA-0046 freezes and proves the active launcher
contract. A signed, unprivileged client sends an exact typed request to the daemon's local broker
socket under the already-settled safe runtime parent. The socket's transient group-connect permission
is the only object associated with `brewmdm-access`; the group owns no persistent file or directory.
The broker still derives peer credentials from the accepted connection and treats membership only as
a coarse prefilter.

The initial user-operation set is separate from the root action enum and is also closed:

- formula install;
- formula uninstall;
- cask uninstall.

These are the operations the existing typed containment path can represent. Formula upgrade, cask
install/upgrade, tap mutation, source-changing options, external commands, arbitrary options, and
generic argv are not mapped. A supported request carries only schema, request UUID, access
generation, operation, package kind, and canonical package identity. The encoded request must first
fit `brokerRequestBytes`; its identity field must independently fit the exact UTF-8 byte bound
`canonicalPackageIdentityUtf8Bytes` before normalization, copying, lookup, or permit construction.
The canonical parser rejects invalid UTF-8, non-canonical spelling, and an over-bound identity rather
than truncating it, and exact re-encoding/readback must equal the admitted bytes. Boundary tests cover
the exact maximum, maximum plus one byte, multi-byte UTF-8 accounting, and canonical readback. The
request never carries peer identity, executable, environment, working directory, output path, or raw
command text.

For each request the broker:

1. bounds the whole encoded request, then bounds and exact-canonical-readbacks the identity field,
   and rate-limits before allocating unbounded state;
2. derives socket peer UID and resolves the current local identity;
3. requires agreement among peer, current group, owner-only access record, verified policy, and
   generation;
4. maps the request to the existing typed containment invocation;
5. acquires the existing cross-process operation gate within the generated pending/deadline bounds;
6. asks the single admission domain to bind peer UID, generation, root-action receipt digest, and
   canonical request digest into a non-constructible permit;
7. calls that same domain's non-suspending `consumeAndAdmitSpawn`, which performs final live
   access/policy recheck, permit consumption, and fixed-operation spawn admission under one
   actor/lock/CAS ownership interval;
8. returns bounded presentation output and the existing containment result.

A brokered mutation that is refused, unavailable, times out, or fails never falls through to native
Homebrew. Recognised but unsupported mutation forms are rejected. Native read-only commands continue
as the signed-in user. Other native invocations retain native permissions; the design grants no
write access that would make an unsupported standard-user mutation succeed.

### One linearizable admission/revocation domain

Final authority is owned by one `ManagedBrewAdmissionDomain`, not by independent policy, broker, and
executor checks. Its actor-isolated state and generation CAS are the sole synchronization domain for:

- deny-only generation advancement and queued-permit invalidation;
- final live policy/access/group/receipt recheck;
- permit validation and single consumption;
- fixed-operation spawn admission and recording that the operation crossed the mutation boundary.

Every revocation path calls `advanceToDenyOnly` on that domain. Every broker path calls one
non-suspending `consumeAndAdmitSpawn` operation on the same domain after acquiring the existing
containment lease. Inside that one isolated operation the domain rechecks the current generation and
authority, consumes the permit, and invokes only the fixed typed executor's synchronous spawn
admission closure before releasing actor/lock ownership. There is no `await`, callback to
caller-controlled code, or unlock between final recheck and the spawn syscall/admission result.

This freezes the race outcome. If deny-first generation advancement linearizes first, the permit is
stale and no spawn occurs. If spawn admission linearizes first, the operation is recorded as already
past the final mutation boundary and may finish while revocation then advances deny-only; no second
operation may start. A generation change cannot land in an unowned interval after the final check but
before spawn admission.

Production and deterministic concurrency tests must pause exactly after the final recheck and request
revocation before spawn. They prove one of the two allowed linearizations above and specifically
prove that a revoked permit never spawns. A test that revokes before the method starts or after the
spawn returns does not satisfy this contract.

Administrators use the same supported broker path and receive no larger managed operation set.
Their existing ability to bypass with root authority is outside the product claim. Administrator
membership is neither an eligibility signal nor a reason for revocation if the account otherwise
satisfies signed policy.

## Declarative configuration and `as-console-user`

Apple's `ServicesConfigurationFiles` declaration is available on supported macOS releases and can
replace service configuration for `com.apple.sudo`, `com.apple.bash`, and `com.apple.zsh` from a
tamper-resistant managed asset. BrewMDM never writes `/etc/sudoers`, `/etc/profile`,
`/etc/zprofile`, another shell profile, or a user dotfile, and never installs a sudo rule.

When BrewMDM's own management service has authoritative declaration status, it uses the declaration
identifier/token plus active/valid/error status. An active managed shell configuration whose
compatibility with the BrewMDM launcher is not authoritatively proven causes launcher activation to
defer and reports `managed-shell-configuration-present`; BrewMDM does not overwrite or execute the
profile. A managed sudo configuration is recorded as coexistence, not modified or used.

For a declaration installed by another management service there is no claimed local ownership API.
Filesystem heuristics do not attribute it. Unattended BrewMDM code passively reads back only its own
fixed PATH file, launcher bytes, owner, mode, and broker assets. No daemon, root helper, installer,
diagnostic, or conformance harness launches a login shell, sources a profile, or executes profile
content to detect an external declaration.

Effective shell resolution may be recorded only from an explicitly user-initiated diagnostic in the
user's already-running shell. The user invokes the fixed diagnostic; BrewMDM does not create the
shell or cause profile evaluation. The diagnostic bounds and reports only the resolved executable
classification and never uploads profile bytes or shell environment. Missing user-initiated evidence
is `unproven`, not compatible. A passively detected BrewMDM-asset disagreement or an explicit
user-reported override is unavailable/opted out and never triggers a competing write.

Homebrew's current `as-console-user` command discovers the foreground console identity and uses
`sudo -H -u` with a clean environment to run Homebrew as that user. BrewMDM does not invoke or wrap
it: it changes root into one console user, does not grant that user write access to the service-owned
prefix, depends on the sudo surface, and does not enter BrewMDM policy, broker, containment, or
result contracts. An external root-started management flow that owns its own installation may use
it; BrewMDM detects the ownership/collision and defers.

## Cross-repository protocol and status contract

No protocol revision is cut by this design task. Before source implementation, BMA-0061.01 must
freeze one immutable revision and repin both consumers with:

- signed managed-access policy modes, bounded named-user entries, and exact-object decoding;
- closed managed-access/action/broker outcomes and refusal reasons;
- privileged-action provenance and receipt fields, including action, generation, request/receipt
  digests, policy coordinates/digest, trigger, counts, before/after projection digests, and outcome;
- endpoint status carrying mode, generation, eligible/granted/refused counts, group/access readback,
  broker availability, revocation state, last receipt digest/outcome, and bounded refusal counters;
- all limit fields named in the bounds table above, generated and enforced by Swift, Go, and
  TypeScript;
- the two intent-specific action endpoint identifiers and their non-disjunctive caller contracts,
  the non-durable `audit-unavailable` reply shape, and explicit no-receipt representation;
- control-plane persistence, signed-policy production, validation, owner readback, and bounded
  receipt/refusal ingestion.

Account names, UIDs, SecureToken state, raw group records, peer process data, policy bytes, and
command arguments are never endpoint status or control-plane audit payloads. Named-user policy is
operator input and is not echoed back as runtime telemetry. Local administrator diagnostics may
show canonical names only through an explicit root-authorised diagnostic path with existing
redaction rules.

Required endpoint states include `disabled`, `reconciling`, `active`,
`classification-unavailable`, `group-conflict`, `action-refused`, `action-rate-limited`,
`projection-readback-failed`, `broker-unavailable`, `managed-shell-configuration-present`, and
`revocation-incomplete`. None is converted to zero eligible users, successful revocation, or an
empty healthy broker window.

## Future MDM imperative actions

A future MDM imperative action attaches by adding a new compile-time privileged-action enum case,
a new exact secure-coded payload type, its own caller and policy authorizer, its own generated
protocol/resource bounds, provenance fields, rate/blast-radius statement, refusal states, tests, and
a fresh independent SECURITY review. It must also receive an explicit disposition for each protocol
consumer before the revision is cut.

It never attaches by adding a command, script, path, executable, argv, environment, or generic data
field to `managedAccessGroupReconcileV1`; by reusing that case with another discriminator; or by
registering a runtime handler. The first action remains permanently limited to the fixed access-group
lifecycle. A future script-like action therefore has to define how its script identity, immutable
content, interpreter, inputs, authority, output, time, cancellation, and side effects are bounded and
reviewed; this design grants none of those capabilities.

## Implementation slices and size

| Task | Size | Outcome | Dependency |
| --- | --- | --- | --- |
| BMA-0061.01 | L | Freeze the cross-repository policy, status, provenance, refusal, and generated resource-bound contracts; implement control-plane ownership; repin both consumers | None; blocks all source work below |
| BMA-0061.02 | L | Add the two isolated intent-specific root-helper privileged-action endpoints and the only initial action; implement classifier, deny-first generation, fixed group lifecycle, root audit/replay/rate state, revocation, and uninstall teardown | BMA-0061.01 |
| BMA-0061.03 | L | Add the peer-authenticated bounded user broker and exact PATH-launcher routing into the existing containment coordinator, without unsupported-operation fallthrough | BMA-0061.02 and BMA-0046 |
| BMA-0061.04 | M | Prove grant, supported mutation, refusal, stale-shell revocation, DDM coexistence/defer, administrator posture, rate/blast bounds, reboot, and uninstall on installed macOS 27 or later | All source slices and an exact signed test package |

Every source slice uses red-first tests for its authorization and failure paths. Any change after a
SECURITY verdict invalidates that verdict. Feature activation waits for installed-host evidence; a
compiled primitive, created group, green broker test, or resource existence is not live proof.

## Sources and repository premises checked

- Apple `ServicesConfigurationFiles`, `StatusManagementDeclarations`, and declarative status-report
  documentation, retrieved 2026-08-25:
  <https://developer.apple.com/documentation/devicemanagement/servicesconfigurationfiles>,
  <https://developer.apple.com/documentation/devicemanagement/statusmanagementdeclarations>, and
  <https://developer.apple.com/documentation/devicemanagement/declarative-management>.
- Homebrew `as-console-user` implementation and manpage, retrieved 2026-08-25:
  <https://github.com/Homebrew/brew/blob/main/Library/Homebrew/cmd/as-console-user.sh> and
  <https://github.com/Homebrew/brew/blob/main/docs/Manpage.md>.
- `Launchd/uk.brewmdm.root-helper.plist`, `Sources/BrewMDMRootHelper/RootHelperMain.swift`,
  `Sources/BrewMDMRootHelper/RootHelperService.swift`, and
  `Sources/BrewMDMXPC/RootHelperXPCListener.swift`: root-only launch, exact signed-peer admission,
  and the currently separate status/signing services.
- `Sources/BrewMDMServiceLifecycle/DarwinBrewMDMServiceAccountSystem.swift` and
  `Sources/BrewMDMDaemon/BrewMDMInstallLifecycleMain.swift`: current OpenDirectory mutation is a
  root-guarded install-lifecycle operation, which is why the non-root daemon cannot own the group.
- `docs/architecture.md`, `docs/brew-command-path-shim.md`, and the containment coordinator and
  invocation gate: the service-owned prefix, non-root fixed-operation path, failure-open native
  launcher baseline, and single-operation serialization.

## Review record

The first redesign review returned `BLOCK C0/H3/M3/L0`; its six findings produced the single broker
admission domain, passive-only DDM evidence, exact caller/intent matrix, layered refusal accounting,
complete initial runtime-limit surface, and action/signing target isolation above. The next fresh
review returned `BLOCK C0/H1/M3/L0`: one action listener could not prove which signing identifier
matched, accepted idle connections were not bounded before dispatch, `audit-unavailable` falsely
implied a durable disposition, and canonical package identity lacked its own exact byte bound. The
two intent-specific endpoints, shared serial action domain/store, live-connection and handshake/
first-request bounds, non-durable audit-failure recovery, and exact identity bound above are the
correction to that verdict.

Another fresh independent SECURITY review is pending. No acceptance criterion may be checked and no
implementation task may be treated as security-approved until a reviewer returns a non-blocking
verdict against this complete corrected design and task split.
