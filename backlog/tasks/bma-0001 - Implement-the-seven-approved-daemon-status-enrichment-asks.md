---
id: BMA-0001
title: Implement the seven approved daemon status enrichment asks
status: Done
assignee:
  - '@codex'
created_date: '2026-08-14 15:44'
updated_date: '2026-08-14 23:38'
labels:
  - companion-app
  - status-seam
milestone: wave36
dependencies: []
references:
  - docs/history/issues/0022.md
ordinal: 1000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
## What this is

Wave 8's BrewMDM.app companion redesign (`/Users/rob/repos/brewmdm/design/macos-agent-redesign/`, authoritative — `design/decisions.md` wins over everything else including the mockups) identified seven enrichment asks against the daemon status seam (`Sources/BrewMDMXPC/DaemonStatusXPC.swift`) and the companion app (`Sources/BrewMDMApp/`). All seven have a designed degraded form that already ships — "nothing in this specification requires a protocol change to ship" — so the app was never blocked; these seven asks are additive enrichment on top of a complete, shipped degraded design.

**Ownership: this is main-thread / macos-agent + protocol work, never control-plane.** A control-plane-scoped lane parked on this issue three times reading it as blocked on a protocol handoff — it never was; there is no control-plane surface in any of the seven asks, only `DaemonStatusXPC.swift`, `Sources/BrewMDMApp/`, and numeric bounds in `protocol/schema/companion-app-runtime-limits.v1.json`.

## Correction (2026-08-09): the original issue body was wrong

The first draft was written from the generic `templates/menu-bar-app/` design-system spec before the real BrewMDM handoff existed. It claimed the popover's first row was `Service — Reachable`, that per-entry installed state should be added to the XPC reply, that no icon mark had been picked, and that the contract had to be extended before views could be built. All four were wrong: there is no reachability row (connection derives from `snapshot == nil`); the actual gap is installed *version* strings, not installed-ness; the Bracket mark is chosen (still unshipped, pending commissioning); and the correct order is backend-first, app picks up after — not "extend the contract first".

## The seven asks, current status (Rob authorised all seven, 2026-08-10)

Each keeps its degraded form until it lands — that is a correct shipping state, not a stopgap, so none of this blocks the companion app shipping today.

1. **Operation journal on the seam.** Authorised. Needs a **daemon-minted opaque presentation identity** for history entries, and **frozen persistence semantics** for the bounded store. The existing remote `operationID` on the seam is an inconsistency with macos-agent#9 (which forbids exposing journal/remote-operation identifiers), not a precedent — resolve that explicitly as part of this ask, do not extend it. Bound proposed (not frozen): `operationHistoryEntryCount = 100`.
2. **Progress on the operation summary.** Authorised in principle, with a hard constraint: **never synthesise a fraction or ETA.** Homebrew's output is categorical, not fractional. Assess a closed **phase enum** if the categorical output genuinely distinguishes phases; if it does not, the indeterminate `ProgressView` is the final answer and this ask closes as not-implementable with that stated. No numeric bound applies to whichever form ships.
3. **Catalogue counts on the snapshot.** Authorised. The companion may hold a **bounded, expiring cache of a validated Owner catalogue response** — cache lifecycle and bound go in `companion-app-runtime-limits.v1.json` (proposed: 1 validated response, 900s max age). A count derived from a stale cache must present itself as stale, not as fact.
4. **Compliance reason.** Authorised as a **protocol + control-plane change**, verified 2026-08-10 against source: `BrewMDMDaemonComplianceState` (`Sources/BrewMDMXPC/DaemonStatusXPC.swift:24`) is a local XPC DTO fed only by `receipt.compliance` from the containment receipt, which the daemon cannot use to honestly infer a cause — `complianceStatus` is *sticky* (`internal/compliance/service.go:227`: non-compliant if the prior status was non-compliant OR the current outcome violates), so a device can be non-compliant from an execution hours earlier and the daemon's own just-submitted outcome would be a confident wrong answer. The reason vocabulary already exists (the 10-value closed `outcome` enum in `schema/homebrew-containment-report.v1.schema.json`) and the control plane already stores it (`device_homebrew_compliance_state.latest_outcome`) — what's missing is widening the hand-produced containment receipt (`internal/httpapi/agent_wave2_routes.go:236`) to carry it, which is a control-plane HTTP contract change in two repos, not a `brewmdm/protocol` change. The app must never invent a cause; where none is supplied, the degraded string ships.
5. **Administrator contact in policy.** Authorised as a new field on `EffectivePolicyV2` — nothing named `administratorContact` or equivalent exists anywhere today, verified by search. Deliberately **not** in the 2026-08-10 protocol batch: an "Email to IT" address the app shows a user is a social-engineering surface, so it must live in the **signed** policy payload, not the unsigned diagnostics document — that makes it a change to `effectivePolicySignedFrames` and the policy-signing path, the highest-blast-radius surface in the system, and it gets its own reviewed cut rather than riding along with two diagnostics changes.
6. **Installed version strings.** Authorised, and the data is already daemon-local (`HomebrewInventoryCollector`) — no new wire document, no server round trip. What's needed is a **numeric bound only** (list length + version-string byte cap) in `companion-app-runtime-limits.v1.json`, deliberately left out of the 2026-08-10 batch because the correct bound depends on the still-undesigned projection shape (every installed package vs. only policy-named ones). Proposed inventory (unfrozen): `installedVersionEntryCount = 20000`, `installedVersionStringBytes = 256`.
7. **Status transition log.** Authorised; proceed under defaults — app-local retained transitions (never daemon/XPC-exposed), bounds in the limits file. Proposed inventory (unfrozen): `statusTransitionEntryCount = 100`, `statusTransitionTextBytes = 512`.

