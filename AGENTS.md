# BrewMDM macOS agent

Swift package: daemon, containment executor, root helper, companion, installer and packaging.

Loops: the protocol lives in `~/repos/agent-docs/sources/loop/` (this board's "Loop protocol pointer" doc points there); this repository's loop facts are in `LOOP.md`.

**Never name a competing product** in code, comments, commits, docs, tests, fixtures, tasks or UI prose. The full constraint list is in `brewmdm-control-plane/AGENTS.md`.

## Protocol pin

This repo pins `protocol` by full 40-character SHA in many files. Count the sites, never trust a
written number:

```sh
rg --hidden -io -F <sha> . -g '!backlog/**' -g '!docs/history/**' | wc -l
```

- `--hidden` is required: most pins are in `.github/workflows/ci.yml` and `release-package.yml`.
  `-i` is required too.
- Never rewrite `backlog/**` or `docs/history/**`: they record earlier pins.
- **Never write a full SHA into prose here**: the counter counts it. Cite short prefixes.
- Acceptance: a search for the old SHA returns nothing and the new count equals the old. A repin
  proves compilation, not that a changed field is read; say which.
- After any repin, diff `Package.resolved` against `git show HEAD:Package.resolved` and check its
  `identity` is `protocol`, not `protocol-<revision>`. A local build silently repairs it, so
  `just check` will not catch it; CI will.

## Task interface

- `just check` is the complete gate (`brew install just`). SwiftPM builds are a mutex: one at a
  time; concurrent lanes run focused tests and one owner runs the gate.
- Protocol and agent-core checkouts are resolved by `Scripts/resolve-protocol-root.sh` and
  `Packaging/test-package-skeleton.sh`; the env vars are overrides, never requirements. **Never fix a gate script by setting
  `BREWMDM_PROTOCOL_ROOT` or `BREWMDM_AGENT_CORE_ROOT` in a workflow step**; fix the script.
- After any dependency-path change, dispatch the manual workflows too: `release-package.yml` runs a
  bare `just check` and rots silently.

## Privilege boundaries (refuse proposals that cross them)

- The root helper signs and does nothing else: no command execution, no Homebrew mutation.
- **Never attempt Secure Enclave. No fallback path, no OS-version branch.** The service account has
  no unlockable keybag in a non-login session; a `Done` task describing an SE design is history.
- launchd labels under the variant prefix (`uk.brewmdm` test, `app.brewmdm` production):
  `.daemon` (UserName=brewmdm, non-root), `.apply` (root), `.containment`, `.root-helper`.
- Read-only remote commands run in the daemon's non-root context, never the mutation path or the
  root helper.
- The companion is read-only: no execution, no new mach service.
- `/private/var/db/brewmdm` is the service-account home; follow `DarwinAtomicPolicyTrustStore` for
  atomic writes.

## Traps

- **There is no general brew wrapper.** `HomebrewContainmentInvocationGate` is a lease and mutex;
  `HomebrewContainmentLocalInvocation` maps only `install` and `uninstall`.
- Use `/usr/bin/log`, never bare `log` (a zsh builtin over ssh). Demangle Swift symbols before
  concluding a binary lacks a type.
- Agent versions are `X.Y.Z-waveN.<sha>`, full semver precedence with prerelease below release; the only comparator is in
  `Sources/BrewMDMEndpointUpdate/EndpointUpdateTestRootVerifier.swift`. Do not write another.
- Tests: a double more permissive than production passes by construction. A fixture built from the
  fields your code reads never represents a third party's real response, and byte equality of two
  fixtures is not decoder agreement. Count with `-o`/`-io`, never `-c`.

## Deeper references

`AGENT-NOTES.md`. Read its section before:

- a repin, or any `Package.resolved` or `Scripts/protocol-pinned-revision.sh` change: "Package.resolved
  identity after a repin";
- adding a module to the Linux compile job or `Scripts/linux-neutral-targets.txt`: "Linux-neutral
  Swift source boundary";
- any work on the lab Macs (`macos26`, `macos27`), peekaboo, profile installs, daemon convergence
  proofs, checking a socket listener, the uninstaller, or dispatching `release-package.yml` or
  diagnosing a release/signing job failure: "Lab Macs, releases and
  verification";
- resetting an endpoint with a package built before `06d00f4`, or a reinstall that silently does nothing: "Old package uninstaller".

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
