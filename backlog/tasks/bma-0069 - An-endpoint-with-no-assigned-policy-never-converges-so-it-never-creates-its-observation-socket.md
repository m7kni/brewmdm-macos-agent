---
id: BMA-0069
title: >-
  An endpoint with no assigned policy never converges, so it never creates its
  observation socket
status: Done
assignee:
  - '@codex'
created_date: '2026-08-28 18:51'
updated_date: '2026-08-30 08:02'
labels:
  - bug
  - daemon
dependencies: []
priority: high
type: bug
ordinal: 76000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Verified end to end on stage 2026-08-28 by the root thread, on a freshly installed and freshly enrolled macos26 running 0.3.44.

The complete chain, every link measured:
1. brewfiles holds 0 rows on stage, so no effective policy exists for any endpoint.
2. GET /agent/v1/policy/effective returns 404 on EVERY poll, for both endpoints. Ten 404s in an eight-minute sample, across device a47208e2 (macos26) and 5ca3babd (macos27).
3. The daemon maps that to PolicyRefreshError.unavailable, which BrewMDMDaemonPolicyConvergence.refreshAttempt turns into .retryableFailure(.policyTrustUnavailable). It retries with backoff, forever.
4. The daemon logs event=policy-reconciliation-refused cause=policy-trust-unavailable and event=convergence-blocked cause=policy-trust-unavailable.
5. Convergence never succeeds, so the observation socket at /private/var/db/brewmdm-runtime/command-observation.v1.sock is NEVER CREATED. On the freshly installed macos26 the runtime directory exists and is empty.
6. With no observation socket, containment endpoint logs have nowhere to be delivered, and event=containment-endpoint-log-loss fires about twice per 60-second containment cycle.

THE QUESTION THIS TASK MUST SETTLE. Is 'this endpoint has no assigned policy' an ERROR or a legitimate steady state? Right now the agent treats it as a retryable failure and blocks convergence indefinitely. A defensible alternative is that an endpoint with no policy should converge to 'nothing to enforce' - create its runtime surfaces, deliver its logs, report inventory - and simply apply an empty desired state. A fleet where an unassigned machine is permanently non-functional and permanently emitting errors is hard to defend, and it is the state stage has been in since the database was dropped.

Note the control-plane half is part of the decision: a 404 is a reasonable response to 'no policy assigned' only if the consumer treats it as an empty result rather than an outage. If the answer is that no-policy is legitimate, the contract should probably say so explicitly rather than leaving it to a status code.

Consequence for other work, recorded so it is not re-derived: this blocks BMA-0041's installed-runtime proof. The 0.3.44 repair cannot be evaluated on a host that never creates the socket, so the repair is currently UNPROVEN, not DISPROVEN.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 Whether an endpoint with no assigned policy is an error state or a legitimate converged state is decided and the reasoning recorded
- [x] #2 The agent's behaviour matches that decision rather than retrying policy trust forever
- [x] #3 The protocol or API contract states what a consumer must do when no policy is assigned, rather than leaving it implicit in a 404
- [x] #4 Proven live on stage: a freshly enrolled endpoint with no assigned policy reaches its decided steady state, and its observation socket state matches that decision
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [x] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Wave 77 Lane A: decide the no-policy steady-state contract from current API and daemon semantics, record the reasoning, add a failing regression, implement the narrowest contract-consistent agent/API behavior, and run focused checks. Root owns tracker finalization, commits, CI, and any live host proof.

Wave 79 live-failure repair: retain the converged no-policy decision, remove any downstream policy-existence gate on runtime surfaces, emit an explicit decline or degraded signal if a runtime surface is not started, add fail-first startup coverage, then root proves a freshly enrolled policy-less macos27 after installing the authorised package.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Wave 77 source disposition, 2026-08-28. Decision: an authenticated effective-policy 404 is the explicit no-assignment signal and a legitimate empty desired state. Only that 404 maps to no-policy-assigned; 503, malformed or unauthenticated responses, authority changes and corrupt state remain fail-closed. The daemon maps no-policy-assigned to converged, and the control-plane route records the consumer contract. Focused tests passed (18 policy-refresh, 6 convergence, and internal/httpapi), CodeRabbit completed on the m7kni plan with one minor test-name correction, and the complete Scripts/check.sh gate ended complete repository gate passed. AC1-AC3 and the repository DoD are proven. AC4 is unproven because no release or deploy is authorised: macos26 still runs 0.3.44, which predates this repair. Resume after an authorised signed package is installed on macos26; require policy-less convergence and the observation socket, without touching macos27.

