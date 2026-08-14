---
id: BMA-0019
title: >-
  Make endpoint-update poll failures visible and fix the version compatibility
  window
status: Done
assignee: []
created_date: '2026-08-14 15:50'
labels:
  - historical
dependencies: []
ordinal: 19000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
## What was built and why

The endpoint-update poll loop silently swallowed every rejection reason in an empty `catch`
(`Sources/BrewMDMDaemon/BrewMDMDaemonEndpointUpdateComposition.swift:60-70`). #39 replaced it with
closed, non-secret reason-code logging across 21 distinct rejection classes, each asserted to
produce a distinct log line. That diagnostic then drove the investigation of a live stuck-update
incident, which led to #40 (a version-comparison defect that had silently excluded the entire fleet
from an update) and #49 (five new "decision-identity" observability records).

## The core trap / false-pass mechanism (#39)

Every fail-closed rejection reason — signature, compatibility, expiry, rollback floor, transport,
assessment, persistence — produced **exactly the same observable behaviour** as a healthy endpoint
with no update available: an HTTP 200 and silence. Fail-closed was correct; being *silently*
fail-closed was the defect. Same defect class as #12 (`preinstall` exit 65 unrecoverable from any
log).

Non-guessable specifics from the incident: defect location
`Sources/BrewMDMDaemon/BrewMDMDaemonEndpointUpdateComposition.swift:60-70`; incident endpoint UUID
`088f5834-db47-4330-af7d-1d6f75d31428`; package sha
`77f0085ee244754dbf82ca09ef24b2eb119ea9fcf683e2570d191cc04573b784`, size `10290054`.

### Negative results (round 1)

Not a target-field mismatch (`packageIdentifier` `uk.brewmdm.agent.test` matched `pkgutil --pkgs`;
team ID `D3CJ67Z95V` matched); not the protocol canonicalisation change in `3092964` (macos-agent was
still pinned to protocol `75e76774` in both `Package.resolved` and `release-package.yml`, matching the
deployed server).

### Negative results (round 2, after #40 was fixed and the symptom recurred with a different cause)

`decodeManifest` ok on both the artifact and the exact server-served bytes; `EndpointUpdateTestTrustV1.verifyManifestTestVector`
signature ok; `matchesTarget` ok; full `EndpointUpdateStager.admit` **ACCEPTED**; `decodeResolveResponse`
ok; staged slot `/private/var/db/brewmdm` was empty (only two zero-byte lock files) so `staged()`
returned nil; receipt record absent so `journal.current()` was nil; directory ownership/mode was
`brewmdm:brewmdm` `0700`, exactly what `withExclusiveDirectoryLock` requires; daemon pid 28335, up
14h27m, no crash reports; a 12-minute `--info --debug` daemon log window contained not one line about
update resolution or staging.

### Corrections, framing intact

The stored `signed_manifest` being 943 bytes against the artifact's 876 bytes looked like a smoking
gun (registration had re-serialised the JSON) but was **not** the cause — the signature covers
length-framed fields, not the JSON encoding, and all three encodings involved (artifact, stored, and
the Go `json.RawMessage`-recompacted wire form) decode, verify and admit identically.

Protocol skew looked plausible but was ruled out: the **deployed** control plane at the time was
`84cc23d-staging`, pinned to protocol `75e76774` (the same revision the installed agent verifies
with); control-plane head `a2ba1ca` (protocol `517521d`) was **not deployed**, so server and agent
agreed.

## Tool-level trap: unified log persistence

`log config` reports `uk.brewmdm` at `INFO PERSIST_DEFAULT` on endpoints, so **`info`/`debug`
records are not durably persisted** — `log show` returns zero `uk.brewmdm` records over 24 hours even
while the daemon is actively logging at those levels; only `log stream` captures them live. The new
poll-failure event is deliberately logged at `error` (which *is* persisted). This is the strongest
argument for #42 (central log-level configuration).

## Root-cause chain and a second live defect found by the same diagnostic

