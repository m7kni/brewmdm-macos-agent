---
id: BMA-0021
title: Ship central log-level configuration and its cross-process distribution
status: Done
assignee: []
created_date: '2026-08-14 15:50'
labels:
  - historical
dependencies: []
ordinal: 21000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
## What was built and why

Shipped central, server-resolved diagnostic log-level configuration: the control plane resolves a
per-device/per-group/fleet-wide log-level document and serves it over the existing authenticated
endpoint-update poll; the agent applies per-component (daemon/containment/root-helper) thresholds and
reverts to default on expiry or failed refresh. Explicitly **not** shipped: actual unified-log
(`os.Logger`) persistence/retrieval configuration on the endpoint — split off into its own design
issue, #55.

Commits: protocol `7101851151293fad5205e882f32cefec35bce582` (design freeze, CI 31410950242);
cross-process file-distribution seam shipped at `5108cd07c71ac17c1ea53d5aba0fb3994b766f47` (CI
31474966101) then reopened; refresh-failure regression fixed at
`cf7bccc7b15a7afd0a779c72a13a85678b10f7f9` (CI 31503666699); centrally-resolved contract frozen in
protocol `93af50d0843af138486a04bec9c4d3a874da88f9` (CI 31545202250); final completion — control-plane
`259e2433e371772013b99b57b096de59a3d1bdfc` and macos-agent `18e711641e3fe7246cde91532bb88b77287a6372`
(macos-agent CI 31554085466 8/8, control-plane CI 31555369474 12/12, control-plane final head
`f84e575385f7264506bad77644e488ba666b70a0`).

## Standing process decision (binding beyond this issue)

This issue was deliberately batched into a single protocol revision cut together with
control-plane#57, because each needed a lockstep pin bump across all three repos (macos-agent#43 was
explicitly held out of the batch pending its own separate ideation pass, Rob's call, 2026-08-10). Two
rules follow and are described as binding generally: seams must be frozen first, on the main thread,
in one document, before any lane codes against them; and `brewmdm/protocol` stays fenced off from
codex — a lane that appears to need a protocol change stops and returns the question rather than
making it.

## Deliberate deviations from the issue's own proposal

The wire vocabulary is exactly `error | info | debug` — **no `warn`** — because
`BrewMDMEndpointLogEvent.level` (`Sources/BrewMDMLogging/BrewMDMEndpointLog.swift:11`) only ever maps
an event onto one of those three; a `warn` value on the wire would be a vocabulary value no record
could ever be emitted at. Adding `warn` would require a separate prior change to
`BrewMDMEndpointLogEvent`.

Diagnostics configuration is fetched as its own separate document over its own request, not a field
added to the existing update-poll response — operationally it rides the same 300s authenticated poll
task (no new timer, no push channel, no new privilege path), but `EndpointUpdateResolveResponseV1` is
the fail-closed strict-`oneOf` update path, and a diagnostics field on it would let a diagnostics
regression break update delivery.

## Architectural decisions (frozen answers to the issue's four open questions)

