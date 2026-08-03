# Architecture

This document is the canonical repository record for settled native-agent
boundaries. Delivery status and exact evidence remain in GitHub issues.

## Repository and licence boundary

`brewmdm/macos-agent` is Apache-2.0-licensed endpoint code. The repository
remains private until a separately approved project-wide public-release gate.
It never vendors AGPL control-plane implementation code.

The language-neutral inventory protocol belongs to `brewmdm/protocol`. This
package consumes the `BrewMDMProtocol` Swift product at exact commit
`2de877d63d181319781532299f51084d3b33323e`. Dependency direction is one way:
the agent may consume released protocol material; the protocol never depends
on the agent. This repository owns raw Homebrew JSON normalization but does
not copy or re-export protocol schemas, canonicalisation or hashing.

While the project remains private, CI authenticates to the protocol repository
with a repository-scoped read-only deploy key, checks out the exact commit and
configures a job-local SwiftPM file mirror. The manifest remains the canonical
HTTPS URL and immutable revision. The credential is never a package input,
source value or artifact, and this temporary access path disappears when the
protocol repository reaches its separately approved public-release gate.

## Inventory collection

The first slice is library-only:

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

Workbrew is a secondary compatibility observation only. Its wrapper path and
environment never become production authority in this slice.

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
bearer is validated and discarded. Capability copies share linearizable state,
and secret/proof material is dropped at terminal boundaries. The exact
transport and state contract is [Enrollment transport](enrollment-transport.md).

## Signed policy trust and offline evaluation

`BrewMDMPolicy` consumes immutable protocol v0.4 and owns a library-only
verified-state boundary. Bootstrap requires package-scoped enrollment authority
that current runtime targets cannot construct. The sole atomic record is either
trust-only or a last-known-good policy; corrupt state is never equivalent to
absence and never permits repinning.

A root transition can pin epoch N+1 while retaining an N-signed policy only for
offline evaluation. From that transition onward an N-only bundle cannot update
state. The record retains the N root only as verification identity for decoding
that cached policy; it can never authorize a new bundle. Without a verified
root chain, another transition is rejected until an N+1-signed bundle replaces
the cached policy and its verification identity. Baseline and effective
revisions are independent monotonic namespaces; same-coordinate retry requires
the exact authenticated envelope bytes, including its canonical signature set,
and exact canonical payload bytes.

The included store is an in-memory concurrency/conformance implementation. A
production file store is deferred until a daemon/install child can establish a
fixed administrator-owned directory, service identity, traversal and symlink
denial, atomic replacement and durability rules. This library has no fetch,
clock, Homebrew execution, package removal, UI, XPC, private-key or session
authority. Its evaluator receives already-resolved canonical identities only.

## Platform support

The official matrix is Apple Silicon (`arm64`) macOS 26 and 27. The package
minimum is macOS 26. Unsupported architecture, root execution and an OS major
outside 26-27 fail before Homebrew launches.

The future deployed service runs as a dedicated non-root account in the
standard `/opt/homebrew` prefix. This slice does not provision that account or
install anything.

## Explicitly absent

There is no CLI, daemon, launchd item, installer, durable report queue,
reporting cadence, enrollment UI or persistence, tenant authority, XPC/helper, package mutation,
signing, notarisation, update channel, release tag or binary distribution.
Apple MDM/DDM remains a separate future bounded context and protocol namespace.
