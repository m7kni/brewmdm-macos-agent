---
id: BMA-0010
title: Add visible acknowledgement-delivery observability with live proof
status: Done
assignee:
  - '@codex'
created_date: '2026-08-14 15:44'
updated_date: '2026-08-18 13:32'
labels:
  - policy
  - observability
milestone: wave40
dependencies: []
references:
  - docs/history/issues/0064.md
ordinal: 10000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
## What this is

The endpoint only emits a policy-application acknowledgement during **start-up convergence**. A policy revision delivered to an already-running daemon is fetched, trusted, written into `policy-trust-state.v2`, and reflected in the server's `policy_device_heads` — but **no acknowledgement is ever created for it**, and the acknowledgement journal is never touched. In normal long-running operation this means the acknowledgement feature never produces anything for real policy changes; it only ever appeared to work because every prior observation followed a restart. A second, related fact: after a restart the endpoint acknowledges only the revision it converges to — revisions delivered and superseded while it was running are skipped permanently.

Found 2026-08-13 proving control-plane#97's live acceptance (that issue's control-plane half is fixed; this is the remaining agent half), with live evidence from staging (`28fca08c3e4e4439bec68cbec78fa3cf31eb5506`): two endpoints, three policy revisions delivered to both, `policy-trust-state.v2` genuinely advancing on both, but the acknowledgement journal only moving on the endpoint that was restarted — and even then, only for the revision it converged to (revision 2 was skipped outright).

## This corrected two earlier beliefs

control-plane#97 had guessed either "a pending undelivered record suppresses new ones" or "an unchanged resulting document doesn't reach the accept boundary" to explain why revision 2 produced no acknowledgement. **Both were wrong** — a fully drained (`delivered:true`) journal still produced nothing for revisions 2 and 3, and the content-*different* revision 3 was ignored exactly like the content-identical revision 2. The sole discriminator was whether the daemon had restarted. Separately, pre-existing journals from an earlier database session did contain a revision-2 record, which reads as evidence revisions are normally acknowledged — that's misleading; it was produced by a restart during that earlier session, not by the revision itself.

## Fixed, with two live-proof course corrections along the way

Wave 28 (`16ae5e0`) added a policy refresh during otherwise-idle remote-operation worker cycles, using the same production `PolicyRefreshClient` and durable journal as startup convergence, with the frozen contract: **acknowledge the revision the endpoint converges to, not every revision delivered before it acted** — the control plane's separate delivery ledger already carries delivery facts. Exact-head CI passed 7/7.

**First live-proof attempt said this doesn't work — that verdict was WRONG and was retracted an hour later.** The first live test (8-13 minutes of observation) concluded the idle refresh "never acknowledges in production" because the 60-second policy poll always consumes the revision first, leaving nothing for the refresh to find. **That was wrong.** A longer observation showed the acknowledgement arriving 24m16s after delivery, with the daemon never restarting — the actual acceptance criterion, met. The proposed mechanism (the 60s poll starving the refresher) doesn't explain the real outcome and was explicitly not carried forward. Root cause of the ~5-cycle latency is still not established — `refresh()` runs at the head of every worker cycle, but the four refreshes before the one that succeeded passed with revision 5 already stored and did **not** acknowledge it, and why is not known. **Do not chase this with a timing change** — a slow acknowledgement is slow, not broken, and there's no live evidence to validate a cadence change against.

**A second correction, 2026-08-14: an earlier wave wrongly believed this issue's last box was blocked by a source fence.** Wave 31 parked the remaining observability item, reporting the log site lived inside a fenced file. **That conflated two different things**: the existing `policyConverged` event (in the fenced file, logged only on a policy *refresh's* `.accepted` branch — which is why the live acknowledgement produced no log line at all) is not where the acknowledgement itself happens. The acknowledgement happens in `Sources/BrewMDMReportingTransport/PolicyApplicationAcknowledgementReporter.swift`, which was **never fenced** — so the block was unnecessary and no work was actually lost.

## Delivered

