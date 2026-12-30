---
kind: explanation
reader: contributor
---

# Architecture

This document is the canonical repository record for settled native-agent
boundaries. Delivery status and exact evidence remain in GitHub issues.

## Repository and licence boundary

`m7kni/brewmdm-macos-agent` is Apache-2.0-licensed endpoint code in a public
repository. It never vendors AGPL control-plane implementation code.

The language-neutral inventory protocol belongs to `m7kni/brewmdm-protocol`. This
package consumes the `BrewMDMProtocol` Swift product at the exact revision in
`Package.swift`. Dependency direction is one way:
the agent may consume released protocol material; the protocol never depends
on the agent. This repository owns raw Homebrew JSON normalization but does
not copy or re-export protocol schemas, canonicalisation or hashing.

The protocol repository is public. CI checks out the exact commit without a
credential and configures a job-local SwiftPM file mirror. The manifest remains
the canonical HTTPS URL and immutable revision.

## Inventory collection

The inventory collector remains library-only:

1. the process adapter runs native `/opt/homebrew/bin/brew` with exactly
   `info --json=v2 --installed` and `--version`;
2. the core treats stdout as hostile input, applies independent source bounds,
   selects the protocol fields and performs unsigned UTF-8 ordering;
3. the collector captures one timestamp after both commands succeed,
   constructs the v1 snapshot and requires protocol verification.

Native Homebrew is the only production executable authority. The adapter does
not search `PATH`, invoke a shell, inherit caller-controlled `HOMEBREW_*`
configuration, run as root or accept a configurable executable/argument list.
Output, time and child-process lifecycle are bounded. Errors contain fixed
codes rather than command output or inventory data.

An external Homebrew manager is a secondary compatibility observation only. Its
wrapper path and environment never become production authority.

## Inventory reporting transport

`BrewMDMReportingTransport` is a library-only, one-shot reporting boundary.
It receives a freshly collected Homebrew inventory snapshot, revalidates its
protocol encoding, obtains an ephemeral device session, and sends that same
bounded snapshot to the fixed inventory route. It does not schedule collection
or retain a report after the call returns.

The transport accepts only an exact HTTPS origin and posts only to fixed agent
routes. It uses an ephemeral `URLSession` with cache, cookies and URL credential
storage disabled; redirects are denied. Request and response bodies, request
and resource timeouts, retry delays, and cancellation are bounded. Credentials
remain process-memory values supplied by `BrewMDMDeviceIdentity`; they are not
persisted or exposed in diagnostics. The detailed request, receipt and retry
contract is [Reporting transport](reporting-transport.md).

The daemon publishes once at startup and reconciles out-of-band Homebrew state
at the protocol-owned inventory scan cadence. The change monitor reads only
the immediate package and version directories below fixed
`/opt/homebrew/Cellar` and `/opt/homebrew/Caskroom` roots, without following
symlinks, and hashes a canonical length-framed view bounded by the generated
inventory limits. Empty package directories and non-directory entries consume
the scan budget but are not installed state. Startup, accepted managed-operation
results and periodic scans share one signature-aware publisher: one report may
be active and only the latest distinct state may remain pending. Only the
signature derived from the exact collected snapshot is acknowledged after its
upload succeeds. A failed secondary report retries independently while the
snapshot still matches. If the same scan and upload keep disagreeing, the
daemon spaces out collections without acknowledging the scan. A change to
the scanned state bypasses that delay. The signature also covers the policy's
package catalogue, so a policy that arrives
after the first report, or changes the catalogue later, causes one new report.
This is eventual stable-state reconciliation, not an audit stream: a complete
change between scans and same-version metadata-only changes are not observed.

## Interactive enrollment transport

`BrewMDMEnrollmentTransport` consumes the existing interactive claim and
device-proof protocol as a library-only, caller-driven state machine. It binds
one signer-derived public key to the exact initiation bytes, retains the
server-minted claim/device/key identities, and exposes only a redacted pending
capability plus presentation material. Verification URIs and locator codes are
never authority.

Preapproval proof is not replay-idempotent: a post-dispatch lost response is an
explicit outcome-unknown state. Completion is one retained logical operation;
ambiguous responses replay the same signed bytes and idempotency key so an
immutable `not-reissued` response is safe success. Any first-response session
bearer is validated and returned only as a process-memory credential. The
daemon retains it in memory; if completion is replayed without a bearer, the
daemon mints a fresh session from the enrolled key. Capability copies share
linearizable state, and claim/proof material is dropped at terminal boundaries.
The exact transport and state contract is
[Enrollment transport](enrollment-transport.md).

## Signed policy trust and offline evaluation

