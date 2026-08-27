---
id: BMA-0044
title: The PATH shim's first shipped build fails every install on stock macOS
status: Done
assignee: []
created_date: '2026-08-23 19:03'
updated_date: '2026-08-27 18:11'
labels: []
dependencies: []
priority: high
ordinal: 46000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
BMA-0005 wired the real command-path shim into the production install lifecycle. `0.3.34-wave61.9126801-test` is the first build to ship it. **Its `postinstall` fails on a stock Mac, after PackageKit has already shoved the payload**, leaving the receipt and the binaries disagreeing.

Reproduced on macos26, 2026-08-23. `sudo installer -pkg BrewMDM-0.3.34-wave61.9126801-test.pkg -target /` returns:

```
installer: The upgrade failed. ... An error occurred while running scripts from the package
```

`/var/log/install.log` gives `PKInstallErrorDomain Code=112 NSFilePath=./postinstall`, and the unified log gives the stage:

```
E brewmdm-install-lifecycle[76913] [uk.brewmdm:installer-lifecycle]
  event=install-lifecycle-failed command=install stage=command-path-shim-reconciliation
```

## Two independent defects, both required

### A. Every shim asset path fails metadata validation on a stock Mac

`DarwinBrewCommandPathShimFileSystem.withParentDescriptor` validates every parent directory and requires `st_gid == expectedGroupID`, where `expectedGroupID` defaults to `0`:

```swift
guard fstat(next, &metadata) == 0,
      (metadata.st_mode & S_IFMT) == S_IFDIR,
      metadata.st_uid == expectedUserID,
      metadata.st_gid == expectedGroupID,   // 0 (wheel)
```

**`/Library/Application Support` is `root:admin` (gid 80) on stock macOS.** Verified on macos26, macos27 and mbp14 - all three report `root:admin 755`. It is Apple's default, not a lab quirk, and nothing in the product sets it.

So `atomicallyWriteMarker`, `validateObserverAndTemplate` and `userOriginStatus` all throw `.invalidMetadata` before touching their target file, because the walk to `Library/Application Support/BrewMDM/` fails one level above it. The shim can never activate on any Mac. The endpoint state proves it: no `/opt/brewmdm`, no `/etc/paths.d/00-brewmdm`, and no marker file in the support directory.

The other three roots the shim uses - `/private/etc/paths.d`, `/opt`, `/Library` - are all `root:wheel 755` and walk cleanly. Only the `Application Support` leg is affected.

### B. The non-available branch is unwrapped, so A becomes a hard install failure

`BrewCommandPathShimLifecycle.reconcile()` swallows every error on the `.available` path and returns `.collisionCheckUnavailable`. The `guard` branch does not:

```swift
guard status == .available else {
    try files.deactivateActivation()          // tolerates ENOENT, succeeds
    try files.atomicallyWriteMarker(...)      // defect A - throws, unwrapped
    return status
}
```

`installLocked` calls this last, with the comment that the PATH shim is optional and "a shim failure remains resumable and can never enter the core rollback". That is true of the rollback and false of the exit status: the throw propagates to the executable, `postinstall` runs under `set -eu`, and PackageKit fails the package.

## What pushes it into the unwrapped branch

`DarwinBrewCommandPathShimProbe.fixedNativeVersionOutput()` runs the native brew with `process.environment = [:]`:

```
$ sudo /usr/bin/env -i /opt/homebrew/bin/brew --version
Error: $HOME must be set to run brew.
exit=1
```

stderr is `nullDevice`, so `parseVersions` receives empty stdout, finds zero `Homebrew ` lines and throws `invalidVersionOutput`. `collision()` propagates, `reconcile()` catches it into `status = .collisionCheckUnavailable`, and the guard branch fires. Confirmed on macos26 and macos27, both running Homebrew 6.0.17.

The signing half of `collision()` is healthy and is not implicated: `brewmdm-install-lifecycle` is `uk.brewmdm.install-lifecycle`, `brewmdm-command-observer` is `uk.brewmdm.command-observer`, both team `YU65KTP3N8`, and the observer satisfies its designated requirement on disk.

## Why 0.3.33 installed cleanly and this did not

Not a regression in wave 61's extraction. At `838568f` the shim types existed but `DarwinBrewCommandPathShimProbe` did not, and `BrewMDMInstallLifecycleMain.swift` wired no real shim, so the lifecycle used `BrewMDMNoopCommandPathShimLifecycle` - which returns `.collisionCheckUnavailable` with no file I/O and cannot throw. `d345126` (BMA-0005, 2026-08-21) added the probe and wired `BrewCommandPathShimLifecycle(probe: DarwinBrewCommandPathShimProbe(), files: DarwinBrewCommandPathShimFileSystem())`. **0.3.34 is the first build in which any of this code runs on an endpoint.**

## Why the gate did not catch it

