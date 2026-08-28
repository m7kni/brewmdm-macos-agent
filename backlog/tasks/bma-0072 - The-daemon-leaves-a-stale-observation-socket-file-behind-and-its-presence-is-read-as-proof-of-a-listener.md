---
id: BMA-0072
title: >-
  The daemon leaves a stale observation socket file behind, and its presence is
  read as proof of a listener
status: To Do
assignee: []
created_date: '2026-08-28 21:31'
labels:
  - agent
  - daemon
  - diagnostics
dependencies: []
priority: medium
ordinal: 79000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
A unix socket file survives the process that bound it. The daemon binds /private/var/db/brewmdm-runtime/command-observation.v1.sock at Sources/BrewMDMDaemon/BrewCommandObservationRuntime.swift:40 and does not unlink it on shutdown.

Live on macos27, 2026-08-28: the file is dated 27 Aug 13:24, the running daemon started 04:07 on 28 Aug, and 'sudo lsof -U' shows nothing bound to that path. The file is an orphan from an earlier run.

This is not cosmetic. Three consecutive waves read 'the socket file exists on macos27' as 'macos27 has a working observation socket', and built a causal chain on it that was wrong in both directions: it made the socket look healthy where it was not, and it made containment-endpoint-log-loss look like a socket problem when it is not (see BMA-0003.02). An operator or an agent checking with ls gets a confident wrong answer.

Either unlink the socket on clean shutdown, or make bind detect a stale path and replace it, or both. Whichever is chosen, the diagnostic story must be that the file's presence means a listener is present.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 A daemon shutdown does not leave a socket file with no listener behind it
- [ ] #2 A daemon start binds successfully when a stale socket file from a previous run is present
- [ ] #3 The chosen behaviour is proven on a lab host: stop the daemon, inspect the path, start it, inspect again
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->