`BrewMDMPolicy` consumes immutable protocol v1.0.0 and owns a library-only
verified-state boundary. Bootstrap requires package-scoped enrollment authority
that current runtime targets cannot construct. The sole atomic record is either
trust-only or a last-known-good policy; corrupt state is never equivalent to
absence and never permits repinning. A completed new enrolment resets trust: the
bootstrap verified against it replaces the stored root and policy, with the same
instance or another. It does not replace a damaged trust record: the Mac then
stays blocked, with no policy it can use. For an enrolled device only a signed
root transition can change the root.

Policy does not sign everything the server sets. Diagnostics settings and the
server's Homebrew configuration come with the agent update poll, over the
enrolled device's session. They keep applying while policy cannot be refreshed
or verified.

A root transition can pin epoch N+1 while retaining an N-signed policy only for
offline evaluation. From that transition onward an N-only bundle cannot update
state. The record retains the N root only as verification identity for decoding
that cached policy; it can never authorize a new bundle. Without a verified
root chain, another transition is rejected until an N+1-signed bundle replaces
the cached policy and its verification identity. Baseline and effective
revisions are independent monotonic namespaces; same-coordinate retry requires
the exact authenticated envelope bytes, including its canonical signature set,
and exact canonical payload bytes.

`DarwinAtomicPolicyTrustStore` is the mounted production store. It serializes
the one verified record under `/private/var/db/brewmdm`, validates ownership,
mode, framing and digest on read, and publishes replacements through a locked,
fsynced temporary-file rename. Corrupt or unavailable state remains fail-closed.
After policy refresh, the daemon derives an `OfflinePolicyEvaluator` context
from that verified last-known-good record. The evaluator receives only
already-resolved canonical identities; it has no fetch, clock, Homebrew
execution, package removal, UI, XPC, private-key or session authority.

