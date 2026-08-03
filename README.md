# BrewMDM macOS Agent

This private repository contains unreleased Apache-2.0-licensed development
code for the native BrewMDM endpoint on Apple Silicon Macs. It is not yet a
usable agent or a distributed product.

The current foundation contains seven Swift library targets:

- `BrewMDMInventoryCore` validates and projects hostile
  `brew info --json=v2 --installed` output;
- `BrewMDMInventoryCollector` constructs and verifies deterministic protocol
  snapshots;
- `BrewMDMMacOSProcess` runs the two fixed read-only Homebrew commands through
  a bounded native process adapter;
- `BrewMDMDeviceIdentity` owns Secure Enclave-preferred P-256 key custody,
  protocol proof construction, crash-safe staged lifecycle keys and redacted
  process-memory credentials.
- `BrewMDMReportingTransport` acquires an ephemeral device session and reports
  a verified Homebrew snapshot through a bounded HTTPS transport.
- `BrewMDMEnrollmentTransport` drives the existing owner-approved interactive
  device claim flow through a redacted in-memory capability.
- `BrewMDMPolicy` verifies enrollment-bound policy trust, atomically retains
  one trust/last-known-good record, rejects rollback or equivocation, and
  evaluates already-resolved package identities offline.

The reporting transport has no daemon, installer, launchd item, durable queue,
reporting cadence, enrollment persistence or UI, generic credential persistence, XPC helper,
privileged operation, package mutation, signing, notarisation, update channel
or release artifact. Policy persistence currently has only an in-memory
conformance store; a production file adapter waits for a deployed service
identity and installer-owned state directory. See [reporting transport](docs/reporting-transport.md),
[enrollment transport](docs/enrollment-transport.md), and
[device identity custody](docs/device-identity.md).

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
- Git.

Run the complete local gate:

```bash
Scripts/check.sh
```

The package consumes
[`brewmdm/protocol`](https://github.com/brewmdm/protocol) at exact commit
`2de877d63d181319781532299f51084d3b33323e`. Tags, branches and semantic
version ranges are not dependency authority. While both repositories remain
private, developers need read access to `brewmdm/protocol`; CI uses a
repository-scoped read-only deploy key and an exact local SwiftPM mirror.

## Licence

Copyright 2026 BrewMDM contributors. Licensed under Apache-2.0; see
[LICENSE](LICENSE) and [NOTICE](NOTICE).
