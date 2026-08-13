# Custom-attribute script execution

## Status and boundary

This is the frozen design for macos-agent#56. It is a deliberately separate
authority path from custom-attribute definitions and values. The existing
custom-attribute channel remains data only: names are presentation metadata and
values do not select a path, process, policy, trust decision, admission
decision, or authorisation decision.

An executable script is authority-bearing. It therefore arrives only in a new,
signed script-authority document; it is never embedded in, inferred from, or
interpreted by the existing unsigned definitions document. The current protocol
has neither that envelope nor the result/provenance record, so this design
requires a protocol revision and stops here. No implementation is authorised
until that revision is cut and both consumers pin it.

## Non-negotiable properties

- Execution is a child of the existing daemon under its existing non-root
  service account. It does not contact the root helper, XPC, an installer, a
  containment executor, or a new service.
- The child gets no inherited credential, session, policy, enrollment, or
  device-key material. Its standard input, standard output, and standard error
  are the only deliberately inherited descriptors; every other descriptor is
  close-on-exec.
- Network denial is structural. Script prose, a convention, an environment
  variable, a wrapper function, or a scan for network commands is not an
  enforcement mechanism. If the platform child-sandbox gate cannot be created
  and verified, the script does not run.
- A script is accepted only when its signature, purpose, device binding,
  temporal validity, revision, content digest, and revocation state all hold.
  Any unavailable or corrupt evidence is a refusal, not a cached permit.
- A script's emitted value remains attribute data after parsing. It may not
  become an identifier, path, command, URL, policy input, admission input,
  authorisation input, or source of later execution.
- The daemon reports a durable terminal result. Delivery may retry exact stored
  bytes; it never re-runs a script merely because a result receipt is absent.

## Signed script authority

The protocol batch adds a `custom-attribute-script-authority/v1` envelope and
an explicit `custom-attribute-script-result/v1` record. They are distinct from
both `custom-attribute-definitions/v1` and `custom-attribute-values/v1`;
neither existing record gains executable fields.

The authority envelope has a canonical, domain-separated signed payload. At a
minimum it contains:

- schema and protocol identity, signing purpose, signing-key identifier and
  signature algorithm;
- the bound enrolled device identity, a stable script identifier, the target
  custom-attribute definition identifier, an execution identifier, and a
  strictly increasing script revision;
- issue time, not-before time, absolute expiry, and a source-content digest;
- the script bytes, fixed interpreter identity, fixed sandbox-profile version,
  and closed result value type; and
- the complete execution policy: schedule eligibility, environment profile,
  filesystem profile, runtime/output limit references, and the signed
  revocation generation observed by the issuer.

The control plane owns a dedicated script-authority signing key. Its public
verification material and key epoch are delivered only through the existing
signed policy trust lineage; the enrolled device signing key proves endpoint
reports and is never a server-script authority. The endpoint accepts only the
new dedicated purpose, current key epoch, and exact canonical bytes. A release
or policy-signing key cannot silently substitute for this purpose, and the root
helper neither verifies nor signs script authority.

The endpoint stores, atomically and before a launch is possible, the accepted
authority bytes/digest, key epoch, script revision, revocation generation,
execution identifier, and a terminal-result slot. A duplicate delivery is
accepted only if all immutable bytes are equal. An unequal reuse of an
execution identifier, script identifier/revision pair, or signed digest is a
conflict and does not execute.

## Replay, replacement, and revocation

The durable state is keyed by `(scriptId, definitionId)` and has a monotonic
revision and revocation generation. A later document can do exactly one of the
following:

1. replace the source with a strictly greater revision;
2. revoke the current script with a strictly greater revision and no source;
   or
3. advance the signing-key epoch through the signed policy lineage.

The endpoint refuses a lower revision, an expired document, a same-revision
different digest, a stale revocation generation, an unknown key epoch, or a
document for another enrolled device. A revocation is durable before the next
selection decision. It cancels a pending, not-yet-launched execution and
prevents every later launch of that authority. A process already launched is
not declared retrospectively unauthorised; its short bounded execution is
terminated at its normal deadline and its result reports the authority snapshot
that was admitted. A new run after revocation needs a fresh, higher-revision
authority.

The server, not the endpoint, schedules collection. Each signed execution
identifier authorises at most one attempt. A successor schedule has a distinct
execution identifier even when its script revision is unchanged. This prevents
an offline endpoint from inventing runs or deciding a retry cadence. A refusal,
timeout, sandbox failure, output violation, or launch failure is terminal for
that execution identifier. Only receipt delivery retries, and it replays the
exact already-durable result.

## Child execution boundary

The daemon writes no script file. It verifies the script bytes and digest in
memory, then supplies those bytes on a pipe to one fixed system shell in
non-interactive standard-input mode. The authority document cannot choose an
interpreter, argv, executable path, working directory, profile text, profile
file, or environment variable.

The child starts in a newly created empty per-execution temporary directory.
The directory is owned by the daemon account, is not reused, and is removed
only after the result is durable. Its exact environment is an allowlist:

- `PATH` contains only fixed system command directories;
- `HOME`, `TMPDIR`, and the working directory point at the per-execution
  directory;
- locale and terminal values are fixed; and
- no other environment variable is present.