Wave 33 (`a7adf4c2e4848499e0b89c07674cb36d671eb853`) logs the delivery outcome at the real acknowledgement boundary, `PolicyApplicationAcknowledgementReporter.deliver()`: one closed event per outcome — `acknowledgement-delivered` (valid receipt, durable mark), `acknowledgement-refused` (non-200 or invalid receipt), `acknowledgement-failed` (transport/encoding/session/journal failure). This also closes a related gap found along the way: `deliver()` previously swallowed every failure silently (`// This is intentionally best effort. The pending durable record is the retry source.`) — a non-200, bad receipt or transport error left no record delivery was even attempted, the exact "detected but not published" shape this programme has hit before. The defaulted `logger:` parameter changes no existing call site. Full repository gate and exact-head CI (`31807240569`, 7/7) both passed.

## What's left

**On-device proof only.** Both staging VMs (macos26, macos27) still run `0.3.27-wave28.16ae5e0`, which predates the Wave 33 logging change — no package with the new `acknowledgement-{delivered,refused,failed}` events has been built or installed, and no live behaviour of the new logging has been observed. This repo has standing authorisation to dispatch a signed test-variant build and hand-install it on lab endpoints to progress exactly this kind of blocker (comment 3 on this issue already did that once, for the underlying fix) — production still needs Rob's ceremony, but this on-device proof does not.

Migrated from GitHub issue #64; full original at docs/history/issues/0064.md.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 The `policy-converged` observability event, or an equivalent, is emitted when a running daemon takes a new revision, so this failure mode is visible in the log rather than only in the journal mtime — proven live on the lab endpoints, not just in source.
<!-- AC:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
1. Record both running daemon PIDs, revision-1 server ledger, trust-state and acknowledgement-journal baselines. 2. Activate a content-identical revision 2 through a fresh authenticated Owner API session without changing timing or restarting either daemon. 3. Observe through the established latency window for revision-2 delivery, a real server acknowledgement, durable journal movement and acknowledgement-delivered unified-log events; finish only from live evidence, otherwise park precisely.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Wave 39 live-proof baseline: stage held revision 1 and one delivery per endpoint, with zero application acknowledgements. macos26 PID 66619 and macos27 PID 68059 were already running; their acknowledgement journals had not changed since 2026-08-13. A fresh development-auth session returned 201 and activated content-identical baseline revision 2 at 2026-08-17T07:14:48.124846Z. No daemon restart or timing change is permitted during observation. macos27 fetched revision 2 first; macos26 remains on its revision-1 trust-state baseline at the current sample. Completion still requires server acknowledgement plus the new live delivery event.

Wave 39 final live result: NOT PROVEN. Revision 2 activated at 07:14:48.124846 UTC. macos27, without daemon restart, fetched and stored revision 2 at 07:15:01.941794; its PID stayed 68059 and it consumed 57 device-session challenges through 07:39:55.821576. At 07:40:12, 25m10s after delivery, policy_application_acknowledgements still contained zero rows, the local acknowledgement-journal mtime remained 2026-08-13-era baseline 1786662538, and /usr/bin/log show --info found zero acknowledgement-delivered, acknowledgement-refused or acknowledgement-failed records. macos26 PID 66619 never fetched revision 2: it consumed exactly three challenges ending 06:26:10.925889 and no later session, so its separate post-re-enrollment session stall is BMA-0028. No daemon restart or timing change was made. Concrete resume boundary: first resolve BMA-0028 for macos26; independently trace why macos27's normal running-daemon refresh path advanced policy trust without recording or attempting acknowledgement at the existing cadence, then repeat a fresh-revision proof with server row, durable journal movement and the --info unified-log event before checking AC #1.

Wave 40 source map: current source calls PolicyApplicationAcknowledgementReporter from PolicyRefreshClient after accepted or idempotent policy trust, and the long-running worker invokes policy convergence before operation polling. Durable enqueue precedes delivery. The smallest missing automated proof is production-shaped composition: drive one worker cycle with a fresh signed revision and assert trust advances, exactly one applied acknowledgement is journaled and delivered, the closed event is emitted, and an idempotent cycle deduplicates; a delivery/session failure must retain the pending journal record.