This issue's diagnostic first exposed #40 (semver prerelease bug). After #40 was fixed, the same
diagnostic — installed by hand on real hardware — immediately surfaced a second, distinct live
defect, filed as **#46**: `event=endpoint-update-poll-failed stage=session cause=session-unavailable`.
Underlying cause (recorded here, owned by #46): `assignmentPollIntervalFloorSeconds` (300) exactly
equals `deviceSessionIdleLifetimeSeconds` (300), so every poll races the expiry of its own session
credential — usually resolved by a 401→re-auth→retry that reads as routine refresh, but when the race
is lost the poll silently produces nothing.

## Deferrals

Getting the diagnostic build onto the broken endpoint required installing it **by hand** (build
`0.3.18-wave8.2ce71a2-test`), because the update path itself was what was broken — this consumed
that release's opportunity to prove genuine self-update; self-update proof was deliberately deferred
to a later dispatch, after #46 lands.

Still-not-explained, worth keeping so nobody assumes it was fixed: the *original* symptom (successful
resolve + assignment row + zero package requests) has not recurred since the diagnostic build was
installed, simply because the poll now fails earlier (at the session stage) — it is not fixed and
not disproven, just not currently reached.

Landed at `2ce71a2` (CI runs 31381359120 and 31381805609, 7/7 green); closed by comment with `Refs`
(not `Closes`) on the commit — deliberately, to avoid rewriting published history.

## #40 — the version compatibility window that excluded the entire fleet by construction

**Correction with framing, the central fact:** it was assumed a plain release-number bound
(`minimum_agent_version=0.3.15`) was the correct, documented-looking value. That belief was
**WRONG** — every BrewMDM agent version is a semver prerelease (`X.Y.Z-waveN.<sha>`), and the
comparator (`Sources/BrewMDMUpdate/EndpointUpdateTestRootVerifier.swift:346-363`, per this repo's
CLAUDE.md the canonical ordering — do not write a second one) implements correct full semver
precedence where a prerelease sorts **below** the same release. So a bare `X.Y.Z` floor excludes the
entire fleet by construction. This was live: release `b79f3e8a` shipped with
`minimum_agent_version=0.3.15` against endpoints running `0.3.15-wave7.83b8174`; every 300s poll
rejected it silently (compounded by #39's empty catch) for two hours.

**Architectural decision with reason:** "normalize the bound + reject anything ambiguous at
dispatch" was chosen over "compare on the core triple only" — the core-triple option was rejected
because the forward-apply gate needs full prerelease precedence to distinguish `0.3.16-wave8` from
`0.3.16-wave9`, and flattening it there would break that.

**Non-guessable mechanism:** `Scripts/normalize-endpoint-update-window.sh` runs in the
`workflow_dispatch` job **before** the repository gate, build, and notarisation. A bare `X.Y.Z`
**floor** is normalized to `X.Y.Z-0` (a numeric prerelease identifier sorts below every text one, so
it admits `X.Y.Z` itself and every `X.Y.Z-waveN.<sha>` built for it). The **ceiling** is deliberately
**not** normalized — a bare `X.Y.Z` ceiling already outranks every prerelease of `X.Y.Z`; appending
`-0` there would exclude exactly the builds the ceiling exists to admit. **This is the trap facing
the opposite direction from the floor trap** — both directions are now a comment in the script, not
folklore.

Validation added, rejecting at dispatch with a message naming the correct form: a bound the
comparator cannot parse (build metadata `+…` is excluded from semver precedence, `_` fails to parse —
both make the window match nothing); an inverted window; a prerelease macOS bound; a window that does
not admit the version being shipped.

**Security mechanism (bypass closed structurally, not by discipline):** raw workflow inputs are bound
to env vars `BREWMDM_ENDPOINT_UPDATE_{MINIMUM,MAXIMUM}_AGENT_VERSION_INPUT`; the signer consumes the
*unsuffixed* names, which exist nowhere in the job except the file the normalize step writes — a
signer that never reads that file finds them unset and stops, rather than silently signing an
un-normalized window.

`Packaging/generate-endpoint-update-manifest.swift` refuses a bare `minimumAgentVersion` outright as
the last gate before the window enters signed bytes, and tightened the four compatibility-bound
regexes from `^[0-9A-Za-z][0-9A-Za-z.+_-]*$` to the exact grammar the agent's comparator parses (the
old pattern wrongly admitted `+build` and `_`).

**Standing distinction:** the macOS-version floor is exempt from the prerelease rule — macOS versions
are never prereleases, so a plain `26.0` bound means exactly what it says. Do not apply the
agent-version normalization logic to macOS bounds.

**Correction with framing**, stated explicitly on this issue and on #18: the earlier belief that "a
ceiling below the shipped version strands the terminal report" was **WRONG**.
`stagedForTerminalOutcome()` deliberately **skips target matching**
(`EndpointUpdateTestRootVerifier.swift:308-331`, with a test named for exactly this), so the terminal
outcome report survives a window it no longer fits. The **real** ceiling hazard is one level up:
`staged()` **does** range-check the running agent, and `EndpointUpdateStagingComposition.stageForward`
calls it on **every poll** (`EndpointUpdateStagingComposition.swift:62`) — a post-apply endpoint still
holding the staged slot re-reads the window as its new version, and a ceiling below the shipped
version makes that throw, previously silently via #39's empty catch.

**Non-guessable specifics:** the broken/superseded release is
`b79f3e8a-2c92-4b90-995a-c69930e5ee3f` (`0.3.16-wave8.94c4fb7-test`) — it can never be applied by the
fleet and was deliberately left registered as evidence of the defect rather than repaired (its window
is inside signed bytes; repair requires a new signed package, Rob-owned). Registration traps (from
#18, restated here): the endpoint-update Owner routes **reject** an `Idempotency-Key`; the package
`PUT` needs `Content-Type: application/octet-stream` exactly and **rejects `Range`**; the release body
shape is `{"endpointUpdateVariant":"test","manifests":{"canary":…,"early":…,"broad":…}}`. Ring state
at the time: `088f5834` in **canary**, `fa8cdff3` in **broad** deliberately — do not promote while
macOS 27 sits in broad.

**Settled convention after the fix:** the canonical dispatch form for a floor is now the **bare**
version (e.g. `0.3.15`), which normalizes automatically to `0.3.15-0`; the explicit `0.3.15-0`
spelling still works (left untouched by the script) but the bare form is what the workflow input
description now promises and should be preferred.

`docs/endpoint-update-release.md` now documents the version shape and what each bound means — the
previous absence of this doc, combined with a misleading workflow input description ("Oldest/Newest
agent version eligible"), is what caused the original bad dispatch. Landed at `6bfe1c3` (`Closes
#40`).

## #49 — state what you are, not just what happened

**Architectural decision + reason:** observability records should **state the value a decision is
made from, emitted by the component that makes it** — not more records of *what happened*. A hundred
more `signature-mismatch` lines would have truthfully repeated the same fact a hundred times without
ever naming that the defect was **what the process was** (compiled trust lineage), not **what it
did**. On the broken build every correlated value (receipt, linked module list,
`BrewMDMAgentBuild.variant`) said "test"; only the verifier itself would have said "production." Five
once-per-process "decision-identity" info records were added, each asked of the component that makes
the decision: compiled protocol SHA, enrolment origin + device identity key provider, policy trust
roots, assessor/gatekeeper/metadata-reader identities, and the resolved endpoint-update target tuple.

**Correction:** two things previously treated as "blind spots" needing more agent-side
instrumentation were actually **tooling errors**, not observability gaps — (1) the `nm`/demangle
mangling trap from #47/#48, (2) the zsh `log` builtin trap from #47. No amount of agent-side logging
fixes either; the fix is asserting against the compiled artifact directly, which is what
`check-build-variant-consistency.sh` does.

**Deliberate deferrals, each with a reason:** the companion app's observability is explicitly not in
scope — owned by #22, and would not have shortened this investigation because the failure was inside
the daemon's poll, which the read-only companion does not observe. Central log-level configuration
deferred to #42. Shipping endpoint logs to the control plane deferred to #43 — still justified for a
real fleet (being physically on the machine is not always an option) even though the "endpoint logs
are barely readable even locally" half of #43's original motivation was itself based on the wrong
zsh-builtin belief; the "unreachable remotely" half still stands. Metrics and tracing deferred,
"worth doing, separately, once there is something to correlate."

**Standing constraint:** the closed vocabulary for these records stays closed — no free text, no
paths, no origins, no credential or manifest material.

Commits: `54a093c` (first such record, `endpoint-update-trust-lineage`), `0efb666`, `d4fd360`,
`c641fc5` (correction).

Condensed from GitHub issues #39, #40, #49; originals at docs/history/issues/0039.md,
docs/history/issues/0040.md, docs/history/issues/0049.md.
<!-- SECTION:DESCRIPTION:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Replaced a silent empty-catch in the endpoint-update poll loop with closed reason-code logging across 21 rejection classes, which surfaced and drove the fix for a semver-prerelease defect that had silently excluded the entire agent fleet from an update window, then exposed a second live session-timing defect (#46) and added five decision-identity observability records. Issues #39, #40, #49.
<!-- SECTION:FINAL_SUMMARY:END -->
