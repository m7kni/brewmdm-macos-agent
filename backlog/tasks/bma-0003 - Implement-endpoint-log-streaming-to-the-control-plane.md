---
id: BMA-0003
title: Implement endpoint log streaming to the control plane
status: To Do
assignee: []
created_date: '2026-08-14 15:44'
updated_date: '2026-08-16 17:10'
labels:
  - observability
  - log-streaming
milestone: wave37
dependencies: []
references:
  - docs/history/issues/0043.md
ordinal: 3000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
## What this is

Feature request from Rob (2026-08-10): stream endpoint daemon logs to the control plane. Two horizons on one backend — initially a **temporary opt-in for diagnostics**, longer-term an **audit capability** — build the receiving side (durable retention, integrity, per-device attribution/query) so the audit path is not a rewrite later, even though the sending side starts as a short-lived opt-in.

## Why

Endpoint logs are readable only by being on the machine. Every diagnosis so far has meant SSH to a lab VM or inferring endpoint behaviour from control-plane request logs — which is how #39's silent failure survived as long as it did. Neither is available on a real fleet.

## Constraints that are not up for design

- The closed vocabulary stays closed: `component`/`event`/`stage`/`cause`/`disposition` records only, never free text, no paths/origins/credentials/manifest bytes/signature material/Homebrew package contents.
- Opt-in must be explicit, attributable to an Owner action, and visible on the device; the diagnostic mode must expire on its own.
- Failure to ship logs must never affect enrolment, inventory, containment or the update path — strictly out-of-band.
- No new privilege path, no new mach service — this is the daemon's work, not the root helper's or the companion's.

## Design is now frozen — wire format decided, protocol cut, both consumers repinned

Wave 31 landed `docs/endpoint-log-streaming.md` (`bf9d9b1`), freezing OTLP-logs closed-vocabulary mapping (wire format decided 2026-08-13, not reopened), endpoint-authoritative expiry, bounded durable buffering/drop accounting, signed immutable batch/receipt/replay boundaries, retention/query controls, and a shared session/origin with the existing reporting transport.

Protocol `f4fe5cdc34e95776251a5255013d8d83cedc80ba` (Wave 33) cuts the frozen contract: closed OTLP-log resource/record attributes, absolute-expiry configuration, durable outbox/loss-ledger and backpressure bounds in `endpoint-log-stream-limits.v1.json`, signed immutable batches, receipts/replay refusal, retention and query semantics — protocol CI `31805015358` passed 8/8. Both consumers repinned this exact revision: control-plane `c86d14c2ed99282768250c787dc68a68d8749ca1` (CI `31807240723`, 13/13) and macos-agent `a7adf4c2e4848499e0b89c07674cb36d671eb853` (CI `31807240569`, 7/7). This was contract/compilation proof only — **neither consumer reads the new log-streaming fields yet.**

## Correction: an earlier decision comment named the wrong protocol-cut membership

A 2026-08-14 decision comment said the next protocol revision would carry this issue plus macos-agent#42, control-plane#57 and macos-agent#55's diagnostics directive. **That was wrong** — #42 and control-plane#57 were already CLOSED/COMPLETED (2026-08-12 and 2026-08-10 respectively, delivered in waves 20 and 11); the "cluster" that motivated batching them had already dissolved and only this issue survived it. The stale membership had been carried forward through three wave goal files before being caught. The corrected — and now-executed — membership was: tap public-remote-host canonicalisation (a genuine Swift/Go decoder disagreement found in wave 32 review), this issue, and macos-agent#55. **macos-agent#56's script-authority envelope is deliberately excluded and takes its own later cut** — bundling it would hold observability work behind a script-execution security review.

## What's left — implementation, not design

Endpoint-side: capture, outbox, publication of OTLP log batches per the frozen contract. Control-plane side: ingestion, storage, query. Then live endpoint proof. None of this has started; the protocol groundwork is done.

Migrated from GitHub issue #43; full original at docs/history/issues/0043.md.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 Endpoint captures daemon log records into the durable bounded outbox per docs/endpoint-log-streaming.md and the frozen protocol contract in endpoint-log-stream-limits.v1.json.
- [ ] #2 Endpoint publishes signed OTLP log batches to the control plane over the shared reporting transport/session, respecting endpoint-authoritative opt-in expiry.
- [ ] #3 Control plane ingests, stores and exposes per-device query for received log batches, including receipt/replay handling per the signed contract.
- [ ] #4 Live endpoint proof: an opted-in endpoint's logs are visible via query on the control plane, and expiry/opt-out stops streaming without affecting enrolment, inventory, containment or the update path.
<!-- AC:END -->
