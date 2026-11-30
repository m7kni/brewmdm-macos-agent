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
  daemon over a local connection that checks the peer's code signature.

[Package.swift](Package.swift) defines the Swift targets. The inventory parser
comes from the shared agent-core package.

## Principles

- Native Homebrew at `/opt/homebrew/bin/brew` is the only production
  executable authority; an external Homebrew manager may be observed but never
  becomes authority.
- The device key is held in the System keychain behind the root helper; no
  other process holds private key material.
- The agent polls for updates and decides trust on the endpoint against
  compiled-in roots. See [how an endpoint updates itself](docs/endpoint-update.md).
- Everything crossing a trust boundary is bounded and fails closed. See
  [reporting transport](docs/reporting-transport.md),
  [enrollment transport](docs/enrollment-transport.md) and
  [device identity custody](docs/device-identity.md).

## Setup and support

See [setup](docs/setup.md) for the runtime requirements and enrolment flow, and
[diagnostics](docs/endpoint-diagnostics.md) for local status and support export.
The [macOS agent documentation](docs/index.md) explains the source contracts.
It is not evidence of a distributed package or a live installation.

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

[Package.swift](Package.swift) declares the protocol and agent-core
requirements; [Package.resolved](Package.resolved) records the exact revisions
SwiftPM resolves. Developers need read access to the pinned dependencies.

## Licence

Copyright 2026 BrewMDM contributors. Licensed under Apache-2.0; see
[LICENSE](LICENSE) and [NOTICE](NOTICE).
