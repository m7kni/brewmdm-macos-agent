# BrewMDM macOS agent

This site is the as-built reference for the BrewMDM macOS endpoint package. It
describes the Swift sources, packaged executables, local files, transport
boundaries, and durable failure behavior that are part of the current macOS
product.

The package is macOS-only: the supported source boundary is Apple Silicon
macOS 27 and later. Platform proposals and repository-only working material are
kept out of this published child site.

## Start here

- [Architecture](architecture.md) maps the daemon, libraries, executables,
  policy evaluator, containment coordinator, and privilege boundaries.
- [Device identity](device-identity.md) explains root-helper key custody and
  the process-memory boundary for claims and sessions.
- [Reading an endpoint](endpoint-diagnostics.md) gives the safe path for
  inspecting persisted logs and update refusals.
- [Daemon privacy grants](daemon-privacy-grants.md) documents the exact PPPC
  profiles, device-fact probes, and bounded profile inventory snapshot.
- [Command Line Tools](command-line-tools.md) says how the agent detects Apple's
  Command Line Tools and why it does not install them.

## Implemented source

The package contains these runtime layers:

- `BrewMDMDaemon` owns enrollment binding, policy convergence, inventory
  reconciliation, reporting, endpoint updates, local
  status, and endpoint-log streaming.
- launchd owns containment scheduling through the containment daemon's
  `StartInterval`; `BrewMDMContainmentExecutor` is the scheduled one-shot
  entry point.
- `BrewMDMContainmentExecutor` is a separate one-shot operation entry point.
  It runs the fixed, non-root Homebrew operation boundary and reports through
  the bounded endpoint-log recorder.
- `BrewMDMRootHelper` owns the system-keychain device key and restricted
  signing/status services. It is not a command runner or a Homebrew executor.
- `BrewMDMApp`, `BrewMDMCLI`, and `BrewMDMUserAgent` expose read-only local
  status or presentation surfaces; they do not create a second authority path.
- Library targets split inventory collection, native macOS process execution,
  device identity, enrollment, reporting, policy evaluation, XPC contracts,
  endpoint updates, endpoint logging, service lifecycle, and Homebrew
  ownership migration.

The package consumes the shared protocol and agent-core products at the exact
revisions declared by `Package.swift`. Generated schemas and cross-service
authorization remain owned by those dependencies; this repository owns the
macOS adapters and their local safety checks.

## Durable contracts

Use the navigation to follow a contract by concern:

- Identity and enrollment are caller-driven, proof-bound, in-memory where
  secrets are involved, and fail closed on ambiguous authority transitions.
- Inventory reporting sends one verified snapshot through a bounded ephemeral
  transport and accepts only strict committed or replayed receipts.
- Containment executes only fixed policy-approved operations as the non-root
  service identity. The [command observation](brew-command-path-shim.md) path
  preserves native Homebrew behavior when observation is unavailable.
- Updates are pull-based. The non-root daemon verifies, downloads, assesses,
  and stages; a separate root apply job revalidates and installs the staged
  package.
- The endpoint-log implementation uses closed fields, bounded durable storage,
  device-key signing, strict receipts, and explicit loss accounting.
  [Bounded endpoint-log loss](containment-endpoint-log-bounded-loss.md) covers
  the containment result deadline and its pre-admission cases.
- The [status companion](gui-status-companion.md) is read-only, and the
  [release runbook](release-runbook.md) is limited to the shipped reset path.

These pages describe source contracts and operator-facing behavior. A source
check or package check does not by itself prove a signed package, a live
launchd installation, or a particular endpoint state; those are separate
verification boundaries.