## What has already shipped (do not re-do)

Six native UI increments landed on `main` with exact-SHA CI green: app-core slice (snapshot retention behind a staleness flag, verbatim `authority-contract-scope.md` edit, 940×640/860×560 window), native shell (state glyph, popover, `NavigationSplitView`), Software catalogue increment, Activity/Diagnostics increment (device identifier deliberately omitted — the seam exposes none and surfacing the daemon-owned enrolment binding would need a new XPC contract; substituting a bundle ID would fabricate identity), first-run five-step explanation (with a corrected "fixed read-only commands" sentence rather than the false "two commands" claim, since `HomebrewInventoryCollector.collect` actually runs four), and polish (enrolment code/expiry, VoiceOver, Overview states). None of these six increments delivers or claims any of the seven enrichment asks above.

## Sequencing

`decisions.md` governs: backend/server-side first, app picks it up after. Asks 1, 4 and 5 are lockstep protocol changes — **single-owner wiring passes, never parallel** — and so is ask 3's limits addition.

Migrated from GitHub issue #22; full original at docs/history/issues/0022.md.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 Ask 1 — operation journal on the seam, bound in companion-app-runtime-limits.v1.json, with the operationID / journal-exposure question resolved explicitly against macos-agent#9.
- [x] #2 Ask 2 — progress on the operation summary, able to express "unknown", with no synthesised value.
- [x] #3 Ask 3 — catalogue counts on the snapshot.
- [x] #4 Ask 4 — compliance reason where one can be honestly inferred; degraded string otherwise.
- [x] #5 Ask 5 — administrator contact in policy.
- [x] #6 Ask 6 — installed version strings reaching the app.
- [x] #7 Ask 7 — status transition log.
<!-- AC:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Wave 35: implement asks 1 and 3 on the daemon status seam, asks 6 and 7 for installed versions and app-local transitions, assess ask 2 without synthesising progress, then implement ask 5 only after the control-plane backend commits; serialize SwiftPM validation, run Scripts/check.sh and swift test --no-parallel, commit and push to main, and verify exact-SHA CI.

Wave 36 ask 4: after control-plane fd5ee9e landed the optional receipt outcome contract, accept the exact closed HomebrewContainmentOutcomeV1 in both receipt decoders; reject unknown values; clear to nil when the field is absent; propagate through the daemon status store, XPC snapshot and secure coding; render a deterministic reason only when supplied; preserve the existing degraded string otherwise; run focused tests, swift test --no-parallel, Scripts/check.sh, and exact-SHA CI.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
## Protocol half of asks 1, 3, 5, 6, 7 is cut (2026-08-14, assistant, not a wave)

protocol `a7e05730ce22121150627131c719d79f885b381d` (CI 31824917078 green) carries every protocol surface these five asks need. Batch document: `protocol/docs/protocol-batch-2026-08-14-companion-enrichment.md`. Both consumers repinned in lockstep: control-plane `8ccaca4e17bcb20b26e568bb594dc941714d2614` (CI 31825035695), macos-agent `2bc061ad0919a3428334674536ca850c31b84dfd` (CI 31825651114). Deployed and verified on stage.

**No acceptance criterion is ticked.** The cut unblocks implementation; it delivers none of it. Nothing in either consumer reads a new bound or the new payload member.

Bounds now in `companion-app-runtime-limits.v1.json`, frozen at the values this task proposed: `operationHistoryEntryCount` 100 (ask 1), `catalogueSnapshotCacheEntries` 1 and `catalogueSnapshotCacheMaxAgeSeconds` 900 (ask 3), `installedVersionEntryCount` 20000 and `installedVersionStringBytes` 256 (ask 6), `statusTransitionEntryCount` 100 and `statusTransitionTextBytes` 512 (ask 7).

### Correction: ask 5 does NOT touch the signing path

This task recorded that an administrator contact 'makes it a change to `effectivePolicySignedFrames` and the policy-signing path, the highest-blast-radius surface in the system'. **That was WRONG**, and it is worth keeping the framing because the belief was reasonable and it is what kept ask 5 out of an earlier batch: a signed field sounds like a signing change.

