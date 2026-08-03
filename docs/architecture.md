# Architecture

This document is the canonical repository record for settled native-agent
boundaries. Delivery status and exact evidence remain in GitHub issues.

## Repository and licence boundary

`brewmdm/macos-agent` is Apache-2.0-licensed endpoint code. The repository
remains private until a separately approved project-wide public-release gate.
It never vendors AGPL control-plane implementation code.

The language-neutral inventory protocol belongs to `brewmdm/protocol`. This
package consumes the `BrewMDMProtocol` Swift product at exact commit
`77c80e3f92452102a10d113a2506862fc10cff5f`. Dependency direction is one way:
the agent may consume released protocol material; the protocol never depends
on the agent. This repository owns raw Homebrew JSON normalization but does
not copy or re-export protocol schemas, canonicalisation or hashing.

While the project remains private, CI authenticates to the protocol repository
with a repository-scoped read-only deploy key, checks out the exact commit and
configures a job-local SwiftPM file mirror. The manifest remains the canonical
HTTPS URL and immutable revision. The credential is never a package input,
source value or artifact, and this temporary access path disappears when the
protocol repository reaches its separately approved public-release gate.

## Inventory slice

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

## Platform support

The official matrix is Apple Silicon (`arm64`) macOS 26 and 27. The package
minimum is macOS 26. Unsupported architecture, root execution and an OS major
outside 26-27 fail before Homebrew launches.

The future deployed service runs as a dedicated non-root account in the
standard `/opt/homebrew` prefix. This slice does not provision that account or
install anything.

## Explicitly absent

There is no CLI, daemon, launchd item, installer, persistence, network
transport, enrollment, device identity, tenant authority, Keychain/Secure
Enclave work, XPC/helper, package mutation, signing, notarisation, update
channel, release tag or binary distribution. Apple MDM/DDM remains a separate
future bounded context and protocol namespace.