Live proof cannot be repeated truthfully while BMA-0028 is unresolved. The current lab endpoints run signed test package 0.3.28-wave38.a93f125-test with original PIDs 66619 and 68059; no acknowledgement event appeared in the prior 24-hour read. macos26 has no recovered session, and current source does not establish whether macos27's historical no-ack result came from composition, session, or build differences. No restart, cadence change, new revision, package, or endpoint mutation occurred in Wave 40.

## Wave 42 dependency check

BMA-0028 did not clear: current origin/main again has the security-blocked staged BMA-0003 set owning `main.swift` and `BrewMDMEnrollmentCustodian.swift`, so the session-recovery lane remained Parked without source or endpoint mutation. The production-shaped worker-to-reporter test and fresh live revision proof therefore remain ineligible.

Decision taken unattended: preserve the no-restart/cadence boundary and do not activate another revision, install a package or reinterpret the historical 25m10s negative result. Resume only after BMA-0028 proves recovered long-running session authority, then add the production-shaped composition test and repeat the exact live server-row, durable-journal and `--info` unified-log proof.

Wave 42 tracker-state commit 46676e7988bcf39cc2728750f0c8be5d21ccc463 is exact-head CI green: run 32110749625 completed successfully.

Wave 44 completion evidence. BMA-0028 first restored long-running session authority and both lab endpoints were upgraded from the signed/notarised test package. Before the acceptance revision, the live baseline at 2026-08-18T13:19:43Z recorded macos26 PID 22461, macos27 PID 65913, macos26 observation 92822961-a8c6-42f1-971e-85ba09c37ebe, macos27 observation 5e5c200e-2ce1-4874-bc34-c7b098a60e28, and macos26 acknowledgement-journal mtime/size 1787058843/861. Content-identical virtual revision 4 was activated at 2026-08-18T13:20:04.310680Z with no restart and no cadence change. macos26 received revision 4 at 13:20:06.756607Z and the server committed applied acknowledgement 9fdfba5e-3d3a-4ab3-92da-ab8c839b6b0c (occurred 13:20:06.917Z, received 13:20:07.038060Z). PID remained 22461; the durable journal advanced to mtime/size 1787059207/1133; /usr/bin/log show --info captured acknowledgement-delivered and event=policy-converged at local 06:20:07.128. Test commit cea020f9f905f0fde3b1147ae77afdb6485e0037 adds production-shaped worker composition coverage through the real PolicyRefreshClient and acknowledgement reporter: fresh delivery, second-cycle deduplication, and pending-journal retention after delivery failure. XcodeBuildMCP targeted tests passed 2/2; CodeRabbit used the m7kni plan and returned zero findings; Scripts/check.sh completed with EXIT=0; exact-SHA CI run 32142337733 completed success with all seven jobs green.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Parked after a real revision-2 live attempt failed to produce application acknowledgement evidence. macos27 took revision 2 without restart but produced no server row, journal movement or delivery/refusal/failure event through 25m10s; macos26 never reacquired post-enrollment session authority and is tracked as BMA-0028. Timing and daemon processes were deliberately unchanged.

Wave 40 leaves BMA-0010 Parked behind BMA-0028 session recovery and a production-shaped worker-to-reporter test. Current source contains the acknowledgement boundary, but no new live server row, durable journal movement, or closed-vocabulary acknowledgement event was proven. Resume only after session recovery, then activate a fresh revision without restarting or changing cadence and require all three live evidence surfaces.

Wave 42 left BMA-0010 Parked behind BMA-0028. No new revision, restart, timing change, package or endpoint mutation occurred; the prior negative live result remains evidence, not a cadence-fix mandate.

Done in Wave 44 at cea020f9f905f0fde3b1147ae77afdb6485e0037. A running daemon accepted virtual revision 4 without restart or cadence change, emitted both acknowledgement-delivered and policy-converged through /usr/bin/log show --info, advanced its durable journal, and committed server acknowledgement 9fdfba5e-3d3a-4ab3-92da-ab8c839b6b0c while PID 22461 remained unchanged. Production-shaped worker composition tests now pin delivery, idempotent deduplication, and failure retention. Full repository gate EXIT=0 and exact-SHA CI 32142337733 passed all seven jobs.
<!-- SECTION:FINAL_SUMMARY:END -->
