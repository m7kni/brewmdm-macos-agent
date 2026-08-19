---
id: BMA-0030
title: Add a required Linux CI job compiling the platform-neutral agent modules
status: Done
assignee: []
created_date: '2026-08-17 09:16'
updated_date: '2026-08-19 02:30'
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
- [x] #1 A CI job builds the platform-neutral modules on Linux and is required rather than advisory, so a Darwin-only API cannot land in them unnoticed
- [x] #2 The set of modules the job covers is declared explicitly in one place, so adding a module to the neutral set is a deliberate act
- [x] #3 The job fails when a Darwin-only import is added to a covered module, proven by a deliberate failure rather than assumed
- [x] #4 Scripts/check.sh still passes unchanged on macOS and the existing release workflows are unaffected
- [x] #5 BrewMDMApp, BrewMDMXPC and BrewMDMRootHelper are explicitly excluded, with the exclusion documented as a scope decision rather than a TODO
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [x] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Wave 42 Tier 6 preflight parked before source or workflow edits. The task explicitly depends on BMP-0008, which remains To Do and requires a protocol batch document, Swift Linux compatibility changes, generated artifacts, release preparation and a required Linux CI job. Wave 42 authorises no protocol commit outside gated Cut 3, and Cut 3 itself was security-BLOCKED. Task gate evidence therefore outranks the goal's statement that BMA-0030 is viable. Concrete resume boundary: land and repin a green BMP-0008 protocol revision in an authorised cut, then implement the explicitly declared neutral-module job and prove a deliberate Darwin-import failure plus all existing macOS/release gates.

2026-08-19 (assistant, wave 47 preflight): the park rationale above is STALE. It parks this task on BMP-0008 remaining To Do; BMP-0008 landed in wave 46 (protocol f675edd, tracker 94ef8f5, exact-head CI run 32183753594 success) and is Done. The sole stated prerequisite is satisfied. This task does NOT require a macos-agent protocol repin - it adds a Linux CI job compiling the platform-neutral Swift modules and touches no pin site. It is startable.

## Wave 47 implementation and proof

Landed at 6f963a78ffe7df5e50021a94d4bda95484bf307d after the Tier 1 repin was green. CI now has a required arm64 Linux job using the pinned swift:6.1 image and the exact private protocol revision. Scripts/linux-neutral-targets.txt is the single explicit boundary and currently names BrewMDMBuild and BrewMDMInventoryCore; BrewMDMApp, BrewMDMXPC and BrewMDMRootHelper are explicitly excluded. The job builds the declared set, then injects import Darwin into a covered source, requires that build to fail, restores the source and rebuilds successfully.

Pin count was re-derived after the new private checkout: 37 to 42 occurrences, still 14 files, at protocol 1b8999d; the outgoing 912259c full SHA is absent. AGENTS.md records the new 42/14 baseline by short revision. Package.resolved remains identity protocol. The isolated full Scripts/check.sh gate passed with BMA_TIER2_CHECK_EXIT=0, including package skeleton; native-only Homebrew/package-assessment cases remained explicit skips. Exact-head CI run 32208341241 completed success and the Linux-neutral Swift build itself completed success.

CodeRabbit used the m7kni plan and completed with one minor comment-clarity finding. The comment was clarified to name the installer job below; the workflow policy and mutation suite passed afterward. No second review was needed because the change was comment-only and added no behavior. The workflow_dispatch-only release package was not dispatched: its required signing/release inputs are unspecified and signed/notarised work is Rob-owned; an earlier empty dispatch attempt returned HTTP 422 and created no run.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Wave 42 parked this filler at its unmet BMP-0008 protocol dependency. No workflow, package, source, test, protocol, or consumer pin changed. Resume after a separately authorised and green Linux-buildable protocol cut.

Wave 47 landed the required Linux-neutral compilation boundary at 6f963a78ffe7df5e50021a94d4bda95484bf307d. The declared neutral set builds on Linux, a deliberate Darwin import fails, the restored build and full macOS gate pass, and exact-head CI 32208341241 is green across all eight jobs. The added protocol checkout changed the counted baseline from 37 to 42 occurrences while retaining 14 files.
<!-- SECTION:FINAL_SUMMARY:END -->
