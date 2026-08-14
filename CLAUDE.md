# BrewMDM macOS agent

Swift package: daemon, containment executor, root helper, companion, installer and packaging.

Parent guidance is in `../CLAUDE.md` — lockstep pinning, standing constraints, and how waves run.

## Gate

`Scripts/check.sh`. It needs `BREWMDM_PROTOCOL_ROOT` pointing at the protocol checkout; both callers
resolve it through `Scripts/resolve-protocol-root.sh` rather than duplicating the logic.

SwiftPM builds are a resource mutex — one at a time. Concurrent lanes run focused tests and one owner
runs the gate against the integrated tree.

## Privilege boundaries — the ones that get proposed and must be refused

- The **root helper signs, and does nothing else.** No command execution, no Homebrew mutation. Adding
  either is not a shortcut, it is a new privilege path.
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
- **A rarely-dispatched workflow rots silently.** `release-package.yml` runs a bare `Scripts/check.sh`;
  after a checkout-path change only `ci.yml` was updated, and every dispatch failed printing *nothing*
  because `test -f` under `set -eu` exits mute. After any dependency-path change, dispatch the manual
  workflows too, or move the resolution into the shared script.
- The shipped uninstaller `exit 70`s on any endpoint that has run, and fails *after* restoring Homebrew
  ownership but *before* clearing state — so the next install is a silent no-op. Reset by hand.

<!-- BACKLOG.MD GUIDELINES START -->
<!-- backlog.md-instructions-version: 1.50.1 -->
<CRITICAL_INSTRUCTION>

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
