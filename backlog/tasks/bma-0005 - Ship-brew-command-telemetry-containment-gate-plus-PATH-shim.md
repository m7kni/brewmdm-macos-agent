---
id: BMA-0005
title: 'Ship brew command telemetry: containment gate plus PATH shim'
status: Done
assignee:
  - '@codex'
created_date: '2026-08-14 15:44'
updated_date: '2026-08-23 19:04'
labels:
  - telemetry
  - path-shim
milestone: wave36
dependencies: []
references:
  - docs/history/issues/0052.md
modified_files:
  - Package.resolved
  - Package.swift
  - Sources/BrewMDMDaemon/BrewCommandObservationRuntime.swift
  - Sources/BrewMDMDaemon/BrewMDMInstallLifecycle.swift
  - Sources/BrewMDMDaemon/BrewMDMInstallLifecycleMain.swift
  - Sources/BrewMDMDaemon/main.swift
  - Tests/BrewMDMDaemonTests/BrewCommandObservationReceiverTests.swift
  - Tests/BrewMDMDaemonTests/BrewMDMInstallLifecycleTests.swift
ordinal: 5000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
## What this is

Record which `brew` subcommands run on an endpoint, aggregate them within bounds, and report them to the control plane — the highest-volume signal on the endpoint, so it must be counters-per-window, never an event log.

## Correction: the founding premise was wrong

The issue originally assumed one existing gate observes every `brew` invocation. **That's false, verified 2026-08-11**: `HomebrewContainmentInvocationGate` is only a lease/mutex, and `HomebrewContainmentLocalInvocation` maps only `install`/`uninstall`. **There is no general brew wrapper on the endpoint.** Observing BrewMDM's own containment mutation path and its remote read-only worker is valid (both are real code paths BrewMDM itself executes), but capturing what a *person* types requires a PATH shim in front of `brew` — a change to how a developer's own terminal behaves, with a failure mode where a BrewMDM defect could break `brew` for them. That's a product decision, not an implementation detail, and it split this issue in two.

## Half 1 — BrewMDM's own commands (no shim, no protocol work needed)

Unblocked from the start; the protocol contract has been live since `6066b031f5e8f4f8072f3e3ecf1dd66d5ed4ae76` (closed 35-term subcommand + 5-term argument-shape vocabularies, bounded aggregate counters, explicit truncation, no argument text). Wave 31 (`86b174c`) landed the bounded recorder/journal (restart-safe, unknown commands map to `other` with no text retained, truncation preserved) and the authenticated `POST /agent/v1/command-analytics` transport. Wave 33 (`a7adf4c2e4848499e0b89c07674cb36d671eb853`) composed the recorder/reporter into the daemon and wired the remote read-only command worker — reporting is detached from invocation disposition (a regression test proves a held telemetry outage still returns `operationProcessed`), and only closed subcommand/argument-shape is retained. **Despite this progress, no acceptance box has been ticked** by any wave report — the composing reports are explicit that this is a partial increment, not proof of every acceptance item (e.g. the specific "proven by test" requirements for no-argument-text, truncation-marker, bounded-across-outage, and restart-survival are not individually confirmed complete).

## Half 2 — user-initiated commands (needs the PATH shim)