The runner is a new bundled executable with the App Sandbox entitlement and no
network client/server entitlement. It is started directly by the daemon as a
child; it has no launchd registration, XPC interface, or Mach service. Its
static entitlements and code-owned profile are versioned with the runner and
are not composed from script, definition, server, or device data. They start
deny-by-default and permit only the fixed shell/runtime read set, the script's
private temporary directory, standard descriptors, and the process operations
needed for that fixed shell. They deny network operations, interprocess service
lookup, arbitrary process signalling, writes outside the private directory,
execution from writable locations, and reads outside the explicit runtime and
approved read-only system locations. Every descendant must inherit the
restriction.

The deprecated `sandbox_init` API and `sandbox-exec` utility are explicitly
forbidden implementation choices. The current macOS SDK marks both deprecated,
and marks the legacy profiles unusable when building against SDK 27 or later.
The implementation must instead prove the entitled runner's effective policy:
a script attempting a socket connection and a descendant attempting the same
connection must be denied by the kernel-enforced sandbox, not merely absent
from `PATH`. If the runner cannot start with the required entitlement, cannot
execute the fixed shell under that entitlement, or cannot prove the two denials
on a supported operating-system version, it records `sandbox-unavailable` and
launches nothing. It may not replace this with an unsandboxed fallback or a
best-effort network check.

## Bounds, output, and lifecycle

The protocol revision owns every numeric bound in a new
`custom-attribute-script-limits.v1.json`; neither consumer may choose a local
alternative. It defines at least source bytes, concurrent executions, runtime,
termination grace, standard-output bytes, standard-error bytes, result-value
bytes, retained authority records, retained terminal results, and receipt retry
delay/count. This design deliberately fixes the bounding dimensions without
duplicating numbers outside that limits file.

The runner reads both output pipes continuously with bounded accumulators. On
a runtime or output limit it terminates the entire process group, permits only
the protocol-bounded grace, then kills and reaps it. A child is not considered
finished until every pipe is closed and the direct child is reaped. The runner
does not use a detached process, a shell job outside its process group, or a
timeout that leaves descendants running.

Standard output is the sole candidate attribute value. It must be complete,
untruncated, valid UTF-8, and parse exactly as the signed closed value type;
otherwise the value is `null` with a closed failure disposition. Standard error
is diagnostic-only and never contributes to a value. Raw script source,
arguments, environment, stdout, and stderr are never put in endpoint logs,
the existing values record, or result transport. The result records bounded
metadata only: source digest, authority digest, execution identifier, script
revision, key epoch, revocation generation, sandbox-profile version, start and
finish timestamps, closed terminal disposition, exit/termination class,
per-stream byte counts and truncation flags, parsed value-or-null, and optional
one-way output digests.

The terminal result is journaled atomically before reporting. The report is
signed by the endpoint's existing device-identity key under a new dedicated
reporting purpose and is authenticated on the existing reporting origin. The
control plane binds device and tenant from that authenticated session, rejects
unequal replay, preserves the authority/result provenance, and returns a
strict execution-matched committed-or-replayed receipt. No raw output is
retained server-side by this feature.

## Required protocol cut and implementation sequence

The protocol revision must freeze, in one batch:

1. signed authority and revocation envelope shapes, canonical bytes, signing
   purpose, script-signing trust lineage, device binding, expiry and key epoch;
2. execution/replacement/revocation state semantics and exact result-receipt
   replay/conflict rules;
3. the script/result closed vocabularies, provenance fields, and the complete
   `custom-attribute-script-limits.v1.json` source of numeric bounds;
4. the endpoint result-signing purpose and authenticated route/receipt;
5. generated Go, Swift, and TypeScript bindings; and
6. valid and invalid vectors for wrong purpose/key/device, altered source,
   stale/expired/revoked authority, unequal replay, output/type failure, and
   provenance mismatch.

Only after that immutable revision is available may a follow-up implementation
add the non-root runner, durable authority/result journal, profile gate,
reporting adapter, and control-plane custody/receipt path. Required tests begin
with negative authority and sandbox cases: no signature, wrong key/purpose,
altered bytes, stale revision, revocation before launch, unavailable sandbox,
network attempt, descendant network attempt, inherited-secret probe, timeout,
output overflow, and receipt retry without re-execution.

## Disposition

| Finding | Disposition |
| --- | --- |
| New privilege path | no — execution is a sandboxed child of the daemon's current non-root account; the root helper remains signing-only and is not called |
| Protocol change | yes — authority, signer lineage, key/revision/revocation semantics, limits, result provenance, signatures, route, and receipt replay are shared contracts |
| New Mach service | no — collection and reporting use the daemon and existing authenticated reporting origin; no local RPC service is added |
| Stopping branch | stop at design — protocol is fenced in this wave; cut the shared contract before any implementation |

### Existing anchors

- `protocol/schema/custom-attributes.v1.schema.json` defines only definitions
  and values, and admits no executable, signature, provenance, or revocation
  field.
- `Sources/BrewMDMReportingTransport/CustomAttributeReportClient.swift`
  deliberately converts every delivered definition to inert `null` and never
  evaluates a name.
- `Tests/BrewMDMReportingTransportTests/CustomAttributeDataOnlyValuesTests.swift`
  pins that data-only treatment with command-looking definition metadata.
- `Sources/BrewMDMXPC/RootHelperXPC.swift` exposes only the root-helper status
  operation; it supplies no process-execution authority.
