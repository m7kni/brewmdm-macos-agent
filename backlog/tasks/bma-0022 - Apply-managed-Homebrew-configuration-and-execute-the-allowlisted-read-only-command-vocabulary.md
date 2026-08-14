---
id: BMA-0022
title: >-
  Apply managed Homebrew configuration and execute the allowlisted read-only
  command vocabulary
status: Done
assignee: []
created_date: '2026-08-14 15:50'
labels:
  - historical
dependencies: []
ordinal: 22000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
## What was built and why

The daemon gained the ability to execute a subset of a widened, closed remote-command vocabulary,
and to apply centrally managed `HOMEBREW_*` configuration to every Homebrew invocation it makes. A
third fix closed a live availability defect where an empty/default managed configuration silently
stripped Homebrew's own safety defaults.

## #53 — execute the allowlisted read-only command vocabulary

Completed for the frozen **read-only** scope only. Read-only commands execute in the daemon's
existing non-root context via a dedicated `commandResult`/`commandResultReceipt` pair. Commits:
`15b26bf134d4756c93212fbb7657c7d06bbc7319` (macos-agent completing head); protocol
`e48dd858a5934b4f7a74a6cfcc0e5a7b47df1b26`; control-plane `45b3732d8f06b095b2949e178dfc1a262f6f87e0`;
CI `31529947850`.

**Binding execution-boundary ruling (explicit Rob decision, 2026-08-11):** read-only subcommands
execute in the daemon's existing non-root `brewmdm` context and **never** traverse the privileged
mutation path — no root-helper call, nothing new as root. The wire-level read-only/mutating split
becomes a real execution boundary, not just a checked label. **The six mutating subcommands stay
permanently parked — do not implement or design their path.**

**Standing security property, with reason:** the agent must re-validate every subcommand against the
vocabulary **compiled into the agent**, regardless of what the control plane sent — "this is the
security property that makes the closed vocabulary meaningful: it must hold even if the control
plane is compromised."

**Correction:** an earlier "red test" (`outOfVocabularyCommandOfferIsRefused`, raw server-injected
JSON with an unrecognised subcommand) was found invalid as acceptance proof — the closed decoder
rejects unrecognised vocabulary at decode time, so a raw-injected test can only prove decode failure,
not endpoint **policy** refusal. The corrected test uses a syntactically valid, otherwise-legitimate
`CommandOfferV1` with `mutating: true` (e.g. `update`) and asserts refusal happens before journal
write or process dispatch — decode failure and policy refusal are distinct things requiring separate
tests.

**Architectural decision (Wave 18 ruling):** a read-only command result cannot reuse
`operationResult`/its receipt because those require a non-null `containmentReportDigest`, and a
read-only command deliberately never traverses the mutation containment boundary so it has no
truthful containment report to digest — making the field nullable would weaken the mutation evidence
contract and conflate "missing evidence" with "read-only, none expected." Frozen resolution: a wholly
distinct `commandResult`/`commandResultReceipt` pair carrying neither `containmentReportDigest` nor
`postStateDigest`; `exitStatus` (bounded process exit status) and `targetState` (operation verdict)
are kept as separate facts, never conflated. Strict decoders must reject a `commandResult` containing
`containmentReportDigest`.

**Non-guessable:** closed vocabulary is **16** subcommands total, **10** read-only with a fixed
compiled argv mapping and no free-form argument path; `flags` is empty-array-only in v1; zero-or-one
target as `reference | null`.

**Trap/instruction, recorded explicitly:** "Verify runner and capture symbols against source rather
than trusting names quoted in an issue — two such names have already been wrong."

## #54 — apply centrally managed HOMEBREW_* configuration

Completed — thirteen closed typed `HOMEBREW_*` settings applied atomically and all-or-nothing to
remote operations, containment-gated local invocations, and inventory collection; survives restart;
effective state reported. Commits: `d2d9cc5`, `9dfbe39`, `cf7bccc`; protocol repin at
`d77828e420f015be928ce5ed8c7195d741b5075f`; final closing commit
`c2ed9c163387120d1d9de3127a0b893a7dc35d69`; CI `31512259008`.

**Architectural decision + reason:** configuration must be applied all-or-nothing — "half a
configuration is a state nobody designed and nobody can reason about."

**Architectural decision:** reuse `DarwinAtomicPolicyTrustStore` as the precedent pattern for atomic
persistence (a partially written configuration must never be observable) rather than inventing a new
one.

**Standing constraint + reason:** secret-valued variables **never** arrive by this path and this path
**does** persist to disk — which is exactly why secrets are excluded from it; they use a separate
secret-configuration mechanism that does not persist.

