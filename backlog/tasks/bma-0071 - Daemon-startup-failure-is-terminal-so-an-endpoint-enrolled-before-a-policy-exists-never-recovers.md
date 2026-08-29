---
id: BMA-0071
title: >-
  Daemon startup failure is terminal, so an endpoint enrolled before a policy
  exists never recovers
status: In Progress
assignee:
  - '@codex'
created_date: '2026-08-28 21:31'
updated_date: '2026-08-29 00:51'
labels:
  - agent
  - daemon
  - reliability
dependencies: []
priority: high
ordinal: 78000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Verified live on macos26, 2026-08-28. Sources/BrewMDMDaemon/main.swift:246 catches a transport/custodian setup failure, sets the status store to .failedClosed and RETURNS from the startup function. Everything constructed after that point is never started: the command-observation runtime and its socket (line 267), the inventory change monitor, device facts, the endpoint-log stream and the endpoint-update composition. Nothing re-attempts, and launchd does not restart the process because it has not exited.

The endpoint keeps polling GET /agent/v1/policy/effective on its normal cadence and keeps updating last_seen_at, so the control plane shows it active and healthy while it is doing none of its work. That is how this went unnoticed for several waves.

Proven: macos26 had no assigned policy and no bound socket. A no-op policy was assigned (Brewfile c244e523) and the control-plane log confirms it started receiving 200s. Over the next six minutes and at least six successful polls the daemon changed nothing. A single 'sudo launchctl kickstart -k system/uk.brewmdm.daemon' bound the socket within 45 seconds.

BMA-0069's fix maps a 404 to a converged empty desired state, which prevents a daemon from entering this state on a FRESH start. It does nothing for a daemon already in it. Both cases need to work: enrol-then-assign is the ordinary operator sequence.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 A daemon that fails closed during startup re-attempts on a bounded schedule instead of sitting inert until a human restarts it
- [ ] #2 An endpoint that is polling but has not started its runtime surfaces is distinguishable from a healthy one, on the endpoint and in the control plane
- [ ] #3 The enrol-then-assign-policy ordering is proven on a lab host: assign a policy to an endpoint that has already failed closed and require it to converge with no manual restart
- [x] #4 A regression covers startup failure followed by the dependency becoming available
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [x] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Wave 78: write a failing regression for startup failure followed by dependency recovery; implement bounded re-attempt and an explicit degraded-runtime signal without widening privilege; run focused tests and return the control-plane wire requirement to root.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Wave 78 source/live boundary — 2026-08-29

Bounded startup recovery landed in e233946 and is covered by DaemonStartupRecoveryTests: failure retries when the dependency becomes available, cancellation suppresses another attempt, and local status remains failed-closed until recovery. The focused 3-test suite passed, the integrated just check passed, and exact-head CI 33223437610 was green at 773311d. This proves AC1 and AC4 in source.

AC2 remains open because the endpoint-only XPC state is not yet reported through an authenticated control-plane wire. AC3 remains unproven installed-runtime: the sole authorised Wave 78 release run 33223660962 failed in the repository gate before signing because actionlint was absent, so no package carrying this repair existed. The later macos27 install used the older 0.3.45-wave77.e519499 package and cannot prove this source change. Resume with a separately authorised signed package from e233946 or a reviewed descendant, add the control-plane runtime-startup signal, then exercise enrol-before-policy recovery without a manual restart.
<!-- SECTION:NOTES:END -->
