---
id: BMA-0011
title: 'Build native Homebrew inventory collection, reporting and change detection'
status: Done
assignee: []
created_date: '2026-08-14 15:50'
updated_date: '2026-08-14 15:56'
labels:
  - historical
dependencies: []
ordinal: 11000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
<!-- SECTION:DESCRIPTION:BEGIN -->
## What and why

Shipped the full native-inventory pipeline for macos-agent: a bounded, deterministic Homebrew inventory collector; a read-only host-capability survey; a one-shot authenticated inventory-reporting transport; a periodic scan that detects out-of-band Homebrew changes and republishes; formula-licence collection; and a fix for a health-signal bug that made healthy publication read as broken. All of it is library-only in these slices — no daemon, network-listening, enrollment or privilege surface was added beyond what each issue explicitly shipped.

## Architectural decisions (with reasons)

- The sole production executable is the fixed path `/opt/homebrew/bin/brew` — never a CLI flag, environment variable, config file, `PATH` lookup, shell, or user-controlled argument. Reason: any caller-influenced executable selection is a substitution/tamper vector.
- Native `/opt/homebrew/bin/brew` is the sole production executable authority; Workbrew is secondary compatibility evidence only and must never become a selectable wrapper — because only two clean VMs gave genuine native-Homebrew evidence, while both managed laptops have native Homebrew wrapper-blocked by Workbrew.
- Never recollect inventory between retry attempts — retain and resend the exact same encoded/verified bytes so server replay returns the original receipt; no retry changes `collectedAt` or body bytes.
- Change detection uses a periodic stable-state filesystem scan, not FSEvents/vnode delivery, chosen deliberately rather than as a stopgap: event delivery can coalesce, drop, or invalidate and would still require reconciliation.
- A licence value exceeding the protocol bound is refused with a typed cause rather than truncated, because silently truncating an SPDX expression changes its legal meaning.
- Publication health is now derived per-artifact (snapshot vs. secondary artefacts such as dependency-edges/custom-attributes) instead of conflated, and publication became change-triggered rather than continuous.

## Corrections (framing intact)