A device whose control plane has no policy for it stores trust only. The
containment process then asks the control plane, and only a current "no policy
assigned" answer opens the device: formulae and casks open, nothing required or
prohibited, revision 0, bound to the stored verified trust. A missing or damaged
store, an unreachable control plane and a policy that fails verification are
not that answer and stay refused. The launch guard refuses at spawn as soon as
the store holds anything other than that same trust. Cask install stays
fail-closed on every path. A signed open default served by the control plane
would remove the reliance on the unsigned answer (macos-agent #665 AC3).

## Homebrew containment boundary

`brewmdm-containment` is the packaged local operation-boundary coordinator in the sibling
`/Library/Application Support/BrewMDM/BrewMDMContainment.app` bundle. It is deliberately
not nested in the daemon bundle, so re-signing the daemon cannot invalidate the helper.
It runs as the non-root `brewmdm` service identity. Manual invocation accepts
exactly an `install|uninstall`, `formula|cask`, and canonical Homebrew identity. Formula
install and formula/cask uninstall use fixed native commands. Cask install
fails closed before planning or mutation because Homebrew's supported `deps`
output does not preserve formula-versus-cask dependency kind. A
descriptor-confined, cross-process lock serializes the boundary. The coordinator
reads the verified atomic last-known-good policy before any network dependency,
revalidates it immediately before one fixed native Homebrew operation, and
fails closed for every other executable, argv, path, operation or package kind.
It is not a sandbox around Homebrew, macOS, or a local administrator. A denied
predicted identity prevents the supported operation from beginning; formula and
cask inputs never fall through an untyped path.

The package also installs `<prefix>.containment` as a variant-derived system
LaunchDaemon, where `<prefix>` is `uk.brewmdm` for test and `app.brewmdm` for production. It runs at load and at the protocol-owned reconciliation cadence
with zero arguments. Each scheduled run must refresh authenticated policy
before mutation, flush the durable pending-report latch, install missing
required formulae, and uninstall prohibited formulae or casks. A missing
required cask fails the whole cycle closed because cask installation remains
outside the supported boundary. Every selected remediation is revalidated
against the latest atomic policy immediately before its fixed operation. This
timer is not a remote command channel and adds no generic executable surface.

The prediction is a pre-execution decision aid, not an assertion that the
actual Homebrew closure is exact or complete. After execution, the agent
diffs the observable post-state against the captured pre-state. An unexpected
denied change is recorded as a violation event and leaves the device in sticky
non-compliance. If the required post-state cannot be obtained, containment is
instead `containment-unknown`, which is likewise sticky and fail-closed.
Immediately before a permitted mutation, the coordinator atomically reserves
one valid `containment-unknown` report in the fixed administrator-controlled
state directory. It refines that reservation after post-state classification.
If refinement or the one-shot authenticated upload fails, the valid pending
record remains, the local outcome text is preserved, and the command exits
nonzero. The record names its origin: a local or scheduled run, or a named
remote operation. A record with no origin reads as remote. No new mutation can
begin until that exact report is delivered with a strict execution-matched
`committed` or `replayed` receipt. The next scheduled run or remote recovery
delivers a local or scheduled report under the invocation gate; a remote report
is delivered only through its operation journal. A manual invocation does not
deliver and returns the retained outcome. This is a capacity-one fail-closed
latch, not a generic journal, queue, report stream, or retrying daemon.

This mechanism does not prove that a denied package can never appear. Scheduled
reconciliation removes only identities prohibited by the current policy; it
does not infer or execute generic cleanup for unexpected changes. A local administrator remains outside this enforcement
boundary. It describes the intended supported-operation behavior, not a
real-device containment result: no such checkpoint has been proven. It cannot
support a claim of complete Homebrew containment.

## Platform support

The official matrix is Apple Silicon (`arm64`) macOS 27 and later. The package
minimum is macOS 27. Unsupported architecture, root execution and an OS major
below 27 fail before Homebrew launches.

The agent has fixed launchd definitions, a dedicated non-root `brewmdm`
service account, root-only installer provenance, and descriptor-relative
ownership migration for the standard `/opt/homebrew` prefix. The daemon owns
interactive enrollment, one integrity-checked binding, and the memory-only
device session. Its P-256 private key is held only by the root helper in
System.keychain. Separate signed-peer XPC endpoints expose bounded enrollment
status to the CLI and closed device-identity read/sign operations to the exact
same-team daemon and containment identities running as `brewmdm`. The user
agent has no user-facing behavior. A fixed uninstaller stops fixed launchd services before invoking the
recorded ownership restore.

The package skeleton validates a package made from the actual local release
products, and the protected release path signs each payload and app bundle independently, signs the
installer, notarises with direct key material, staples, assesses, and emits
digest/provenance sidecars. Those scripts are structural evidence only until
the external gate produces and independently verifies the artifact;
installation, live launchd execution, service-account, Homebrew-migration,
root-helper, and macOS 27-or-later host acceptance remain separately unverified.

## Remote operations

The daemon polls the control plane for operation offers. A package operation is
policy-admitted and then runs only through the containment coordinator, which
revalidates the latest atomic policy and builds one fixed native Homebrew argv:
formula install, formula upgrade, formula uninstall, cask uninstall and cask
upgrade. A cask upgrade runs `brew upgrade --cask` (with `--greedy` only when the
operation's cask upgrade policy includes self-updating casks) and is authorised
only for an installed cask that the captured pre-state reports as outdated.
Cask install stays fail-closed on this path as on the local one.

If an upgrade start request has an unknown outcome and the agent cannot read
the current target binding, it retries recovery before polling another offer.
If the binding has changed, the agent records the pending start as invalidated
locally and does not send its failure under the changed binding. It can then
poll for another offer on a later cycle.

When a cask is outdated only with `--greedy`, the agent requires evidence that
its installed artefact changed. It can observe supported `homebrew/cask`
receipts for a single app bundle, optionally with command wrappers, or for one
or more binary artefacts. Receipts may also contain `zap` cleanup entries.
Mixed app and binary receipts and other artefact types are not supported for
this evidence. The installed receipt, version, paths and links must also pass
the observer's checks. If the agent cannot
observe them, it refuses the upgrade before accepting its start and records
`prediction-unavailable-or-ambiguous`. It also refuses to launch Homebrew if
the launch-time observation is unavailable.

The agent compares observations taken at launch and after Homebrew exits.
An unchanged artefact cannot be reported as a successful upgrade, even if
Homebrew exits successfully. If evidence is unavailable after start, the
outcome is `containment-unknown`, unless a denied unexpected change takes
precedence. The `greedy-cask-witness` unified-log event in the `containment`
category records `status` and the `pre_sha256` and `post_sha256` values;
unavailable values are `-`. An early observation refusal emits status
`unavailable`.

Before any cask upgrade the agent also checks that its account can replace the
installed app bundles that the receipt names. If it cannot, it refuses with the
same outcome before accepting the start and logs `cask-upgrade-refused` in the
`containment` category. [Which app casks can be upgraded](daemon-privacy-grants.md#which-app-casks-can-be-upgraded)
says what the Mac needs.

Read-only commands are a separate non-mutating capability with their own
journal, run in the daemon's non-root context and never reach the mutation
worker. The signed companion may submit self-service catalogue requests only to
the daemon over its existing status XPC channel. The daemon checks the request
and submits it using its own device session. The control plane decides the outcome;
the companion executes nothing.

## Explicitly absent

There is no general report queue or audit stream, graphical enrollment UI, claim/session
persistence, tenant authority,
generic command executor, cask install (it fails closed), update channel,
release tag, distributed binary,
public release, or verified installed-host behavior. The
current CLI and its root-helper service are status-only; the root helper's
separate device-identity service is custody/signing-only and accepts no command,
path, algorithm, key-selection or Homebrew input; package
installation and removal are fixed installer operations rather than a general
command surface. Apple MDM/DDM remains a separate future bounded context and
protocol namespace.