Rob approved the PATH shim 2026-08-13 (full decision on control-plane#66). Binding constraints: never setuid/privileged, runs as the invoking user; **failure-open structurally** — no code path between invocation and exec may be able to fail the exec; an absent/skipped/non-functional shim reports the stream **unavailable**, never zero; if the external manager this product already detects (`workbrew`) is present, the shim is not installed and the stream reports unavailable with that reason; uninstall must remove binary, prefix and the `/etc/paths.d` entry together (macos-agent#15's uninstaller is already broken, so this can't be left to the existing uninstall path as-is).

**Design landed** (`docs/brew-command-path-shim.md`, `e387515`) but found a real conflict: macOS's system Bash 3.2 caches a resolved binary path and does not re-search `PATH` after that entry disappears, so a clean uninstall would return `127` for any already-open bash session — directly violating the failure-open constraint. zsh 5.9 doesn't have this problem; only bash does.

**Decision (Rob, 2026-08-14): the inert forwarding tombstone.** On uninstall, `/etc/paths.d/<NN>-brewmdm` is removed (so no *new* shell resolves the shim) but a minimal `exec`-forwarder to native `brew` is left at the wrapper path (so an already-open bash session keeps working); the forwarder records and reports nothing and holds no state. Accepted cost: uninstall no longer removes every file it installed, and #15's uninstaller fix must treat the tombstone as deliberate, not residue. A self-removing variant was rejected — it would need a launchd job that outlives the uninstall to delete itself, and uninstall is already the most defect-prone part of this product.

**Shim implementation is partial.** Wave 32 (`b473ac1`) landed the package-owned launcher template and the frozen tombstone, with static/Bash-3.2 coverage proving observer-absent parity and that an open session survives replacement. Wave 33 added an unprivileged `brewmdm-command-observer` executable and packaging/signing inputs, but it currently discards stdin and returns — **no IPC or reporting seam exists yet**, deliberately, because its receiver contract isn't designed. Still open: receiver/handoff, install/upgrade/uninstall lifecycle composition, collision handling, external-manager skip, unavailable/reason reporting, and signed-package/live-install proof (the last is Rob-owned per this repo's standing constraints).

Migrated from GitHub issue #52; full original at docs/history/issues/0052.md.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 Invocations recorded at the containment gate and aggregated into bounded local storage.
- [x] #2 Reported over the existing transport with existing retry semantics.
- [x] #3 Unrecognised subcommands counted as `other` with no text retained or transmitted; proven by test.
- [x] #4 Truncation marker emitted on overflow; never silent.
- [x] #5 No argument text, path, username, environment value or output is recorded; proven by test.
- [x] #6 Telemetry failure never blocks, delays or alters a brew invocation; proven by test.
- [x] #7 Local storage bounded across a long control-plane outage; proven by test.
- [x] #8 Current window survives an agent restart.
- [x] #9 Focused tests plus the complete repository gate pass; completing commit lands on `main` with exact-SHA CI green.
<!-- AC:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Wave 34: freeze the unprivileged shim receiver and handoff boundary first; reclassify the remaining lifecycle, collision, external-manager skip, and unavailable/reason work to execution; keep reporting detached from invocation disposition; no signed build or host mutation; run focused serial Swift checks before the integrated gate.

Execution after seam freeze: implement the exact 3-byte observer/receiver contract and separate recorder; compose fixed-socket lifecycle and detached reporting; then implement activation-last install/upgrade, inert-tombstone uninstall, external-manager collision skip, closed availability reasons, and default-enabled Owner control convergence. Tests must prove malformed or flood input is bounded and every observer failure leaves native brew argv, stdio, and exit behavior unchanged.

Wave 36 tier 2 execution: resume at the retained Swift receiver buffer-exclusivity failure; test-first implement bounded fixed-socket datagram receive/drain, distinct detached user-origin reporting, activation-last lifecycle and collision reconciliation, external-manager skip, closed unavailable reasons, Owner-control convergence, and launcher failure parity; no signed build or host mutation; run focused serial tests, swift test --no-parallel, Scripts/check.sh, and exact-SHA CI.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
## Decision 2026-08-14 (Rob): CONTINUE, not park

Offered `continue` versus `park` the shim partial. **Rob chose continue.** Scheduled as **wave34**; the server half is BMC-0006 on the control-plane board.

Freeze the receiver and handoff boundary first — that is the thing whose absence correctly kept wave 33's observer inert — then complete lifecycle, external-manager skip, collision handling and unavailable/reason reporting.

Do this **before** any signed test build. A signed build carrying an inert shim proves nothing and spends a real notarisation with Apple.