Root thread, 2026-08-28 — LIVE INVESTIGATION. AC4 still open, and the mechanism wave 77 recorded is INCOMPLETE. Two corrections and one new defect below.

CORRECTION 1 — the socket path checked in waves 75–77 does not exist and never did.
The real path is /private/var/db/brewmdm-runtime/command-observation.v1.sock, from
Sources/BrewMDMReportingTransport/BrewCommandObservationV1.swift:8. Waves 75–77 (and the root thread)
checked /var/run/brewmdm/, which is absent on both hosts. The conclusion 'macos26 has no socket'
happened to be right; the evidence for it was not. macos27 has had a socket at the real path since
27 Aug 13:24.

CORRECTION 2 — 'no socket causes containment-endpoint-log-loss' is WRONG.
macos27 HAS the socket and wave 76 still measured 20 log-loss events on it in ten minutes. Socket
presence and log loss are independent. Any plan that expects the socket to fix log loss is chasing
the wrong defect; that belongs to BMA-0003.02 / BMA-0041.

WHAT ACTUALLY CREATES THE SOCKET. The daemon binds it, not a separate service:
Sources/BrewMDMDaemon/main.swift:267-279 starts BrewCommandObservationRuntime, whose factory calls
BrewCommandObservationSocket() (bind at BrewCommandObservationRuntime.swift:40). There is NO launchd
job for brewmdm-command-observer and there is no plist for one — Launchd/ ships exactly five
(daemon, apply, containment, root-helper, user-agent). The observer binary is staged, signed and
installed but nothing ever execs it. That is deliberate-looking rather than broken: the daemon owns
the socket. Do not 'fix' it by adding a plist without settling what the observer binary is for.

THE CHAIN, NOW VERIFIED END TO END:
  brewfiles empty -> GET /agent/v1/policy/effective 404 -> daemon startup fails closed in the
  do/catch at main.swift:246 (statusStore .failedClosed; return) BEFORE reaching line 267 -> the
  observation task never starts -> the socket is never bound.

PROOF, on stage today with the wave 77 control-plane deployed:
1. Created a no-op Brewfile c244e523-84e8-4889-9732-bda9c8a597aa via POST /api/v1/brewfiles,
   authoritative=false, source is two comment lines so it parses to ZERO entries, targetDeviceId
   a47208e2 (macos26) only. Activated it: POST /api/v1/brewfiles/{id}/activate with
   expectedRevision 0 and an Idempotency-Key, HTTP 200, policy revision 1.
   Compile(false) with zero entries yields admission=open and empty required/allowed
   (internal/brewfile/brewfile.go:72-100), so NO package is installed or removed on any host.
2. Control-plane logs then show macos26 (a47208e2) getting 200 on /agent/v1/policy/effective and
   macos27 (5ca3babd) still getting 404. macos27 stays the untouched reference.
3. The socket did NOT appear for the next ~6 minutes, over at least six 200 polls.
4. sudo launchctl kickstart -k system/uk.brewmdm.daemon -> the socket appeared within 45 seconds:
   srw-rw-rw- brewmdm:brewmdm /private/var/db/brewmdm-runtime/command-observation.v1.sock, 14:15.

NEW DEFECT, and it is the important half: THE DAEMON DOES NOT RECOVER WITHOUT A RESTART.
Assigning the policy was not enough. The startup failure at main.swift:246 is terminal for the
process — it returns, so every later task (observation socket, inventory, device facts, endpoint-log
stream, endpoint update) is never started, and nothing re-attempts. An endpoint enrolled before a
policy exists stays half-dead indefinitely, while still polling and still looking alive to the
control plane. Wave 77's fix maps 404 to .converged, which stops the retry loop, but it does not
address a daemon that has already failed closed. AC4 should not be checked on a build that only
handles the fresh-start case; the ordering case (enrol, then assign) needs its own proof.

