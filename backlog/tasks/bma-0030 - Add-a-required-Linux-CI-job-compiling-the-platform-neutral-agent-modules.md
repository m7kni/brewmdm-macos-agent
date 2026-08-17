---
id: BMA-0030
title: Add a required Linux CI job compiling the platform-neutral agent modules
status: To Do
assignee: []
created_date: '2026-08-17 09:16'
updated_date: '2026-08-17 09:16'
labels:
  - v2
milestone: m-2
dependencies: []
type: feature
ordinal: 30000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Phase 1 of the v2 Linux programme (BMC-0044). Depends on the protocol package building on Linux (BMP-0008).

## Why this comes before the extraction

D3 settled on a shared core with two thin platform products, but **staged**: do phase 1 in place, and extract only once a Linux CI job is green and stable. That way the extraction is mechanical against a proven boundary rather than a guess at one. This task creates that boundary as an observable fact.

## Measured 2026-08-17

Of 128 Swift files in `Sources/`, **25 touch a genuinely macOS-only API** — 21% of lines, or 16% excluding `BrewMDMApp`, the SwiftUI menu-bar app that D1 removed from Linux scope permanently.

Modules with **no** Darwin-exclusive API, verified by import and call-site sweep:

- `BrewMDMMacOSProcess` (~10k lines — macOS in name only, POSIX process spawning and journals)
- `BrewMDMInventoryCore` (**already executed on Linux against live Homebrew 6.0.18 and produced a conformant snapshot**)
- `BrewMDMPolicy`, `BrewMDMEnrollmentTransport`, `BrewMDMEndpointLogStreaming`, `BrewMDMDeviceIdentity`, `BrewMDMCLI`, `BrewMDMDiagnostics`, `BrewMDMBuild`, `BrewMDMCommandObserver`

The wider `import Darwin` usage (16 of 22 modules) is almost entirely POSIX — `open`, `close`, `stat`, `flock`, `O_CLOEXEC`, `S_IRWXU`, `geteuid` — all present identically in Glibc. It is a module rename with a shim, not a rewrite.

Modules that stay macOS-only and are **not** in scope for this job: `BrewMDMApp` (SwiftUI), `BrewMDMXPC` (NSXPC plus code-signature peer auth — removed from Linux scope entirely by D1+D6), `BrewMDMRootHelper` (Keychain custody), and the IOKit device-facts half of `BrewMDMInventoryCollector`.

## Toolchain note

The spike used the `swift:6.1` container image. Per D15 the shipping build is static Swift stdlib against the oldest supported glibc, which is a separate spike — this job only needs to prove compilation, not produce a shippable artefact.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 A CI job builds the platform-neutral modules on Linux and is required rather than advisory, so a Darwin-only API cannot land in them unnoticed
- [ ] #2 The set of modules the job covers is declared explicitly in one place, so adding a module to the neutral set is a deliberate act
- [ ] #3 The job fails when a Darwin-only import is added to a covered module, proven by a deliberate failure rather than assumed
- [ ] #4 Scripts/check.sh still passes unchanged on macOS and the existing release workflows are unaffected
- [ ] #5 BrewMDMApp, BrewMDMXPC and BrewMDMRootHelper are explicitly excluded, with the exclusion documented as a scope decision rather than a TODO
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->