Telemetry stays detached from the invocation disposition, as wave 33 established: a reporting outage must not alter or delay brew behaviour.

Wave 34 frozen receiver/handoff seam. The unprivileged observer sends one exact 3-byte Unix datagram to /private/var/run/brewmdm/command-observation.v1.sock: byte 0 is record version 1; byte 1 is the zero-based index in the pinned generated BrewMDMBrewSubcommand.allCases declaration order; byte 2 is the zero-based index in BrewMDMBrewArgumentShape.allCases. Any other length, version, or index is dropped without logging source bytes. The observer reads the launcher's NUL-delimited stdin only after it can open the fixed socket, maps command text immediately to the closed generated enum (unknown to other), maps only argument shape, sends once, and retains no source text. The daemon owns a non-blocking datagram receiver, timestamps receipt, and writes accepted values to a separate user-origin BrewCommandTelemetryRecorder file so BrewMDM-owned activity cannot prove shim availability. The user-origin reporter uses a distinct consumer route with the unchanged BrewCommandTelemetryV1 body. No protocol revision, Mach service, privilege path, disposition dependency, signed build, or host mutation is authorised. Remaining lifecycle, collision, receiver composition, and reporting are reclassified to EXECUTION.

Wave 34 execution parked at the two-attempt boundary. Retained coherent source partial: the observer now opens the fixed Unix datagram socket before reading stdin, immediately maps NUL-delimited argv to the pinned closed subcommand and argument-shape enums, and emits the frozen 3-byte record; exact-length/version/index decoding and a physically separate user-origin recorder filename are implemented. Observed RED: the focused recorder suite failed because BrewCommandObservationV1 and userOrigin recorder state did not exist. Observed GREEN: swift test --no-parallel --filter BrewCommandTelemetryRecorderTests passed 6 tests, including malformed-record refusal, separate durable user state, existing restart survival, and outage bounds. A receiver/composition attempt then hit a Swift buffer-exclusivity compile error; it was removed instead of taking a third attempt. Unproven and still required: bounded daemon socket bind/drain, detached user-origin reporting to the distinct server route, lifecycle and collision reconciliation, external-manager skip, availability reasons, launcher failure matrix, and signed/on-device proof. Resume after BMC-0006 has an explicitly pre-assigned schema number: fix receiver buffer-count exclusivity test-first, compose the receiver and distinct route, then continue lifecycle/collision work.

## Unparked for wave 36 tier 2 (2026-08-14)

Its control-plane counterpart BMC-0006 has migration `141` allocated by the wave 36 goal, which clears the schema-allocation half of the block.

**The agent-side resume boundary is unchanged and is real work, not a formality:** the Swift receiver exclusivity failure. Wave 34 froze the three-byte datagram handoff and the separate user-origin recorder (`98fd238`, with package-policy adjustment `c5c0526`) and stopped there. Start from the exclusivity failure, not from the handoff design — that part is settled.

This is the one tier-2 lane containing genuine unknown-cause debugging, so it is also the most likely to park again. Parking it a second time with a sharper boundary is a legitimate outcome; inventing a workaround that hides the exclusivity failure is not.

Emergency pause 2026-08-15: preserved a targeted-green receiver partial. BrewCommandObservationReceiver now compiles without the prior UnsafeMutableRawBufferPointer exclusivity error by capturing the expected count before withUnsafeMutableBytes and passing the full fixed three-byte buffer; its focused serial test passed. Package.swift still reports the new receiver as unhandled for an additional target routing path. No protocol, pin, signing, verification, host, or tracker-external mutation occurred.

Wave 36 resumed after the emergency checkpoint. Continue from 15730ff: first resolve Package.swift target routing for the tested receiver, then complete socket lifecycle, detached reporting/status heartbeat, lifecycle/collision/external-manager handling, Owner-control convergence, launcher parity, gates, and CI.