AC4 remains UNCHECKED. What is proven: with a policy assigned and a restart, macos26 binds the
socket. What is NOT proven: that a freshly enrolled endpoint with NO policy reaches a converged
steady state and creates its socket, which is what AC4 actually asks and what release
0.3.45-wave77.e519499 exists to test.

Wave 78 installed-runtime boundary — 2026-08-29

The authorised 0.3.45-wave77 package was installed only on macos27, which still had no assigned policy. The first install failed at service-account-removal/readbackFailed; the retry succeeded, the receipt reported 0.3.45-wave77.e519499-test, the daemon was running, and sudo lsof -U proved the daemon owned /private/var/db/brewmdm-runtime/command-observation.v1.sock while effective-policy remained the no-assignment 404 shape. This is positive installed-runtime evidence for fresh startup under no policy.

AC4 remains unchecked because its complete contract requires a freshly enrolled endpoint and the later controlled lifecycle could not establish that state: both uninstalls failed, and the reinstall failed and rolled back. macos27 ended without a running daemon or listener. Resume after BMA-0056 restores a convergent install/uninstall path; freshly enrol macos27 with no policy, then require no-policy convergence and descriptor-owned socket state without a manual restart.

Root thread, 2026-08-29 — AC4 TESTED LIVE AND IT FAILS. The wave 77 fix does not satisfy it.

This is the exact experiment AC4 asks for, and wave 78 said it could not establish the state. It is
established now, and the answer is negative.

SETUP, all verified:
- macos27 runs 0.3.45-wave77.e519499-test, the package that contains the noPolicyAssigned ->
  .converged mapping (PolicyRefreshClient maps a 404 to .noPolicyAssigned;
  BrewMDMDaemonPolicyConvergence maps that to .converged).
- macos27 was reinstalled and re-enrolled FRESH today as endpoint dfdcc0a5-2e19-4d2c-938b-
  422c1ecdec9e. Its state directory carried no prior binding.
- macos27 has NO assigned policy. Control-plane logs show a clean 404 on every
  GET /agent/v1/policy/effective poll for dfdcc0a5.
- The daemon was then restarted with launchctl kickstart -k, so startup ran fresh AFTER enrolment
  succeeded. New PID 53451. That removes BMA-0071's failed-closed-at-startup confound.

RESULT: no listener, and no error either. sudo lsof -U returns nothing for
/private/var/db/brewmdm-runtime/command-observation.v1.sock; the runtime directory is empty; and a
unified-log read over the last four minutes, predicate subsystem BEGINSWITH uk.brewmdm, prints
NOTHING at all for the new process — no commandObservationSocketBindFailed, no convergence event, no error. It is silent.

CONTROL, measured in the same minutes: macos26 has an assigned policy (no-op Brewfile c244e523), gets
200 on the same route, and brewmdmd PID 48379 holds fd 8 bound to that exact socket path.

So: policy assigned -> socket bound. No policy assigned, with the fix installed, freshly enrolled,
freshly started -> no socket, silently. Mapping the 404 to .converged stops the retry loop, which is
real progress, but it does not make the daemon create its runtime surfaces. Something downstream of
the convergence decision still gates socket creation on a policy existing, or startup still returns
before Sources/BrewMDMDaemon/main.swift:267 for a different reason. AC4 stays UNCHECKED.

CORRECTION to the wave 78 report. It recorded a 'narrow positive observation' — that after the retry
install, macos27 had a running daemon and a listener proven by lsof 'while the endpoint still had no
assigned policy'. That observation cannot be reproduced on a freshly enrolled endpoint, which is the
state AC4 actually specifies and which the report itself said it never reached. Whatever was
observed, it does not generalise to the fresh case. Do not treat it as partial credit for AC4.

NEXT STEP for whoever picks this up: instrument or read the startup path to find what silently
prevents the observation task from running when the policy refresh returns .converged with an empty
desired state. The silence is itself a defect — a daemon that decides not to create its runtime
surfaces must say so.

Wave 79 source landed in macOS-agent 3cfc2b2. The startup decision now explicitly maps no-policy convergence into runtime-surface startup and emits actionable diagnostics when command-observation handoff is declined. The complete local just check passed and CodeRabbit returned zero findings. Installed proof remains unproven: authorised test release run 33267653799 failed before the release gate because the private protocol and agent-core deploy-key secrets have no registered public-key counterparts, so no package exists. Resume after read-only deploy-key restoration authority, rerun the existing dispatch, install only on macos27, restart the daemon, and prove the listener with sudo lsof -U.