`DarwinBrewCommandPathShimFileSystem.init` takes an injectable `root`, and the focused tests point it at a temporary directory they create themselves - so every parent is `root:wheel 755` and defect A cannot appear. No test exercises the production fixed paths, and no CI job installs a built package on a real macOS filesystem. This is the same shape as BMA-0043: a release-path behaviour CI structurally cannot observe.

## Endpoint state left behind

macos26 is in the mixed state the postinstall's comment predicts. Payload shoved, receipt not updated:
- `/Applications/BrewMDM.app` and `/Library/Application Support/BrewMDM/` are `0.3.34-wave61.9126801`
- `pkgutil --pkg-info uk.brewmdm.agent.test` still reports `0.3.33-wave49.838568f-test`
- The `trap ... EXIT` compensation ran, so all four system services are still loaded; `brewmdmd` is pid 69240, the pre-install process, still polling
- `brewmdm-containment` is respawning each minute on the new binary and now logs `containment-endpoint-log-loss record_count=2` on every run, which it did not before 11:58 - worth a look but not necessarily related

**macos27 was deliberately left untouched at `0.3.33-wave49.838568f-test`** rather than reproducing the failure on both lab endpoints.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 Installing the built package on a stock Mac with Homebrew present succeeds, proven by a real hand-install on a lab endpoint, not by a unit test
- [x] #2 The parent-directory group check accommodates the real ownership of every fixed path the shim walks, with /Library/Application Support's root:admin the case that must pass
- [x] #3 A shim failure can never fail the package install: the non-available branch is as error-tolerant as the available branch, and the optionality the installLocked comment claims is actually true of the exit status
- [x] #4 The native version probe either provides the environment brew requires or treats a failed probe as a non-fatal unavailable result rather than an exception that changes the branch taken
- [x] #5 A test exercises the production fixed paths against real filesystem ownership, so an injected temporary root can no longer hide this class of defect
- [x] #6 macos26 is returned to a state where the receipt and the on-disk binaries agree
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [x] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
FIX LANDED FOR THE INSTALL PATH, 2026-08-23. Defects A and B are fixed; C is deliberately not.

**A.** `withParentDescriptor` now asserts the invariant that actually matters - no principal other than `expectedUserID` may modify any component of the path - instead of group equality:

```swift
metadata.st_uid == expectedUserID,
(metadata.st_mode & 0o6000) == 0,
(metadata.st_mode & 0o022) == 0,   // was: st_gid == expectedGroupID && (mode & 0o777) == 0o755
```

Leaf-file validation is untouched and stays strict on uid, gid and exact mode - the shim creates those files and chowns them itself.

**B.** The non-available branch degrades instead of throwing, and the two writes are now attempted INDEPENDENTLY. Skipping the marker write because deactivation threw would leave the previous run's marker in place, and a stale `available` marker makes `userOriginStatus()` report an active shim that the reconciliation has just decided must not be active. Returns `.collisionCheckUnavailable` if either half failed.

**C is NOT fixed and is the follow-on.** `HOME=/var/root` alone is enough to make the probe work - verified on macos26, `brew --version` is permitted as root - but supplying it flips `collision()` to `.absent`, which runs the activation path and puts BrewMDM's `brew` ahead of Homebrew in every user's PATH for the first time on any endpoint. That is BMA-0005's feature switching on, and it must not ride along on the change that makes the package installable.

## A SECOND, INDEPENDENT REASON THE SHIM CANNOT ACTIVATE

Fixing C alone would NOT make the shim work. `reconcileHandoffRuntimeDirectory()` walks to `/private/var/run/brewmdm`, and **`/private/var/run` is `root:daemon 775` on stock macOS - group-writable.** It fails the corrected invariant of defect A on purpose, and it failed the old one too, so this has never been reachable either.

Whoever does C has to decide where the handoff runtime directory lives. A group-writable parent means a gid-1 process can rename the directory the daemon binds its socket in. Either move it somewhere root-owned - `/private/var/db/brewmdm` is already used for the rollback floor and is `root:wheel` - or justify the exception explicitly. **Do not simply add it back to `installPathRelativePaths` to make a test go green**; the list documents the omission and names this task.

## Verification

New `validateInstallPathParents()` seam walks the fixed install-path parents against a real root, tolerating absent parents. The test calls it with the production root and `expectedUserID` 0, so an injected temporary root can no longer hide this class of defect. Reading it through `userOriginStatus()` was rejected as the assertion - that conflates the walk with shim asset state, so it could pass or fail for reasons unrelated to the invariant, which is the same blindness that let this ship.

27/27 in the lifecycle suite, `Scripts/check.sh` exit 0, complete repository gate passed. Two CodeRabbit passes: the first found the `userOriginStatus()` conflation, the second found the dependent marker write. Both fixed rather than dismissed.

The pre-existing test "optional shim failure cannot roll back the committed core install" already passed throughout - it pins the rollback half of `installLocked`'s optionality comment, which was true. Nothing pinned the exit-status half, which was false.

