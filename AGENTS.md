# BrewMDM macOS agent

Swift package: daemon, containment executor, root helper, companion, installer and packaging.

The campaign model, standing constraints and wave procedures are the two board documents:
`backlog doc list --plain`.

## Pinning the protocol — this repo holds the pins, and counting them wrong half-lands the repin

`protocol` is the shared contract and this repo pins it by **full 40-character SHA**, currently
**14 files / 42 occurrences** at `1b8999d`. That figure has been stale before — it read "12 files" for several
waves — so **count it, never trust a written number**:

```sh
rg --hidden -io -F <sha> . -g '!backlog/**' -g '!docs/history/**' | wc -l
```

**The two exclusions are new, and without them the command over-reports — corrected 2026-08-14.**
It used to read `rg --hidden -io -F <sha> . | wc -l`, which returned exactly 37. Since the Backlog.md
migration it returns **44**: three task files and two archived issues mention the outgoing revision.
Those seven occurrences are records of what an earlier wave pinned, and both are places you must not
rewrite — archived history would be falsified, and task markdown is CLI-owned. Excluding them gives
the true 14 files and 37 pins. Measured against `f4fe5cdc34e95776251a5255013d8d83cedc80ba` while
repinning to the wave 45 mirror-lifecycle revision `912259c`.

**Never write the full 40-character SHA into prose in this repo — the counter counts it.** Wave 45
recorded its measurement here citing the incoming revision in full, which made this file the 15th
"pinning" file and the count 38 rather than 37. Acceptance is *the new count equals the old*, so a
single documentation mention permanently offsets every future repin by one, and the next wave either
hunts a pin that does not exist or "fixes" one that was never wrong. **Cite revisions by short
prefix in prose.** The count is of *pins*; a sentence about a pin is not one.

The failure this prevents is not a stall on the wrong number: it is a `sed` across the raw match list
rewriting the SHA inside archived issues and tracker tasks.

Both flags are load-bearing and both have already cost a half-landed repin:

- **`-i`** — a case-sensitive sweep returned **35** against the true 37 on 2026-08-14, leaving two
  pins stale while the repin looked complete. It did **not** reproduce on the
  `f4fe5cd` → `a7e0573` repin later that day, where case-sensitive and case-insensitive both
  returned 44: every occurrence was already lowercase. Keep `-i` regardless — it costs nothing and
  the one time it mattered it was invisible.
- **`--hidden`** — `rg` skips dot-directories by default, and `.github/workflows/ci.yml` alone holds
  11 pins with `release-package.yml` holding 10. That is 21 of the 37 invisible without it.

Acceptance for any repin: a `--hidden -i` search for the **old** SHA returns nothing, and the new
count equals the old. And a repin only ever proves this repo **compiles** against the new revision —
never that it **reads** a changed field. State which contracts are proven read and which only
proven compiled.

**Check `Package.resolved`'s `identity` by eye after any repin, and never trust the local gate to catch
it.** SwiftPM derives package identity from the **mirror URL's last path component**, so resolving
against a revision-named mirror writes `protocol-<revision>` where every consumer requires `protocol`.
`Scripts/check-package-policy.sh` asserts the literal `protocol` and still fails *silently* on it, and
that is deliberate — the committed lockfile must never carry a mirrored identity. That single defect
turned three CI jobs red on `29197cb` and stayed red for four commits.

The **resolvers** no longer fail on it. `Scripts/protocol-pinned-revision.sh` is the one pin reader
for both private dependencies — `protocol` by default, `agent-core` as an optional second argument —
and it accepts the canonical identity plus the anchored mirror-rewritten `protocol-<40 hex>` /
`agent-core-<40 hex>` forms, rejecting look-alikes and any lockfile carrying more than one distinct
revision. It has to: a release run resolves the root package against revision-named file mirrors
*before* packaging runs, so the lockfile packaging reads legitimately carries the rewritten identity.
`Scripts/resolve-protocol-root.sh` and `Scripts/resolve-agent-core-root.sh` locate the matching
checkout through it, trying `.private-dependencies/<stem>-<revision>`,
`.build/checkouts/<stem>-<revision>` and the plain `.build/checkouts` name in that order.