**Security property**, same reasoning as #53's command runner: the endpoint re-validates every
variable name against the closed compiled vocabulary and every value against its declared type —
never trusts the wire.

**Non-guessable:** exactly **thirteen** closed typed `HOMEBREW_*` settings in the frozen vocabulary;
none are trust-affecting or secret-valued.

**Trap/correction (process, not technical):** a completing commit satisfied all technical acceptance
with green CI but was **not** recognized by GitHub as closing the issue, because its commit message
contained a literal escaped newline that broke the `Closes #54` trailer parsing. Required a second,
tree-identical commit with a correctly formed trailer to actually close it.

## #60 — an empty managed configuration silently removed process safety defaults

Fixed and live-proven — an unconfigured (revision-0, empty `settings`) managed configuration, and a
later revision that removes a prior override, now both revert to the runner's fresh safety baseline
(`HOMEBREW_NO_AUTO_UPDATE=1`) instead of stripping it. Commit
`ad82a1dbcff94efcd1041edd587a0c66621f8f65` (fix), CI `31621907163`; live-proven on package
`0.3.26-wave25.ada8bca-test`.

**Root cause:** `MacOSHomebrewProcessRunner` builds a fresh safety baseline containing
`HOMEBREW_NO_AUTO_UPDATE=1`; `HomebrewConfigurationEnvironment.applying` removed every managed
variable name from that baseline **before** projecting the persisted document onto it — so an
empty/absent `settings` array removed the safety default instead of leaving it in effect.

**Major correction:** the issue's own body, written from the first live observation, mis-stated the
trigger in three ways, each understating severity. (1) It is **not** operator-action-triggered —
there is no "revision-1 document"; every endpoint holds the default **unconfigured revision-0
document** (`{"revision":0, ..., "settings":[]}`) from the moment it enrols, before anyone publishes
anything. (2) It is **not** restart-triggered — both lab endpoints held the byte-identical document
and both restarted, yet only one failed, proving restart+empty-document is not sufficient on its own.
(3) The real differentiator is Homebrew's own 24-hour auto-update quiet window
(`HOMEBREW_AUTO_UPDATE_SECS`, defaults to **86400** seconds, defined at
`/opt/homebrew/Library/Homebrew/env_config.rb:108`) since the endpoint's last `git fetch` (tracked via
`/opt/homebrew/.git/FETCH_HEAD`) — meaning the **whole fleet silently self-degrades on a rolling
per-endpoint timer**, with no operator action and no restart involved. A same-mechanism failure on the
still-healthy endpoint was predicted (~24h after its last fetch) but deliberately left unproven rather
than waiting for it to break.

**Consequence for the fix's acceptance:** the failing test had to pin the **unconfigured revision-0**
path specifically, not just an operator-published empty document, or it would pass without covering
how the live endpoints actually got into this state. Acceptance explicitly could not be "restart and
watch it recover," since restart is not the trigger.

**Verification technique, non-obvious:** `FETCH_HEAD` immutability is stronger proof that Homebrew's
auto-update never ran than watching for a child process — a short poll interval can miss a
short-lived child, whereas an untouched `FETCH_HEAD` proves the fetch never happened (`brew update
--auto-update` always rewrites it).

**Non-guessable:** to force the live proof, `FETCH_HEAD` was deliberately backdated to
`2026-08-10T07:00:00Z` (three days stale) on both endpoints by direct file edit, and deliberately left
in that backdated state afterward "to keep the auto-update path live for any future check rather than
resetting the clock."

**Fix behaviour specifics:** an empty/absent managed configuration retains the full runner safety
baseline; a later revision that explicitly removes a prior override reverts to the fresh baseline
(not to nothing); explicit configured values — including an explicit `false` — still correctly
override the baseline.

**Note:** both `brew info --json=v2 --installed` and `brew outdated --json=v2` were affected by the
missing safety default; the issue body named only the `outdated` failure, but `info` failures
(`cause=inventory-command-failed`) were actually more frequent on the reproducing endpoint.

Condensed from GitHub issues #53, #54, #60; originals at docs/history/issues/0053.md,
docs/history/issues/0054.md, docs/history/issues/0060.md.
<!-- SECTION:DESCRIPTION:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Shipped execution of the 10 read-only subcommands of a 16-subcommand allowlisted vocabulary in the daemon's non-root context with a dedicated result/receipt pair, ruled the six mutating subcommands permanently out of scope as a binding execution-boundary decision, shipped atomic all-or-nothing managed HOMEBREW_* configuration (13 settings), and fixed a defect where an empty/default managed configuration silently stripped Homebrew's own safety defaults fleet-wide on a rolling 24-hour timer. Issues #53, #54, #60.
<!-- SECTION:FINAL_SUMMARY:END -->
