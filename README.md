# BrewMDM macOS Agent

This private repository contains unreleased Apache-2.0-licensed development
code for the native BrewMDM endpoint on Apple Silicon Macs. It is not yet a
distributed product.

## What it is

The endpoint is a set of cooperating processes with separated authority:

- a non-root daemon that enrols the device, holds its session in memory,
  collects Homebrew inventory, applies signed policy and reports results;
- a containment executor that runs the bounded Homebrew operations policy
  admits, as the non-root service account;
- a root helper that signs and does nothing else, and a root apply and install
  lifecycle for the installer, uninstaller and self-update;
- a command-line status tool and a signed companion app, both reaching the
  daemon over typed, code-signature-pinned XPC.

### Swift package targets

[Package.swift](Package.swift) is the source of truth for these targets. This
list excludes tests and the development-only conformance probe.

- **Packaged executables:** `BrewMDMDaemonExecutable`,
  `BrewMDMContainmentExecutor`, `BrewMDMUserAgent`,
  `BrewMDMInstallLifecycleExecutable`, `BrewMDMCommandObserver`,
  `BrewMDMEndpointApply`, `BrewMDMRootHelper`, `BrewMDMCLI` and `BrewMDMApp`.
- **Libraries linked into the agent:** `BrewMDMDaemon`, `BrewMDMLogging`,
  `BrewMDMDiagnostics`, `BrewMDMInventoryCollector`, `BrewMDMMacOSProcess`,
  `BrewMDMDeviceIdentity`, `BrewMDMEndpointLogStreaming`,
  `BrewMDMReportingTransport`, `BrewMDMEnrollmentTransport`, `BrewMDMPolicy`,
  `BrewMDMEndpointUpdate`, `BrewMDMServiceLifecycle`,
  `BrewMDMHomebrewOwnership` and `BrewMDMXPC`.

The inventory parser itself comes from the shared agent-core package.

## Principles

- Native Homebrew at `/opt/homebrew/bin/brew` is the only production
  executable authority; an external Homebrew manager may be observed but never
  becomes authority.
- The device key is held in the System keychain behind the root helper; no
  other process holds private key material.
- The agent updates itself on a fixed pull clock, deciding trust on the
  endpoint against compiled-in roots. See
  [how an endpoint updates itself](docs/endpoint-update.md).
- Everything crossing a trust boundary is bounded and fails closed. See
  [reporting transport](docs/reporting-transport.md),
  [enrollment transport](docs/enrollment-transport.md) and
  [device identity custody](docs/device-identity.md).
- No real-device acceptance evidence is claimed beyond what the release ledger
  in [docs/endpoint-update-release.md](docs/endpoint-update-release.md) records.

When an endpoint misbehaves, read
[reading an endpoint](docs/endpoint-diagnostics.md) before inspecting it: the
two obvious checks, a package receipt for the build variant and `log show` for
what happened, both report something other than what they appear to.

## Supported development matrix

The official runtime target is Apple Silicon (`arm64`) on macOS 27 or later.
GitHub CI and the restricted package workflow assert a macOS 27 floor before they
build or test the product.

## Development

Requirements:

- macOS 27 or later on Apple Silicon;
- Swift 6.1 or newer;
- `just` 1.58.0 (`brew install just`);
- Git.

Run the complete local gate:

```bash
just check
```

The package consumes
[`m7kni/brewmdm-protocol`](https://github.com/m7kni/brewmdm-protocol) at the
exact revision pinned in `Package.swift`. Tags, branches and semantic version
ranges are not dependency authority. While both repositories remain
private, developers need read access to `m7kni/brewmdm-protocol`; CI uses a
repository-scoped read-only deploy key and an exact local SwiftPM mirror.

## Licence

Copyright 2026 BrewMDM contributors. Licensed under Apache-2.0; see
[LICENSE](LICENSE) and [NOTICE](NOTICE).