Emergency stop 2026-08-15 (second checkpoint): preserve the Package.swift routing correction and authenticated user-origin telemetry/status transport methods as WIP. Focused BrewCommandObservationReceiverTests passed and git diff --check passed; direct URL-session request-shape tests and all aggregate gates are unproven. Resume by adding those transport tests, then implement fixed-socket bind/drain, detached 300-second status/telemetry reporting, collision and external-manager handling, Owner-disable convergence, launcher failure parity, serial full tests, Scripts/check.sh, and exact-SHA CI.

Wave 36 resumed after Rob explicitly lifted the emergency pause. Continue depth-first from exact-SHA-green checkpoint 8a62b71; preserve the frozen user-origin routes and finish the remaining socket, reporting, lifecycle, collision, availability, convergence, and launcher-parity work before final gates.

Wave 36 landed safe partial `8b4e310a5ccd019aa1db7ce7041803c5dc615d55`; exact-SHA CI run 31878689538 completed successfully. Proven locally by `swift test --no-parallel` and `BREWMDM_PROTOCOL_ROOT=../protocol Scripts/check.sh`: four-byte datagrams are rejected, the observation socket is close-on-exec, drain/purge is serialized, durable purge retry keeps the receiver closed, tokenized acknowledgement preserves observations recorded while a report is in flight, optional shim reconciliation cannot roll back the core install, and an empty nonblocking socket ends draining immediately. Production composition remains deliberately absent.

Parked at the authorised boundary: production activation still requires packaged-observer designated-requirement verification, which would touch verification/signing and is forbidden this wave. Also unproved are runtime-directory/socket-path identity hardening, concrete collision probing, native version-probe composition, full uninstall cleanup, and signed/on-device behavior. Resume only after the signing/verification boundary is authorised; then harden runtime identity and collision probing before composing `main.swift`. Protocol pins, signing, verification, taps, and `effectivePolicySignedFrames` were not changed.

SIGNING/VERIFICATION BOUNDARY PARTIALLY AUTHORISED — Rob, 2026-08-20. This task parked on 'packaged-observer designated-requirement verification, a forbidden signing/verification boundary'. That prohibition is about MINTING signatures, not about reading one.

**AUTHORISED: verifying a code-signing designated requirement at runtime**, so the containment gate can decide whether to trust a calling process. Reading a signature to authenticate a caller is exactly what a containment gate is for.

**STILL FORBIDDEN, and this is not softened in any way:** signing anything; changing the production trust root; signing manifests; transporting a key through repository secrets; building a self-hosted signing workaround; touching the OpenBao signing path; any Secure Enclave use. The root helper still does signing only. If the implementation finds it needs to CREATE a signature rather than check one, that is outside this grant — park and report it.

Resume at the recorded boundary: resolve Package.swift target routing, then the Unix socket bind/drain lifecycle, detached 300-second user-origin reporting and status heartbeat through the two frozen authenticated transport endpoints, lifecycle collision and external-manager handling, Owner-control convergence, and launcher parity.

Wave 54 used the newly granted runtime verification authority and completed production composition without minting a signature or changing any trust root, signing path, protocol, XPC surface, or privilege path. The daemon now binds the fixed unprivileged datagram socket, drains into the separate bounded user-origin recorder, reports telemetry and closed availability status on the frozen authenticated routes, reconciles Owner control, collision and external-manager states, installs activation-last, leaves the forwarding tombstone on uninstall, and requires the installed launcher to equal the packaged template. Runtime availability is derived from marker plus asset/activation/runtime-directory readback. The paths.d entry is the Homebrew bin directory, not the brew executable.