INSTALL PROVEN ON BOTH LAB ENDPOINTS, 2026-08-23. `0.3.34-wave61.0561812-test`, release run 32664137629 from `main` at `0561812`, signed, notarised and stapled. `installer` returns "The upgrade was successful" and exit 0 on macos26 (26.6.2) and macos27 (27.0). Both now report receipt and bundle agreeing at `0.3.34-wave61.0561812-test`, all four system services loaded with fresh daemon and root-helper pids, `policy-converged`, `inventory-published`, and `agent-version=0.3.34-wave61.0561812` in `endpoint-update-target`.

**The marker file exists for the first time on any endpoint**, which is the direct proof that defect A is fixed - the write into `/Library/Application Support/BrewMDM/` is the one that could never succeed:

```
{"version":1,"status":"collision-check-unavailable"}
```

`collision-check-unavailable` is the CORRECT status while C is unfixed, and the shim is properly inert: no `/etc/paths.d/00-brewmdm` and no `/opt/brewmdm` on either host. AC1, AC2, AC3, AC5 and AC6 are checked.

**AC4 stays unchecked and is the whole of the remaining work.** Fix B made a failed probe non-fatal, but it does not stop the probe failing, so the branch taken is still the unavailable one and the shim still never activates. Closing this task requires the `$HOME` decision AND the `/private/var/run` decision recorded above - `root:daemon 775` on stock macOS means the handoff runtime directory needs a home that satisfies the invariant before activation can work at all.

CI at exact head: run 32662378137, all eight jobs green. Its first attempt reported `cancelled` because `Swift tests (test)` hit its 20-minute step timeout on runner `macmini-1` while inside "honours only canonical bounded Retry-After values" - a pure-arithmetic test with an injected clock and RNG, in a target this change does not touch. The same job takes about three minutes on a gfmbp slot, `Swift tests (production)` passed the identical test set on gfmbpvm-2, and the re-run passed on gfmbpvm-1. **The stall was the host, not the change, and it is transient rather than a broken host: the release that followed ran on macmini-1 and succeeded.** Worth its own task if it recurs; macmini-1 is outside the standing host fence so it was not investigated directly.

WAVE 62 CORRECTION TO THE RUNTIME-DIRECTORY CANDIDATE. The prior note called /private/var/db/brewmdm root-owned and associated it with the rollback floor. That is WRONG: current source requires /private/var/db/brewmdm to be the brewmdm service UID/GID home at mode 0700. The distinct root-owned installer-state directory is /private/var/db/brewmdm-installer. Neither should be reused for the command-observation socket: the first couples runtime state to the service HOME, while the second is intentionally inaccessible to the non-root daemon. Safe runtime relocation is BMA-0045; the isolated native-probe HOME and explicitly commissioned first activation are BMA-0046, dependent on BMA-0045. AC4 remains uncommissioned and no shim activation occurred in Wave 62.

STOCK-MAC PROOF, 2026-08-27, blank macOS 26.6 (25G72) arm64 VM at 10.211.55.3 (no Homebrew, no prior BrewMDM, SIP enabled). Package: BrewMDM-0.3.38-wave69.1dc51a8-test.pkg from restricted-package-build run 32913188713, sha256 61df6ebd..., digest verified against the artifact .sha256 before install; signature+notarisation verified on the VM.

Phase 1, NO Homebrew: sudo installer exit 1 - a CLEAN preinstall refusal ('/opt/homebrew missing or not a real Homebrew prefix; BrewMDM requires Homebrew', PKInstallErrorDomain 112, NSFilePath=./preinstall). No payload landed, no mixed receipt/binary state - the BMA-0044 failure mode does not recur; the no-Homebrew boundary is BMA-0009's (parked, by design). The installer UX says only 'contact the software manufacturer' - if that message should surface better, that is BMA-0009 scope.

Phase 2, Homebrew 6.0.20 installed (official installer), same pkg: 'The install was successful', exit 0. Receipt and bundle agree at 0.3.38-wave69.1dc51a8-test; daemon + root-helper running, containment/apply loaded on demand. PATH shim ACTIVATED on first install on a stock Mac: /private/etc/paths.d/00-brewmdm written (opt/brewmdm/bin before /opt/homebrew/bin), marker brew-command-path-shim-state.v1 = {"version":1,"status":"available"}, login shell resolves which brew -> /opt/brewmdm/bin/brew and brew --version through the shim returns Homebrew 6.0.20. Activation implies the native version probe succeeded - AC4's non-fatal/isolated-HOME contract (delivered by BMA-0046) is proven on stock ownership (/opt/homebrew rob:admin 0775, /Library/Application Support root:admin 0755). Only error event: enrollment-refused cause=enrollment-failed - expected, the VM has no tailnet route to stage and no binding; socket absence is the known structural consequence of no convergence.

DoD ticked on the standing evidence: the fix landed 2026-08-23 inside full repository gates and every subsequent macos-agent CI is green (latest 33065537658 at 9bb00e6). VM left in the installed unenrolled state as a reusable stock-install fixture.
<!-- SECTION:NOTES:END -->