**It is systemic, not one repin's slip.** Two wave-38 worktrees still carry the same pollution shape at
a wave-32-era revision (`protocol-a7e05730…`), so the procedure has been producing it across multiple
repins; `29197cb` is only the first that got *committed*. Check the identity on every repin.

It is structurally invisible from a local run: a local `swift build` re-resolves against
`.build/checkouts/protocol` and **rewrites the identity back to `protocol` on disk** before any checker
reads it, so `just check` passes against a file it silently repaired itself, while CI's
plain-checkout jobs (`Policy checks`, `installer`) read the committed bytes. Diff `Package.resolved`
against `git show HEAD:Package.resolved`, or run the checker against the committed version.

## Task interface

Install `just` 1.58.0 with `brew install just`. `just check` is the complete gate. Its packaging recipe resolves `BREWMDM_PROTOCOL_ROOT` through
`Scripts/resolve-protocol-root.sh` rather than duplicating the logic. The agent-core
checkout is resolved the same way, inside `Packaging/test-package-skeleton.sh`, so
`BREWMDM_AGENT_CORE_ROOT` is an override and never a requirement. **Do not "fix" a gate script by
adding one of these variables to a workflow step.** ci.yml passing `BREWMDM_AGENT_CORE_ROOT` while
release-package.yml passed nothing is precisely what kept a hardcoded checkout path green in CI and
broken in the release for two runs (32653587280, 32655446203); make the script correct wherever it
runs.

SwiftPM builds are a resource mutex — one at a time. Concurrent lanes run focused tests and one owner
runs the gate against the integrated tree.

## Linux-neutral Swift source boundary

`Scripts/linux-neutral-targets.txt` is the one explicit source boundary for the Linux compile job.
It currently names `BrewMDMBuild` and `BrewMDMInventoryCore`, whose complete SwiftPM source sets and
transitive protocol dependency compile under Linux. Adding a module is a deliberate decision: a
macOS-sounding module name or an individual portable file is not evidence that its target is portable.

`BrewMDMApp` (SwiftUI/AppKit presentation), `BrewMDMXPC` (NSXPC and code-signature peer
authentication), and `BrewMDMRootHelper` (Keychain custody and the signing-only privilege boundary)
are deliberately excluded. These are scope decisions, not extraction TODOs. Other targets that still
import Darwin are also outside this initial source set until their whole target is made portable.

## Privilege boundaries — the ones that get proposed and must be refused

- The **root helper signs, and does nothing else.** No command execution, no Homebrew mutation. Adding
  either is not a shortcut, it is a new privilege path.
- **Never attempt Secure Enclave. No fallback path, no OS-version branch.** This is a correction, not
  an original choice, which is why it is absolute: device identity originally shipped
  SE-preferred *with* a Keychain fallback, reviewed and green, and enrolment was blocked on macOS 27
  because the service account has no unlockable keybag under a non-login session, so key creation is
  denied before persistence. The fallback is what made it look survivable, so the branch is banned
  too. A migrated `Done` task still describes the old design; it is history.
- Four variant-derived launchd labels under the compiled product identifier prefix:
  `<prefix>.daemon` (UserName=brewmdm, **non-root**), `<prefix>.apply` (root),
  `<prefix>.containment`, `<prefix>.root-helper`. Test uses `uk.brewmdm`; production uses
  `app.brewmdm`.
- Read-only remote commands run in the daemon's existing non-root `brewmdm` context, never the
  privileged mutation path, and never through the root helper.
- The companion is read-only: no execution, no new mach service.
- `/private/var/db/brewmdm` is the service-account home. `DarwinAtomicPolicyTrustStore` is the
  atomic-write precedent — follow it rather than inventing another.

## There is no general brew wrapper

`HomebrewContainmentInvocationGate` is a lease and mutex (`acquire()` / `release()`).
`HomebrewContainmentLocalInvocation` maps only `install` and `uninstall`. Nothing observes every brew
invocation, and any design assuming otherwise needs a PATH shim that does not exist yet.