Precedence is per-device override > per-group > fleet-wide default, resolved **server-side** — the
endpoint receives only the single already-resolved document and never arbitrates. Configuration is
**ordinary unsigned** data over the existing device-session-authenticated transport, not signed
policy — justified narrowly because the schema is `additionalProperties: false` over nothing but
enums and two integers (widening it is refused by name in seam doc §5.2), so the worst outcome of a
forged document is verbosity, never new authority; anything that *does* grant authority (e.g. an
administrator contact, see #22) belongs in signed policy instead. `component`
(daemon/containment/rootHelper) is independently settable and all three keys are **required**, always
present, so the endpoint never defaults a missing key or holds precedence logic. Expiry
(`expiresAt`) is enforced by **both ends independently**: the endpoint reverts to default at `now >=
expiresAt` or on any fetch/decode failure, and the server refuses to issue beyond
`maximumRaisedLevelSeconds` = **86400**, defined in `schema/agent-diagnostics-limits.v1.json`.

## Semantics, frozen

`levels.X` is the minimum severity component X emits **and persists**, ordered `error` (most
restrictive) → `info` → `debug`; it does **not** remap individual event severities — raising the
level produces more records, never richer ones. Default when unconfigured/expired/unfetchable/
undecodable is `info` for all three components (matches current fleet behavior).

## Cross-process distribution mechanism (intra-endpoint, no protocol involved)

An atomic file written by the daemon, read at process start by the containment executor and root
helper. Path `/private/var/db/brewmdm/diagnostics-levels.json`; owner `brewmdm`, mode `0600` —
containment executor (runs as `brewmdm`) can read it, root helper (root) can read it, the machine's
human user can neither read nor write it. Written with the existing atomic-replace pattern (temp file
same dir, then rename, `O_NOFOLLOW` on open) — `DarwinAtomicPolicyTrustStore` is the pattern to
follow; do not invent a second one. Readers strictly decode, bounded by the existing
`outerIngressBytes` of 4096 from `agent-diagnostics-limits.v1.json`.

**Negative result with reason:** XPC was considered and rejected for this distribution — the root
helper already has a signed-peer-verified listener, but the containment executor is **spawned per
brew invocation**, and an XPC round trip just to decide a log level would add latency to the
product's single most frequent operation.

**Standing constraint, narrowly scoped:** root reading a `brewmdm`-owned file is normally the shape of
a real vulnerability class; it is accepted here specifically because the entire value space is a
closed enum of log verbosity, strictly decoded, size-bounded, with no privileged effect — **the root
helper must never derive a path, command, filename, or privilege decision from this file**; if a
future change would make it do so, this seam is void and must be re-frozen. A missing/unreadable/
oversized/undecodable file always yields the default level and must never be treated as a fatal error
(must not stop a brew command or the root helper from starting).

## The refresh-failure rule (a bug a mid-project review found — easy to get backwards)

A valid, unexpired document stays in force **even across failed refreshes** — a 30-second network
blip must not silently end an hour-long debug session. Every reader evaluates expiry locally against
its own clock on each read; no refresh is required to notice expiry. The actual defect that needed
fixing was narrower than "retained across failure": a raised floor was being applied **without a
validated current document backing it at all** (including when session acquisition fails before the
diagnostics request is ever made) — applying the default there is correct because there is no
document, not because a refresh failed. When the daemon determines the effective level is the
default, it **removes the file** (rather than writing a default-valued one) so the other two
processes converge by the same rule.

## Corrections, framing intact

A shipped increment (`5108cd07c71ac17c1ea53d5aba0fb3994b766f47`) was closed with "Closes #42" but the
close was **too broad and had to be reopened** — the code filtered log calls before forwarding to the
ordinary logger, but nothing configured the `uk.brewmdm` unified-log subsystem's persistence mode, so
a selected `debug` level could still be silently discarded by macOS and be unavailable for later
retrieval. The recorder test proved forwarding only, not actual persistence.

A later wave's shipped "retain across refresh failure" behavior turned out to directly **contradict**
the pinned protocol contract (the endpoint must revert immediately to default when the document
cannot be fetched or decoded) — this was a real regression, fixed test-first, and the stale source
comment calling retention "deliberate" in that spot was corrected. (The correct, frozen
retain-until-expiry rule described above is about *expiry*, not about *fetch/decode failure* — the
two were conflated in the shipped code and had to be disentangled.)

## Deliberate deferral, condition to end stated

Actual unified-log (`os.Logger` subsystem persistence-mode) configuration was split into its own
design issue **#55** and is not implemented here — it needs the same root-privilege-crossing design
work that blocked an earlier wave (`BrewMDMDaemon` runs as non-root `UserName=brewmdm`, but `log
config` changes require root per the `log(1)` man page; `log help config` only accepts `off, default,
info, debug`, so an `error` floor needs a deliberate mapping to `default`). #42 is scoped to
level-*gating* only until #55 is approved.

## Non-guessable macOS-version-specific trap found during implementation

`O_NOFOLLOW_ANY` fails when opening a fresh real directory on the macOS 14 test kernel — the
atomic-store implementation had to use portable final-component `O_NOFOLLOW` instead, while keeping
dirfd-relative exclusive `0600` temp creation, fsync, atomic rename, and best-effort post-commit
directory fsync.

## Final resolution algorithm (control-plane side, non-guessable)

Precedence order is device → merged current groups → fleet → `info` default; group merge takes the
**least-verbose** component level, the **latest** issuance, and the **earliest** expiry across
matching groups.

Condensed from GitHub issue #42; original at docs/history/issues/0042.md.
<!-- SECTION:DESCRIPTION:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Shipped server-resolved diagnostic log-level configuration (device > group > fleet precedence) delivered over the existing authenticated update poll and distributed intra-endpoint via an atomic brewmdm-owned file readable by both the containment executor and root helper; fixed a reopened persistence gap and a refresh-failure regression that had contradicted the frozen protocol contract; deferred unified-log persistence-mode configuration to #55. Issue #42.
<!-- SECTION:FINAL_SUMMARY:END -->
