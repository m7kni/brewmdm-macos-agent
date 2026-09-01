---
id: BMA-0072
title: >-
  The daemon leaves a stale observation socket file behind, and its presence is
  read as proof of a listener
status: Parked
assignee:
  - '@codex'
created_date: '2026-08-28 21:31'
updated_date: '2026-09-01 22:32'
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
A unix socket pathname can survive the process that bound it. The daemon uses /private/var/db/brewmdm-runtime/command-observation.v1.sock, but pathname existence is never listener evidence; only a live descriptor read-back such as sudo lsof -U establishes that the daemon owns the socket.

Live on macos27, 2026-08-28: the pathname was dated 27 Aug 13:24, the running daemon started 04:07 on 28 Aug, and sudo lsof -U showed nothing bound to that path. The pathname was an orphan from an earlier run.

This is not cosmetic. Three consecutive waves treated pathname existence as listener proof and built a false causal chain. Bind recovery must replace only a proven stale socket, clean shutdown must unlink only the pathname bound by that socket instance, and live proof must use descriptor ownership rather than ls.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 A daemon shutdown leaves neither a listener row nor its owned socket pathname behind
- [x] #2 A daemon start binds successfully when a stale socket pathname from a previous run is present, without unlinking another live listener
- [ ] #3 On a lab host, sudo lsof -U proves no listener after stop, the daemon PID owns the socket after start, and clean stop removes both the listener row and pathname
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Wave 78: write failing regressions for stale-path bind and shutdown cleanup, make bind replace stale socket state and clean shutdown unlink it, then run focused tests; root owns installed-host proof.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Wave 78 fresh adversarial review — BLOCK, 2026-08-29

The source at 773311d is not accepted. First, docs/containment-endpoint-log-bounded-loss.md states a 128-record worst case while the generated and production batchRecords bound is 1,000, understating possible retained loss by 872 records. Second, constructor-time outbox lock contention throws before a recorder exists; the containment executor converts that to nil, and the buffer can only retry the same nil recorder, so it never reacquires the lock. The existing lock test begins with an already-constructed recorder and does not cover this production path. Resume by correcting the 1,000-record documented bound, routing constructor lock refusal through bounded construction retry with a production regression, rerunning focused/full gates, and obtaining a fresh independent review. No live shutdown/start proof is claimed.

Wave 78 source boundary — 2026-08-29

Socket lifecycle ownership landed in e233946. BrewCommandObservationRuntimeTests exercised stale-path rebinding plus clean unlink, preservation of another live listener, preservation of a replacement listener at the same path, serialized replacement after identity verification, and the disappearing-lock retry. Exact-head CI 33223437610 passed. AC1 and AC2 are source/test proven.

AC3 remains unproven installed-runtime. The only package installed in this wave was the older 0.3.45-wave77 build, which does not carry e233946, and macos27 ended with no running service or listener after lifecycle rollback. Resume with a separately authorised signed descendant of e233946; use sudo lsof -U for listener ownership, then stop/start/stop and read back both descriptor and pathname state.

WAVE 84 INSTALLED-RUNTIME STOP BOUNDARY 2026-09-01, macos27 only. The host runs signed package receipt uk.brewmdm.agent.test version 0.3.49-wave83.ef5e8c3-test, whose source ef5e8c3 descends from socket-lifecycle implementation e233946. Baseline at 2026-09-01T22:29:35Z: launchd loaded and sudo lsof -nP -U proved brewmdmd PID 44986 fd 9u owned /private/var/db/brewmdm-runtime/command-observation.v1.sock.

The first launchctl bootout system/uk.brewmdm.daemon removed the service and live descriptor, but the pathname remained. Bootstrap then exercised stale-path recovery successfully: launchd loaded and brewmdmd PID 45433 fd 8u owned the exact socket. A second stop used launchctl bootout system /Library/LaunchDaemons/uk.brewmdm.daemon.plist and returned 0. After a bounded convergence poll through 2026-09-01T22:32:09Z, launchd was unloaded and lsof showed no listener, but the socket pathname was still present. This is a real failure of AC3 clean-stop pathname cleanup, not a handshake or pathname-only inference.

Final restoration succeeded: bootstrap returned 0 and at 2026-09-01T22:32:11Z launchd was loaded, the pathname was a socket, and sudo lsof -nP -U proved brewmdmd PID 48038 fd 7u owned it. Side effects: exactly 2 daemon stop operations and 2 daemon starts; no package, enrollment, policy, database or macos26 mutation. AC3 and the DoD remain unchecked. Resume by diagnosing installed launchd signal/teardown composition versus the runtime-cancellation unit seam, then prove the repair with another signed descendant; do not treat source AC1/AC2 or stale-path recovery as clean-stop proof.
<!-- SECTION:NOTES:END -->