The ten effective-policy signature frames terminate at the canonical payload digest and length (`typescript/src/effective-policy.ts` `parseEffectivePolicySignedBytesV2`, frames 0-9). Payload members are therefore signed through `canonicalPayloadSha256` and never appear as frames. `administratorContact` went in as an optional closed member of the payload, `effectivePolicySignedFrames` stayed 10, and no signing or verification code changed. `vectors/valid/effective-policy-v2.json` is unchanged byte for byte including its signatures, which is the evidence.

Shape frozen as `{ "email": ... }` — a closed object, one required member, 254-byte cap in `effective-policy-limits.v1.json`, conservative ASCII grammar requiring at least two lowercase DNS labels. `displayName`, a URL, a telephone number and any per-device override were deliberately excluded as attacker-useful free text shown to a user with nothing requiring them; each can be added additively later.

### Still open on this task

Ask 2 (progress) needs an assessment of whether Homebrew's categorical output distinguishes phases before any enum can be cut; if it does not, it closes as not-implementable. Ask 4 is a control-plane HTTP receipt contract, not a `brewmdm/protocol` change, and was excluded on that basis.

## Wave 35 ask 2 assessment
Verdict: **not implementable; the existing indeterminate `ProgressView` is the final answer.** Mutation commands invoke plain `brew install`, `upgrade`, or `uninstall` without a structured event mode. The seven apparent progress categories are case-insensitive substring matches against human stdout/stderr, are deduplicated and sorted after exit, retain neither order nor current phase, and do not reach the daemon status seam while the command is running. Journal phases describe BrewMDM lifecycle, not Homebrew progress. A closed enum would scrape unstable prose and present retrospective categories as live state. No fraction, ETA, protocol cut, or repin is warranted. Assessment was source-backed; no real-device run was performed, and one would not establish a stable supported contract.

## Wave 35 ask 1 persistence decision
The daemon presentation-history store uses a private two-file recovery transaction rather than journal-first loss or history-first phantom semantics. A pending marker carries the exact pending journal envelope and daemon-minted opaque presentation entry; the canonical journal is replaced; history is applied idempotently; then the marker is cleared. Recovery applies history only when the canonical journal proves the journal commit landed, otherwise discards the marker. The final bounded history retains no remote/journal identifier or reversible mapping. This preserves committed operations across crashes without inventing phantom entries and does not change protocol, XPC authority, privilege, or Mach-service boundaries.

## Wave 35 landed validation

Source commit `4fdde49aa7fe204e3b92854b92e0345924fd5b9f` passed exact-SHA CI run `31843671700` with all seven jobs green. Local proof included `swift test --no-parallel`, the complete `Scripts/check.sh` gate, 38 journal tests including three crash boundaries and direct 101-write retention, verified-policy contact tests, secure status-XPC tests, daemon projection tests, and app view-model tests. The operation presentation marker stores the SHA-256 digest of the pending canonical journal envelope rather than duplicating the envelope bytes; recovery applies history only when the committed journal digest matches. Installed-version projections that exceed the generated count/string bounds degrade atomically to unavailable for the companion and do not fail primary inventory publication or expose partial results. The administrator contact is decoded only from verified canonical policy bytes matching the already-authorised enforcement context digest and revision. `effectivePolicySignedFrames` remains 10; signing, verification, protocol pins, and the protocol checkout were unchanged. No deployment, stage/host access, signed/notarised production build, or live/on-device UI proof was performed.

Wave 36 ask 4 landed at 82a0f8b2f813da6eb51597108e20243ef204b0d8. Both receipt decoders accept an absent additive outcome as nil, accept only HomebrewContainmentOutcomeV1, and reject unknown values. The daemon preserves the outcome through status storage and secure XPC coding; the app maps the closed enum through an exhaustive user-facing switch only for non-compliance and retains exactly "The daemon did not say why this Mac is not compliant." when absent. Root froze the ten reason strings as an ordinary internal presentation decision. Root review caught and test-first repaired an initial invariant that rejected compliant receipts carrying executed-contained. Focused suites, swift test --no-parallel, Scripts/check.sh, and exact-SHA CI run 31850886635 all passed. No protocol revision, repin, signing, verification, deployment, or on-device UI proof was performed.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Wave 35 landed asks 1, 3, 5, 6 and 7 at `4fdde49aa7fe204e3b92854b92e0345924fd5b9f` (exact-SHA CI `31843671700` green) and closed ask 2 as not implementable, retaining the indeterminate progress UI. Ask 4 remains deliberately unchecked for its own control-plane receipt-contract wave, so BMA-0001 remains In Progress.

Wave 36 completion: ask 4 is done at source SHA 82a0f8b2f813da6eb51597108e20243ef204b0d8, exact-SHA CI 31850886635 green. The optional closed containment outcome now reaches the companion through both decoders, daemon status, and XPC; absent data preserves the shipped degraded wording, and unknown values fail closed. With ask 2 previously closed as not implementable and asks 1, 3, 5, 6, and 7 already landed, all seven enrichment asks are resolved.
<!-- SECTION:FINAL_SUMMARY:END -->