Root thread re-verified AC4 live on 2026-08-29T19:06Z, after wave 79, on the UNCHANGED installed package. macos27 runs 0.3.45-wave77.e519499 with endpoint 30dc7f4c active and no assigned policy; sudo lsof -U shows brewmdmd PID 58347 holding only its distnoted socket and NO listener on command-observation.v1.sock, and /private/var/db/brewmdm-runtime/ is empty - the socket file itself was never created. The control is macos26 on 0.3.44 with endpoint 287fdcab and an assigned policy: brewmdmd PID 24957 holds fd 7u bound to /private/var/db/brewmdm-runtime/command-observation.v1.sock, mode srw-rw-rw- brewmdm:brewmdm. Same binary family, same minutes, policy is the only difference.

So AC4 still fails and the A/B is intact and reproducible. The wave 79 source repair at 3cfc2b2 is not disproven - it is untested, because no package carrying it was ever built. See BMA-0073 for why the build failed. Resume by installing a package built from a main SHA containing 3cfc2b2 on macos27 ONLY, restarting the daemon, and re-running exactly the lsof and runtime-dir checks above.

UNBLOCKED 2026-08-29T19:40Z. BMA-0073 is resolved: the three deleted CI deploy keys were restored and both macos-agent (run 33270555173, all eight jobs) and agent-core (run 33097453133, all five jobs) are green again. The build-infrastructure blocker named in the note above is gone. This task no longer waits on credentials - it waits only on its own dependency chain, and wave 80 commissions it.

Wave 80 AC4 live proof. Release A package 0.3.47-wave80.c3e8031-test was installed and macos27 was freshly enrolled with no assigned policy as endpoint 2efa95c6-9bb3-4a2c-b6fb-e2a9d11be29e. After the required daemon restart and ordinary claim completion, brewmdm status reported enrolled, sudo lsof -U showed brewmdmd PID 62660 holding fd 9u on /private/var/db/brewmdm-runtime/command-observation.v1.sock, and the control plane recorded device_runtime_surface_status state surfaces-ready at 2026-08-30T01:12:28.199Z. In the same run macos26 retained its targeted non-authoritative brew hello policy and its listener, while macos27 remained policyless. The freshly enrolled no-policy endpoint therefore reaches the decided steady state and binds the real socket.

ROOT THREAD RE-VERIFICATION 2026-08-30, independent of the wave. AC4 genuinely passes now. macos27 runs 0.3.47-wave80.c3e8031, endpoint 2efa95c6 active, NO assigned policy, and sudo lsof -U shows brewmdmd PID 62660 owning fd 9u on /private/var/db/brewmdm-runtime/command-observation.v1.sock. macos26 PID 56112 holds fd 7u on the same path. The single Brewfile e824ed30 is non-authoritative and targets macos26 (ebdcb8c4) only, so the A/B is intact and macos27 reached its runtime surfaces with no policy at all. This is the criterion that failed live in wave 78 and again in wave 79.

Second, independent confirmation from a different direction: macos27 submitted inventory observations for the FIRST TIME EVER - 0c241cde at 01:02 and f2df02b1 at 01:12, both projection_outcome=baseline. Before this it had never submitted any, because it never converged. Inventory arriving at all is evidence the convergence path now completes on a policyless endpoint.

ONE THING THAT WILL LOOK WRONG TO THE NEXT WAVE AND IS NOT. macos27 reports the formula hello in device_homebrew_inventory_current_packages, which is also the formula in macos26 policy. That is NOT a policy application and does not break the A/B. brew list on macos27 shows hello is present locally; both its observations are baseline with zero package-change rows; and there is no Brewfile targeting it. It is pre-existing local state that macos27 has never been able to report before. Inventory is an observation of the host, not a record of what policy put there.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Wave 80 installed the landed repair and proved the no-policy contract live on freshly enrolled macos27 with a real lsof listener and a surfaces-ready control-plane projection.
<!-- SECTION:FINAL_SUMMARY:END -->
