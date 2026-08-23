---
id: BMA-0044
title: The PATH shim's first shipped build fails every install on stock macOS
status: To Do
assignee: []
created_date: '2026-08-23 19:03'
updated_date: '2026-08-23 19:03'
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
- [ ] #1 Installing the built package on a stock Mac with Homebrew present succeeds, proven by a real hand-install on a lab endpoint, not by a unit test
- [ ] #2 The parent-directory group check accommodates the real ownership of every fixed path the shim walks, with /Library/Application Support's root:admin the case that must pass
- [ ] #3 A shim failure can never fail the package install: the non-available branch is as error-tolerant as the available branch, and the optionality the installLocked comment claims is actually true of the exit status
- [ ] #4 The native version probe either provides the environment brew requires or treats a failed probe as a non-fatal unavailable result rather than an exception that changes the branch taken
- [ ] #5 A test exercises the production fixed paths against real filesystem ownership, so an injected temporary root can no longer hide this class of defect
- [ ] #6 macos26 is returned to a state where the receipt and the on-disk binaries agree
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->