Objective evidence: existing recorder/reporter tests cover bounded aggregation, unknown-to-other with no source text, explicit truncation, no sensitive input retention, outage bounds, restart survival and detached invocation disposition. New receiver/lifecycle tests cover bounded drain, best-effort reporting, disable/purge/rebind, runtime asset truth, designated-requirement verification, collision/external-manager states, activation-last and uninstall tombstone parity. CodeRabbit returned no findings. The exact-pinned full Scripts/check.sh exited 0 with the complete Swift suites and ended `complete repository gate passed`; immutable protocol pin policy and git diff --check also pass after restoring Package.resolved identity to `protocol`. AC #9 remains open only until the completing commit is pushed and exact-SHA CI succeeds.

Exact-head CI run 32430624524 passed seven of eight jobs and failed only the test-variant Swift matrix. The failing probe fixture hard-coded production bundle identifiers, so its two assertions returned `.unavailable` under the test variant even though production Swift tests and packaging were green. The fixture now derives both install-lifecycle and observer identifiers from BrewMDMAgentBuild.variant.productIdentifierPrefix. Witnessed RED under BREWMDM_BUILD_VARIANT=test, then focused GREEN: 1 test in 1 suite passed. This is test-fixture correction only; production source is unchanged. AC #9 remains open pending exact-head CI on the follow-up commit.

Exact-head CI at completing source/test head dc29af3 succeeded: run 32431189811 completed with all eight jobs green, including both test and production Swift matrices, packaging, policy, workflow lint, both installer checks, and Linux-neutral Swift build. AC #9 is now proven.

DEFECT FOUND IN THE SHIPPED RESULT, 2026-08-23. `d345126` wired `BrewCommandPathShimLifecycle(probe: DarwinBrewCommandPathShimProbe(), files: DarwinBrewCommandPathShimFileSystem())` into `BrewMDMInstallLifecycleMain.swift`, replacing the noop that had been in the production path through 0.3.33. `0.3.34-wave61.9126801-test` is the first build carrying it, and **its `postinstall` fails on a stock Mac**, after PackageKit has shoved the payload. Full root cause on **BMA-0044**; in short, the filesystem walker requires gid 0 on every parent while `/Library/Application Support` is `root:admin` on stock macOS, and `reconcile()`'s non-available branch does its writes unwrapped so that failure becomes a hard install failure.

The shim has therefore never activated on any endpoint: no `/opt/brewmdm`, no `/etc/paths.d/00-brewmdm`, no marker file. The focused tests pass because `DarwinBrewCommandPathShimFileSystem.init` takes an injectable root and they point it at a temporary directory whose parents are all `root:wheel 755`.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Parked with a proven package-ready partial: frozen 3-byte handoff encoding/decoding, socket-before-stdin observer ordering, and separate durable user-origin recorder state. Receiver composition failed to compile on buffer exclusivity at the two-attempt boundary and was removed. Resume only after the control-plane schema identifier is pre-assigned; first implement and test the bounded receiver, then distinct reporting and lifecycle/collision/unavailable behavior. No signed build, install, host, or live proof was attempted.

Emergency-pause boundary: Parked after proving the exact three-byte receiver and exclusivity repair. Resume by resolving Package.swift target routing, then implement Unix socket bind/drain lifecycle, detached 300-second user-origin reporting and status heartbeat through the two frozen authenticated transport endpoints, lifecycle collision/external-manager handling, Owner-control convergence, and launcher parity before full serial gates.

Wave 36 safe partial landed at `8b4e310a5ccd019aa1db7ce7041803c5dc615d55` with exact-SHA CI run 31878689538 green. Parked because production activation requires packaged-observer designated-requirement verification, a forbidden signing/verification boundary. Resume by authorising that boundary, then harden runtime/socket identity and collision probing before production composition.

Wave 54 completed the production brew-command telemetry and PATH-shim lifecycle under runtime-verification-only authority. AC #1-#8 are proven by the focused lifecycle/receiver coverage and the full repository gate. Awaiting the completing main commit and exact-SHA CI before checking AC #9 and marking Done.

Completed on main with the build-variant-aware probe fixture and exact-SHA CI run 32431189811 green. All nine acceptance criteria are checked.
<!-- SECTION:FINAL_SUMMARY:END -->
