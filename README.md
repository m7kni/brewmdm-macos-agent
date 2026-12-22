# BrewMDM macOS agent - manage Homebrew on a fleet of Macs

[![CI](https://github.com/m7kni/brewmdm-macos-agent/actions/workflows/ci.yml/badge.svg)](https://github.com/m7kni/brewmdm-macos-agent/actions/workflows/ci.yml)
[![Licence: Apache-2.0](https://img.shields.io/badge/licence-Apache--2.0-003f40)](LICENSE)
[![Swift 6.2](https://img.shields.io/badge/Swift-6.2-003f40)](Package.swift)
[![Platform: Apple Silicon macOS 27+](https://img.shields.io/badge/macOS-27%2B%20Apple%20Silicon-003f40)](#supported-development-matrix)
[![Website: brewmdm.app](https://img.shields.io/badge/site-brewmdm.app-003f40)](https://brewmdm.app)

Native Swift device agent for [BrewMDM](https://brewmdm.app), the open-source, self-hosted MDM for Mac, iPhone and iPad. It runs on Apple Silicon Macs beside Apple device management. It collects Homebrew inventory, enforces signed policy through a non-root containment boundary and reports compliance state to a self-hosted BrewMDM control plane.

> **Pre-release development code:** This repository holds unreleased Apache-2.0-licensed source code. BrewMDM is not yet a distributed product - there is no published installer package, release download or `brew install` distribution.

## Process architecture

The agent splits authority across cooperating processes so no single binary holds both signing keys and Homebrew execution rights:

![BrewMDM macOS agent process architecture. The non-root daemon, brewmdmd, exchanges enrolment, inventory, policy and offers with the control plane over HTTPS. It runs Homebrew to read inventory and to carry out policy-admitted remote operations. It starts the non-root brewmdm-containment process for local Homebrew requests, and that process can ask the daemon to refresh policy. Containment also runs on a schedule. It runs its own bounded Homebrew commands, and exchanges policy and containment reports with the control plane. Both processes ask brewmdm-root-helper to sign over signed-peer XPC. The root helper only signs, and it alone is linked to the P-256 device key in the System keychain. The command-line tool and the app send status, catalogue and local Homebrew requests to the daemon over signed-peer XPC. The root lifecycle installs, uninstalls and updates the daemon.](docs/assets/diagrams/process-architecture.svg)

| Process | Privilege context | Responsibility |
| --- | --- | --- |
| `brewmdmd` | Non-root (`brewmdm`) | Enrols the device, holds its session in memory, collects Homebrew inventory, evaluates signed policy, runs policy-admitted remote Homebrew operations through its containment coordinator (including upgrades of outdated casks) and read-only commands, and reports results. |
| `brewmdm-containment` | Non-root (`brewmdm`) | Executes bounded, policy-admitted Homebrew operations for local requests and scheduled runs (formula install, upgrade and uninstall, and cask uninstall). |
| `brewmdm-root-helper` | Root | Holds the device key in `System.keychain` and signs over signed-peer XPC. Performs no command execution and no Homebrew mutation. |
| Apply and install lifecycle | Root | Runs installer, uninstaller and self-update application against compiled-in trust roots. |
| `brewmdm-cli` and `BrewMDM` app | Local user | Read local device status over signed-peer XPC; the companion can forward self-service catalogue requests to the daemon and executes nothing itself. |

[Package.swift](Package.swift) defines the Swift targets. The inventory parser comes from the shared `brewmdm-agent-core` package and wire contracts come from `brewmdm-protocol`.

## Security principles

- Native Homebrew at `/opt/homebrew/bin/brew` is the only production executable authority; an external Homebrew manager may be observed but never becomes authority.
- The P-256 device key stays in `System.keychain` behind `brewmdm-root-helper`; no other process holds private key material.
- The agent polls for updates and verifies trust locally against compiled-in roots. See [how updates work](docs/endpoint-update.md).
- Everything crossing a trust boundary is bounded and fails closed. See [reporting transport](docs/reporting-transport.md), [enrolment transport](docs/enrollment-transport.md) and [device identity custody](docs/device-identity.md).

## Explicit boundaries

- **Not a general command runner:** there is no generic shell executor or arbitrary `brew` wrapper.
- **Fail-closed cask installation:** cask installs fail closed before planning or mutation; only policy-admitted upgrades of already-installed outdated casks run through containment.
- **Not a host sandbox:** containment bounds supported agent operations and does not sandbox Homebrew itself or a local administrator.
- **Source contract, not release proof:** repository checks and documentation describe what the source implements, not a distributed package or verified host installation.

## Documentation

| Topic | Guide |
| --- | --- |
| Documentation overview | [macOS agent documentation](docs/index.md) |
| Runtime requirements and enrolment | [Setup](docs/setup.md) and [Network requirements](docs/network-requirements.md) |
| Local status and support export | [Diagnostics](docs/endpoint-diagnostics.md) and [Status companion](docs/gui-status-companion.md) |
| Component and trust boundaries | [Architecture](docs/architecture.md) and [Device identity](docs/device-identity.md) |
| Transport and update contracts | [Enrolment transport](docs/enrollment-transport.md), [Reporting transport](docs/reporting-transport.md) and [Updates](docs/endpoint-update.md) |

## Supported development matrix

The official runtime target is Apple Silicon (`arm64`) on macOS 27 or later. GitHub CI and the restricted package workflow assert a macOS 27 floor before building or testing the product.

## Development

Requirements:

- macOS 27 or later on Apple Silicon;
- Swift 6.2 or newer;
- `just` (`brew install just`);
- Git.

Resolve dependencies and install the pre-push hook once:

```bash
just setup
```

Run the fast portable checks (no Swift build):

```bash
just check-fast
```

Run the complete local gate on Apple Silicon macOS:

```bash
just check
```

[Package.swift](Package.swift) declares the protocol and agent-core requirements; [Package.resolved](Package.resolved) records the exact revisions SwiftPM resolves. Developers need read access to the pinned dependencies while the repositories remain private.

See [CONTRIBUTING.md](CONTRIBUTING.md) for contribution rules and [SECURITY.md](SECURITY.md) for security reporting.

## About BrewMDM

[BrewMDM](https://brewmdm.app/) is an open-source, self-hosted MDM for Mac, iPhone and iPad with Homebrew management built in. It is pre-release. See [what is built and what is planned](https://brewmdm.app/features/) and the [other BrewMDM repositories](https://github.com/brewmdm).

## Licence

Copyright 2026 BrewMDM contributors. Licensed under Apache-2.0; see [LICENSE](LICENSE) and [NOTICE](NOTICE).
