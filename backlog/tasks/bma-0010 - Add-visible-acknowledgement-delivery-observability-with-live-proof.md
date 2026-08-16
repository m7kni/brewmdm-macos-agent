---
id: BMA-0010
title: Add visible acknowledgement-delivery observability with live proof
status: To Do
assignee: []
created_date: '2026-08-14 15:44'
updated_date: '2026-08-16 21:04'
labels:
  - policy
  - observability
milestone: wave39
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
- [ ] #1 The `policy-converged` observability event, or an equivalent, is emitted when a running daemon takes a new revision, so this failure mode is visible in the log rather than only in the journal mtime — proven live on the lab endpoints, not just in source.
<!-- AC:END -->