## Traps

- **`log` is a zsh builtin.** A bare `log show` over ssh hits the builtin and errors. Use `/usr/bin/log`.
- **Swift symbols are mangled**, so a literal `nm | grep <TypeName>` returns nothing on a binary that
  plainly uses it. Demangle before concluding anything.
- Agent versions are always `X.Y.Z-waveN.<sha>` prereleases. Ordering is full semver precedence with
  prerelease below release; the comparator is in `Sources/BrewMDMUpdate/EndpointUpdateTestRootVerifier.swift`.
  Do not write a second ordering.
- **A rarely-dispatched workflow rots silently.** `release-package.yml` runs a bare `just check`;
  after a checkout-path change only `ci.yml` was updated, and every dispatch failed printing *nothing*
  because `test -f` under `set -eu` exits mute. After any dependency-path change, dispatch the manual
  workflows too, or move the resolution into the shared script.
- Packages through `0.3.38` carry an uninstaller that can `exit 70` after restoring Homebrew ownership
  but before clearing state, leaving the next install as a silent no-op. BMA-0056 fixes this in source at
  `06d00f4`; the fix is not installed proof until a signed package survives the release path. Reset older
  packages by hand and follow BMA-0056's recorded resume boundary.

<!-- BACKLOG.MD GUIDELINES START -->
<!-- backlog.md-instructions-version: 1.50.1 -->
<CRITICAL_INSTRUCTION>

## Code graph

`graft/` is a local, gitignored index of this repo: every symbol, its `file:line` span, and the call
edges between them. Built by tree-sitter - no LLM, no key, no network. Six MCP tools serve it, and
each refreshes the graph before answering, so results include uncommitted edits. `just graft-build`
creates it on a fresh clone.

- `graft_repo_map` - directory clusters, per-directory hub symbols, global hotspots. One call for
  "explain this codebase" or landing in an unfamiliar area. Do not then walk every subsystem it names.
- `graft_file_api` - every signature in one file with spans, about a tenth of the cost of reading it.
  Use before editing or wiring into a file.
- `graft_find_all` - regex over every indexed file, hits grouped by enclosing symbol and ranked by
  coupling. **This is the reliable primitive.** Use it whenever you need every occurrence.
- `graft_find_code` - ranked natural-language retrieval, lexical only. It ranks on name overlap with
  your question, so it lands when the code is named the way you asked and drifts when it is not.
  Weak hits mean switch tool, not re-ask.
- `graft_trace_calls` - precomputed call edges. Correct for module-level functions. **It misses calls
  made through a receiver** (`obj.method(...)`, `Class.method(...)`). A "no indexed callers" result is
  not evidence a symbol is unused - confirm with `graft_find_all` before you rename it, change its
  signature or delete it.
- `graft_check_freshness` - drift report, never auto-refreshes.

Use `Grep` and `Read` freely for anything graft does not index. It covers source files only, so
markdown, YAML, Helm charts, the `justfile` and JSON fixtures are invisible to it.

## Backlog.md Workflow

This project uses Backlog.md for task and project management.

**For every user request in this project, run `backlog instructions overview` before answering or taking action.**

Use the overview to decide whether to search, read, create, or update Backlog tasks.

Before task lifecycle actions, read the matching detailed guide:
- `backlog instructions task-creation` before creating or splitting tasks
- `backlog instructions task-execution` before planning, changing status or assignee, adding a plan or implementation notes, or implementing task work
- `backlog instructions task-finalization` before checking acceptance criteria, writing final summaries, or moving tasks to terminal statuses

Use `backlog <command> --help` before running unfamiliar commands. Help shows options, fields, and examples.

Do not edit Backlog task, draft, document, decision, or milestone markdown files directly. Use the `backlog` CLI so metadata, relationships, and history stay consistent.

</CRITICAL_INSTRUCTION>
<!-- BACKLOG.MD GUIDELINES END -->
