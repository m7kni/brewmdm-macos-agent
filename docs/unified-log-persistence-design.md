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
