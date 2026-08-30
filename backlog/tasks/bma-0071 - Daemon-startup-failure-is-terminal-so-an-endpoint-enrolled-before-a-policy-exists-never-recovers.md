---
id: BMA-0071
title: >-
  Daemon startup failure is terminal, so an endpoint enrolled before a policy
  exists never recovers
status: Done
assignee:
  - '@codex'
created_date: '2026-08-28 21:31'
updated_date: '2026-08-30 01:13'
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
- [x] #2 An endpoint that is polling but has not started its runtime surfaces is distinguishable from a healthy one, on the endpoint and in the control plane
- [x] #3 The enrol-then-assign-policy ordering is proven on a lab host: assign a policy to an endpoint that has already failed closed and require it to converge with no manual restart
- [x] #4 A regression covers startup failure followed by the dependency becoming available
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [x] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Wave 78: write a failing regression for startup failure followed by dependency recovery; implement bounded re-attempt and an explicit degraded-runtime signal without widening privilege; run focused tests and return the control-plane wire requirement to root.

Wave 79 AC2 correction after independent review: freeze a dedicated authenticated daemon-runtime-surface status contract separate from policy acknowledgement; emit startup-retrying before recovery sleep and surfaces-ready only after runtime launch; persist a current per-endpoint projection and expose it to Owner read/device detail. Cut and repin protocol in lockstep before installed proof.

Wave 80: cut the minimal authenticated runtime-surface status contract with startup-retrying and surfaces-ready only; add migration 170 current projection; deploy in the initial schema batch; then implement protocol, control-plane reporting and Owner read, endpoint durable journal and reporter; include endpoint half in Release A for enrol-then-assign live proof.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Wave 78 source/live boundary — 2026-08-29

Bounded startup recovery landed in e233946 and is covered by DaemonStartupRecoveryTests: failure retries when the dependency becomes available, cancellation suppresses another attempt, and local status remains failed-closed until recovery. The focused 3-test suite passed, the integrated just check passed, and exact-head CI 33223437610 was green at 773311d. This proves AC1 and AC4 in source.

AC2 remains open because the endpoint-only XPC state is not yet reported through an authenticated control-plane wire. AC3 remains unproven installed-runtime: the sole authorised Wave 78 release run 33223660962 failed in the repository gate before signing because actionlint was absent, so no package carrying this repair existed. The later macos27 install used the older 0.3.45-wave77.e519499 package and cannot prove this source change. Resume with a separately authorised signed package from e233946 or a reviewed descendant, add the control-plane runtime-startup signal, then exercise enrol-before-policy recovery without a manual restart.

Root thread, 2026-08-29 — observed live again, and it masked another defect for most of an hour.

macos27's daemon PID 53167 started while the endpoint had no enrolment, failed closed, and recorded
launchd status 78. Enrolment then SUCCEEDED at 08:44 UTC — the refusal loop stopped and the process
began polling GET /agent/v1/policy/effective normally — yet the observation runtime was still never
started, because that same long-lived process had already returned from startup and nothing
re-attempts. Only 'sudo launchctl kickstart -k system/uk.brewmdm.daemon' gave a process that had run
startup after enrolment existed.

That is the enrol-then-assign ordering in AC3, reproduced without anyone arranging it, and it is the
ordinary operator sequence.

The masking cost is the part worth recording: while investigating BMA-0069 AC4, the absent socket was
initially attributable to EITHER this defect or to BMA-0069's fix not working. The two are only
separable by restarting the daemon first and re-measuring. Anyone testing a convergence or runtime-
surface behaviour on an endpoint whose daemon predates the state change is measuring this bug, not
theirs. Restart first, then measure.

AC2 remains the criterion that would have saved the time: the daemon was polling, updating
last_seen_at and looking healthy to the control plane while having started none of its runtime
surfaces, and nothing anywhere distinguished it from the healthy host.

Wave 79 design disposition. AC2 remains unimplemented. The frozen cross-repository design uses an authenticated current daemon runtime-surface status with closed states startup-retrying and surfaces-ready, control-plane migration number 170, an Owner device-detail projection, and a one-record durable macOS journal. It must not infer health from liveness or socket pathname. Implementation is parked because migration 170 would require a second schema drop-and-recreate beyond the single D1 batch, and the reporting agent cannot be released while D4 is blocked on missing deploy-key counterparts. Resume in a schema-authorised wave with protocol first, then control-plane schema/API, deploy, macOS reporter, release, and live enrol-then-assign proof.

Wave 80 live proof closes AC2 and AC3 under the corrected no-policy contract. Endpoint 1936e1f9-f507-40ef-8cfd-626fde4bf7c8 reported surfaces-ready at 2026-08-30T01:02:44.308Z after the same approved claim recovered from an active-name conflict and the old row was retired, with no daemon restart. After the required lifecycle sequence, fresh approved claim 9685d47e-1555-4e22-b3b7-3e8800090e5b again recovered from active-name conflict after exact retirement of 1936e1f9-f507-40ef-8cfd-626fde4bf7c8, without another restart, and completed as endpoint 2efa95c6-9bb3-4a2c-b6fb-e2a9d11be29e. Its durable control-plane projection became surfaces-ready at 2026-08-30T01:12:28.199Z and sudo lsof -U proved PID 62660 owned the command-observation socket. Because BMA-0069 defines no assigned policy as a legitimate converged state, the dependency transition no longer requires assigning a placeholder policy: claim completion itself made the endpoint usable and the retrying daemon started all runtime surfaces without human restart. Endpoint status and the authenticated control-plane journal distinguish startup-retrying from surfaces-ready.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Wave 80 proved bounded startup recovery twice on installed Release A, including same-claim recovery from a diagnosed active-name conflict without restart, and proved the endpoint/control-plane runtime-state journal advances to surfaces-ready.
<!-- SECTION:FINAL_SUMMARY:END -->
