# BrewMDM macOS agent

Swift package: daemon, containment executor, root helper, companion, installer and packaging.

This repository's loop facts are in `LOOP.md`.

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

## Tracking work

Work is tracked in this repository's GitHub issues. An issue's body is its contract: the outcome and
an `Acceptance criteria` list of `- [ ] ACn` lines.

- A pull request body says, on a line of its own, `Closes #N` with the `Acceptance evidence` table
  from `.github/pull_request_template.md` (one row per AC of each closed issue), `Refs #N` when it
  only relates to an issue, or `Task: none, <reason>` when there is no issue. The `ac-evidence` job
  in `ci.yml` checks every pull request, and `ci-success` covers it.
- A pull request that changes `.github/workflows/` or `.github/actions/` carries no closing keyword:
  `Task: none, <reason>`, optionally beside `Refs #N`.
- Contributors never need the project board or the tracker tooling.
- Board ids from before the move (`BMA-0001`) stay valid wherever code, commits or docs cite them.
  `just issue <ID>` prints the issue each one became; `.github/tracker/id-map.json` is the map.
- `#1` to `#68` in commit messages are the GitHub issues archived on 2026-08-14 in
  `docs/history/issues/`, not live issues. The imported board starts at `#86`.
- Never delete an issue. The Renovate Dependency Dashboard stays open and is never queued or edited.
- Issue bodies and comments carry no credentials, tokens or inventory contents.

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
- tracker administration, the `ci-success` composition or the Project: `docs/maintainers.md`.