- The first pushed commit for the collector passed the complete local gate and every review, but live validation failed before any inventory command ran — this was believed to be a source defect and was WRONG. The real cause was that `brewmdm/protocol` had gone private, so anonymous HTTPS SwiftPM resolution 401'd. Fix: one repo-scoped read-only deploy key on `brewmdm/protocol` (private half stored only as the `BREWMDM_PROTOCOL_DEPLOY_KEY` Actions secret in `brewmdm/macos-agent`), plus a job-local SwiftPM mirror.
- A live change-detection attempt (2026-08-09) correctly detected the change but every publication failed with HTTP 401 and the inventory head never advanced. This looked like a scan-detection defect and was WRONG — the true cause was `BrewMDMEnrollmentCustodian.acquireSession()` returning the same rejected cached session without invalidating or checking expiry (fixed separately as #16). Detection and authenticated publication had to be proven as genuinely separate capabilities.
- The issue-#59 acceptance criterion — "database heads keep advancing with fresh observation IDs across at least three consecutive cycles" — was WRONG, and a genuinely correct fix *fails* it. It was written from observing the broken build, where the daemon believed publication had failed and kept uselessly retrying every ~60s, producing continuously-advancing heads that looked healthy but were the bug. Under the real fix, publication is change-triggered: an unchanged fleet has static heads, and that is correct. Lesson recorded verbatim: "an acceptance criterion derived from observing broken behaviour encodes the bug." Downstream, a later wave's live-verification lane had to be told in writing to disregard `brewmdm status` and judge convergence from the database instead.
- Apparent unreachability of the two capability-survey VMs during part of the research was believed to be an expired Tailscale SSH check — WRONG. It was a LAN/power-state issue: neither VM hostname was a currently-registered Tailscale peer at the time, each resolved only to a stale LAN address.

## Traps and false-pass mechanisms

- CI queued indefinitely because a workflow used runner label `macos-26-arm64`, which does not exist — the correct GitHub Actions label for Apple Silicon macOS 26 is `macos-26`.
- Both native-validation VMs have Command Line Tools only, not full Xcode, so they cannot compile XCTest (and macOS 26 also lacks Swift Testing) — `swift test --disable-xctest --filter` still tries to compile unavailable test targets. Live proof instead used `git archive` from the exact source SHA plus one ephemeral, uncommitted executable validation target importing the production libraries directly.
- On the clean VMs, noninteractive SSH's `PATH` does not resolve bare `brew` even though the fixed absolute path executes successfully — confirms production code must never rely on login-shell `PATH`.
- A daemon restart independently triggers a startup inventory publication, so "restart then check for publication" is a false pass for change-detection testing — every live proof had to avoid restarting the daemon and confirm PID/launchd run count were unchanged throughout.
- `catalogue_metadata` is policy projection, not installed-package proof — not valid evidence of a real change. Only a later observation ID with `collected_at` after the real mutation, plus the exact `device_homebrew_inventory_package_changes` row, count as valid proof.
- `brewmdm status` reporting `converging` is not sufficient evidence a fix works — the #59 bug is precisely a health signal disagreeing with reality, so verifying a fix by reading that same status surface proves nothing; verification needs an independent source (database heads/observation IDs).
- The fixed Caskroom `.metadata` entry is excluded from the state that must converge with uploaded inventory, but only after first being counted against generated scan limits — otherwise cask convergence and boundary/limit tests conflict.

## Negative results and scope boundaries

- Workbrew is a non-authoritative compatibility observation only — no Workbrew support claim, discovery authority, or selectable wrapper was introduced.
- On both of the operator's managed laptops, direct `/opt/homebrew/bin/brew` execution is wrapper-blocked (normally and under a scrubbed environment) — native execution could only be validated on the two dedicated clean VMs.
- Change detection proves eventual persistent install/remove and version-directory changes only — it does NOT claim capture of a complete install-and-remove between scans, same-version reinstalls, link/unlink, pin/unpin, `brew update`, or catalogue/source-version-only changes.
- Formula licence collection needed no additional `brew` subprocess — `license` was already present in the existing `brew info --json=v2 --installed` payload being parsed.
- The #59 investigation directly surfaced #60 as an unrelated, independently real defect and explicitly told it apart — the corrected understanding of "false failure signal" must not cause future genuine failures to be dismissed as the known bug.

## Non-guessable specifics

- Collector bounds: inventory stdout max 64 MiB, version stdout max 64 KiB, stderr max 64 KiB per command; inventory timeout 120s, version timeout 15s; each command runs in its own process group, terminated then killed after a 5s grace window, descriptors drained/closed, child reaped before returning.
- Hostile-source preflight rejects invalid UTF-8, duplicate decoded member names, JSON nesting over 64, more than 1,000,000 JSON nodes, and source strings over 1 MiB, done before `JSONDecoder` can exhibit last-key-wins behavior on duplicate keys.
- Every new BrewMDM repository is private by default until a separate, project-wide public-release gate (Rob's direct instruction, superseding an earlier assumption that Apache-licensed repos should be public).
- Report transport bounds: identity/report body max 4,194,304 bytes; non-inventory requests and every HTTP response capped at 8,192 bytes; request timeout 30s, resource timeout 60s. Retry only transport failures, 429, or 503; full-jitter exponential backoff, 5s base, 15-minute cap, at most five upload attempts total (every request including 401/429/503/ambiguous counts). One report permits at most three credential-acquisition cycles, each with at most one challenge request and one session-completion request. On the first upload 401, discard the credential and retry once with a new challenge/session and new idempotency key; a second 401 is terminal. `Idempotency-Key` is a fresh printable 16-128 byte value generated per session acquisition. If the authentication-session response is lost, never replay its idempotency key (replay returns `credentialState: "not-reissued"` with no secret) — start a fresh challenge with a new key instead. Bearer/signature/challenge/idempotency-key material is never persisted, logged, encoded, reflected, or placed in an error.
- Change-scan interval `inventoryChangeScanIntervalSeconds` = 60, single-sourced in `schema/daemon-runtime-limits.v1.json`, consumed at `Sources/BrewMDMDaemon/HomebrewInventoryChangeMonitor.swift:312`. The daemon scans only fixed `/opt/homebrew/Cellar` and `/opt/homebrew/Caskroom` roots via descriptor-anchored no-symlink reads; missing roots are treated as empty; over-limit state fails closed with bounded evidence.
- Licence refusal bound is 255 bytes; casks structurally carry no licence property at all (absent, not null-as-absent), per the frozen protocol contract; inventory hash revisions bumped to v1.1/v2.1.
- Capability-survey hosts: macos26 = macOS 26.6 build 25G72, arm64, Swift 6.3.3, Homebrew 6.0.14, not MDM-enrolled, FileVault off, SIP on. macos27 = macOS 27.0 build 26A5388g, arm64, Swift 6.4, Homebrew 6.0.14, same posture. When direct and simple-jump SSH failed, the VMs were reached through the signing Mac as a jumpbox. The current ssh config reaches them directly; see the wave operating model doc for the host fence, which is narrower than the set of machines this survey touched.
- Protocol pins across this group's issues: #1 `3414134de57eb616a0243371e5d6a9999dc2e11e`; #5 v0.3.0 `c4671993c99d75dbce4402a9beb8ce479d5a5f9c`; #13 head `d1f8576e2a8a29db65a80678abd26ff7eacf93a2`; #51 `6066b031f5e8f4f8072f3e3ecf1dd66d5ed4ae76`. Repository ID `1320320661` (`R_kgDOTrJ-lQ`). #59 fix proven live on package `0.3.25-wave23.ad82a1d` against staging `519c51f`.

## Deliberate deferrals

- A dedicated service account, installer-owned config/queue directories, an atomic encrypted offline queue with quotas/eviction/corruption recovery, and a steady reporting cadence (recommended six hours plus/minus up to 30 minutes stable per-device jitter, not implemented) are left to a later production-handoff child.
- A future installer/service issue must choose system-vs-login launchd scope, a dedicated non-root service account, and upgrade/uninstall/recovery semantics — no such artifact existed on any host at research time.
- Diagnosing the Workbrew native-wrapper block was explicitly left to its own bounded compatibility slice, without relaxing fixed-path/no-shell/scrubbed-environment/non-root production rules to accommodate it.

Condensed from GitHub issues #1, #2, #5, #13, #51, #59; originals at docs/history/issues/NNNN.md.
<!-- SECTION:DESCRIPTION:END -->
<!-- SECTION:DESCRIPTION:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Shipped the native Homebrew inventory collector (fixed-path `/opt/homebrew/bin/brew`, bounded resource use), a read-only host-capability survey, an ephemeral-session authenticated reporting transport, a periodic out-of-band-change scan with triggered republication, formula-licence collection, and a fix for the bug where publication health was conflated across artefacts and reported false failure. From GitHub issues #1, #2, #5, #13, #51, #59.
<!-- SECTION:FINAL_SUMMARY:END -->
