# BrewMDM macOS Agent

This private repository contains unreleased Apache-2.0-licensed development
code for the native BrewMDM endpoint on Apple Silicon Macs. It is not yet a
usable managed endpoint or distributed product.

The current foundation contains eight Swift library targets:

- `BrewMDMInventoryCore` validates and projects hostile
  `brew info --json=v2 --installed` output;
- `BrewMDMInventoryCollector` constructs and verifies deterministic protocol
  snapshots;
- `BrewMDMMacOSProcess` runs the two fixed read-only Homebrew commands through
  a bounded native process adapter;
- `BrewMDMDeviceIdentity` owns uniform root-helper/System-keychain P-256 key custody,
  protocol proof construction and redacted process-memory credentials.
- `BrewMDMReportingTransport` acquires an ephemeral device session and reports
  a verified Homebrew snapshot through a bounded HTTPS transport.
- `BrewMDMEnrollmentTransport` drives the existing owner-approved interactive
  device claim flow through a redacted in-memory capability.
- `BrewMDMPolicy` verifies enrollment-bound policy trust, atomically retains
  one trust/last-known-good record, rejects rollback or equivocation, and
  evaluates already-resolved package identities offline.
- `BrewMDMXPC` defines the closed, typed, signing-bound status protocols for
  the daemon/CLI and the separate root helper.

Wave 1 now adds fixed installation scaffolding: a dedicated non-root service
account, descriptor-relative migration of the one Homebrew prefix, root-only
installer provenance, launchd definitions, a non-root daemon that owns
interactive enrollment and its memory-only session, a separate typed-XPC CLI
status boundary, and a root helper whose distinct device-identity service is
custody/signing-only. Its staged package includes a
fixed uninstaller which stops those services before restoring the recorded
ownership state. The package skeleton builds the six real release products,
uses ad-hoc signatures only for structural verification, and inspects the
expanded component payload.

The repository now contains the Developer ID signing and direct-key
notarisation pipeline, but its final artifact and installed-host evidence must
still be produced by the release gate. Inventory reporting still has no cadence
or durable queue; containment reporting has one fixed capacity-one pending
record rather than a journal or stream. Enrollment has no
graphical UI or crash-resumable claim state; and there is no update channel or
released artifact. The daemon mounts an atomic on-disk policy-trust store and
derives an offline evaluator context from its verified last-known-good record,
and the package mounts the typed local install/uninstall-only
`brewmdm-containment` executor plus a protocol-cadenced LaunchDaemon. Scheduled
runs refresh authenticated policy, flush the pending-report latch, install
missing required formulae, and uninstall prohibited formulae or casks; cask
installation and every generic command surface remain fail-closed. Offline enforcement may complete a permitted
mutation, retain its report, and exit nonzero until the next invocation obtains
a strict committed/replayed receipt. No real-device containment checkpoint has
been proven. See [reporting transport](docs/reporting-transport.md),
[enrollment transport](docs/enrollment-transport.md), and
[device identity custody](docs/device-identity.md). Agent self-update is
pull-only on a fixed clock, with the trust decision made on the endpoint against
compiled-in roots — see [how an endpoint updates itself](docs/endpoint-update.md).
When an endpoint misbehaves,
read [reading an endpoint](docs/endpoint-diagnostics.md) before inspecting it:
the two obvious checks — a package receipt for the build variant, and `log show`
for what happened — both report something other than what they appear to.

## Supported development matrix

The official runtime target is Apple Silicon (`arm64`) on macOS 26 and 27.
GitHub CI exercises macOS 26. Native macOS 26 and 27 machines provide the
release-independent host evidence required by the implementation issue.

Native Homebrew at `/opt/homebrew/bin/brew` is the only production executable
authority. Workbrew may be observed in isolated compatibility checks, but is
not currently an officially supported or selectable runtime.

## Development

Requirements:

- macOS 26 or 27 on Apple Silicon;
- Swift 6.1 or newer;
- `just` 1.58.0 (`brew install just`);
- Git.

Run the complete local gate:

```bash
just check
```

The package consumes
[`m7kni/brewmdm-protocol`](https://github.com/m7kni/brewmdm-protocol) at exact commit
`16a4bfbc0e54d8081932a259bc69affa76dd8bc7`. Tags, branches and semantic
version ranges are not dependency authority. While both repositories remain
private, developers need read access to `m7kni/brewmdm-protocol`; CI uses a
repository-scoped read-only deploy key and an exact local SwiftPM mirror.

## Licence

Copyright 2026 BrewMDM contributors. Licensed under Apache-2.0; see
[LICENSE](LICENSE) and [NOTICE](NOTICE).
