---
id: BMA-0013
title: >-
  Implement enrolment and device-session transport, and fix the poll/session
  timing collision
status: Done
assignee: []
created_date: '2026-08-14 15:50'
labels:
  - historical
dependencies: []
ordinal: 13000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
## What and why

Shipped `BrewMDMEnrollmentTransport`, an in-memory interactive claim/preapproval/completion enrollment flow against the control-plane claim ceremony, then fixed two related device-session bugs: a cached-session credential that wedged operation transport instead of refreshing on expiry, and an endpoint-update poll interval that raced its own session's expiry by construction.

## Architectural decisions (with reasons)

- Preapproval ambiguity (cancellation/transport ambiguity after dispatch) is a distinct fixed `preapproval-outcome-unknown` state, not treated as replay-safe, because preapproval has no idempotency key and consumes its challenge. Completion ambiguity, by contrast, retains and resends the exact same proof bytes and idempotency key on retry, because server replay is keyed by the original idempotency key — generating a fresh key after challenge consumption is not recovery and may correctly fail `invalid-state`.
- Claim secret and every transient proof/session value are redacted/zeroized and never enter diagnostics, reflection, callbacks, or public results; capability state is linearizable (at most one in-flight action per pending capability) across all `Sendable` copies.
- `verificationURI` must use the configured trusted origin and the exact returned locator code — presentation-only, it cannot redirect the user to an arbitrary HTTPS origin.
- The device-session credential is invalidated/reminted on 401 instead of being blindly reused, with invalidation scoped to the specific credential — this prevents a late 401 from clearing a *newer* session while concurrent callers share one bounded remint, avoiding both a remint storm and a stale-401 race clobbering a session another caller already refreshed. Inventory/containment clients now invalidate-and-retry on 401 without recollecting payload.
- The endpoint-update poll no longer sleeps for exactly the session idle lifetime — confirmed on real hardware via A/B that resolve now succeeds on first attempt with no 401.

## Corrections (framing intact)

- The enrollment design was initially believed to require protocol v0.3 `decodeEnrollmentTransport` for the `interactive-claim-created` response — this was WRONG. The live decoder requires `proofKind`, while the live application response deliberately omits that field, so decoding fails. The truth: a local application-only validator decodes `interactive-claim-created`, and `DeviceAuthenticationSignedEnvelopeV1` is built locally from that response plus a locally fixed `.enrollmentKeyPossession` proof kind.
- Claim ID, reserved device ID, and key ID were initially assumed to be caller-pre-retained values — this was WRONG; they are server-minted and cannot equal pre-retained expected IDs. Trust is established only after exact HTTPS transport and strict response validation of the created response.
- An earlier design draft implied the live nested `device-session` (issued-session shape) carried richer nested identity fields — this was WRONG. It has exactly seven keys and no organization/claim/device/key/session ID fields.
- It was believed session reacquisition after a 401 would naturally obtain a fresh session — this was WRONG. `BrewMDMEnrollmentCustodian.acquireSession()` returned the exact same rejected cached session, wedging every subsequent request. Root cause: operation-stream authority intentionally never touches `device_sessions.last_seen_at`, so the 300-second idle lifetime expires naturally and silently.

## Traps and false-pass mechanisms

- The session-wedge bug's 401 was classified by the stream as `invalidResponse` (not a transport failure), so neither long-poll fallback nor session invalidation/remint ever fired — a 401 needs its own classification, distinct from framing/protocol errors and from connection-availability failures.
- The poll/session-timing race was invisible before diagnostics: a lost race produced nothing in the log at all (the endpoint reads as merely idle); a won race produced a 401-then-reauth-then-200 pair that reads exactly like routine token refresh in the server log. Both readings masked the real defect for an extended period.
- Explicit instruction preserved: "Do not fix this by widening the retry" — the retry is what was masking the bug; re-authenticating on 401 and trying again papers over a cadence that is wrong by construction.

## Negative results

- No live enrollment was performed or claimed for the enrollment-transport slice; control-plane #24's human owner-passkey/recovery-custody ceremony was unavailable, and fixtures/library conformance were deliberately not substituted for it.
- `device_sessions` accumulates without bound — 2946 rows for a two-device lab, only 12 not already idle-expired, and nothing reaps them (`status` only moves to `revoked` when the whole device authority is revoked). Deliberately not folded into the poll/session fix; left as its own decision.
- The originally-motivating "gap between a successful resolve and the package request" had not recurred since the diagnostic build, because the poll was now failing earlier, at the session stage — that residual defect became a separate issue (#47).

## Non-guessable specifics

- Protocol pinned at exact v0.3.0 commit `c4671993c99d75dbce4402a9beb8ce479d5a5f9c`; enrollment idle expiry exactly `enrolledAt + 300 seconds`, absolute expiry exactly `enrolledAt + 900 seconds`.
- Observed device-session idle lifetime was exactly 300 seconds after session issuance in live evidence (`idle_expires_at` 10 minutes before `absolute_expires_at`). The session-wedge fix required no protocol/pin change, no privilege change, no helper/Mach-service change, no OS-version branch, and no credential export.
- `assignmentPollIntervalFloorSeconds` (`protocol/schema/endpoint-update-rollout-limits.v1.json`) = 300; `deviceSessionIdleLifetimeSeconds` (`protocol/schema/device-authentication-limits.v2.json`) = 300; `deviceSessionIdleTouchIntervalSeconds` = 60. The two 300-second constants being equal was the entire defect. Built as `0.3.19-wave8.2ac1aef-test`, CI run `31387256114`.

Condensed from GitHub issues #6, #16, #46; originals at docs/history/issues/NNNN.md.
<!-- SECTION:DESCRIPTION:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Shipped `BrewMDMEnrollmentTransport` (in-memory interactive claim/preapproval/completion flow), fixed a cached-session credential that wedged operation transport instead of reminting on 401, and fixed the endpoint-update poll interval racing its own device session's idle lifetime. From GitHub issues #6, #16, #46.
<!-- SECTION:FINAL_SUMMARY:END -->
