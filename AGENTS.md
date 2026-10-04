# BrewMDM macOS agent

Swift package: daemon, containment executor, root helper, companion, installer and packaging.

Loops: the protocol lives in `~/repos/agent-docs/sources/loop/` (this board's "Loop protocol pointer" doc points there); this repository's loop facts are in `LOOP.md`.

## Pinning the protocol — this repo holds the pins, and counting them wrong half-lands the repin

`protocol` is the shared contract and this repo pins it by **full 40-character SHA** in many files, so
**count it, never trust a written number**:

```sh
rg --hidden -io -F <sha> . -g '!backlog/**' -g '!docs/history/**' | wc -l
```

Exclude `backlog/**` and `docs/history/**`: they hold records of what earlier repins pinned, and
rewriting them falsifies archived history (task markdown is CLI-owned). The failure the exclusions
prevent is a `sed` across the raw match list rewriting the SHA inside archived issues and tracker tasks.

**Never write the full 40-character SHA into prose in this repo; the counter counts it.** A prose
mention becomes a phantom pin and permanently offsets every future repin by one. Cite revisions by
short prefix. The count is of *pins*; a sentence about a pin is not one.

Pass both flags:

- **`-i`** costs nothing and once hid two stale pins in a case-sensitive sweep.
- **`--hidden`**: `rg` skips dot-directories by default, and most pins live in
  `.github/workflows/ci.yml` and `release-package.yml`, invisible without it.

Acceptance for any repin: a `--hidden -i` search for the **old** SHA returns nothing, and the new
count equals the old. And a repin only ever proves this repo **compiles** against the new revision —
never that it **reads** a changed field. State which contracts are proven read and which only
proven compiled.

**Check `Package.resolved`'s `identity` by eye after any repin, and never trust the local gate to catch
it.** SwiftPM derives package identity from the **mirror URL's last path component**, so resolving
against a revision-named mirror writes `protocol-<revision>` where every consumer requires `protocol`.
`Scripts/check-package-policy.sh` asserts the literal `protocol` and still fails *silently* on it, and
that is deliberate: the committed lockfile must never carry a mirrored identity.

The **resolvers** accept it: `Scripts/protocol-pinned-revision.sh` is the one pin reader for both
private dependencies (`protocol` by default, `agent-core` as an optional second argument). It accepts
the canonical identity plus the anchored mirror-rewritten `<stem>-<40 hex>` forms, because a release
run resolves the root package against revision-named file mirrors *before* packaging runs.

It is structurally invisible from a local run: a local `swift build` re-resolves against
`.build/checkouts/protocol` and **rewrites the identity back to `protocol` on disk** before any checker
reads it, so `just check` passes against a file it silently repaired itself, while CI's
plain-checkout jobs (`Policy checks`, `installer`) read the committed bytes. Diff `Package.resolved`
against `git show HEAD:Package.resolved`, or run the checker against the committed version.

## Task interface

Install `just` with `brew install just`. `just check` is the complete gate. Its packaging recipe resolves `BREWMDM_PROTOCOL_ROOT` through
`Scripts/resolve-protocol-root.sh` rather than duplicating the logic. The agent-core
checkout is resolved the same way, inside `Packaging/test-package-skeleton.sh`, so
`BREWMDM_AGENT_CORE_ROOT` is an override and never a requirement. **Do not "fix" a gate script by
adding one of these variables to a workflow step.** Make the script correct wherever it runs: a
gate script that only worked because `ci.yml` passed `BREWMDM_AGENT_CORE_ROOT` stayed green in CI and
broke `release-package.yml`, which passed nothing.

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
  prerelease below release; the comparator is in `Sources/BrewMDMEndpointUpdate/EndpointUpdateTestRootVerifier.swift`.
  Do not write a second ordering.
- **A rarely-dispatched workflow rots silently.** `release-package.yml` runs a bare `just check`;
  after a checkout-path change only `ci.yml` was updated, and every dispatch failed printing *nothing*
  because `test -f` under `set -eu` exits mute. After any dependency-path change, dispatch the manual
  workflows too, or move the resolution into the shared script.
- Packages built before the BMA-0056 fix (`06d00f4`) carry an uninstaller that can `exit 70` after
  restoring Homebrew ownership but before clearing state, leaving the next install a silent no-op.
  Reset such packages by hand.

## Lab Macs, releases and verification

- `macos26` and `macos27` are the lab guests, reachable only by `ProxyJump mbp14`. They run US Pacific
  local time and their DHCP addresses move: never pin one, resolve it with `ssh -G <alias>`. Because
  `log show --start` parses its argument in the host's local time, a UTC stamp returns zero lines with
  exit 0: use `/usr/bin/log show --last 10m`. macos27 cannot create the protected BAA reference key, so
  it never gets a push token; macos26 is the MDM lab Mac.
- GUI work on a guest goes through the peekaboo LaunchAgent daemon `boo.peekaboo.daemon` (a bare
  `peekaboo` over ssh cannot capture the screen): `ssh macos26 '/usr/local/bin/peekaboo <verb>
  <args> --bridge-socket <daemon.sock>'`, flags after the leaf command. `type` does not work: paste.
  Resolve an element and click it from the same snapshot, or the click fails `Snapshot is stale`.
  After a TCC change, `sudo launchctl kickstart -k gui/501/boo.peekaboo.daemon`.
- A `SecurityAgent` admin prompt holds Secure Input, so synthetic keystrokes (paste included) are
  dropped; `sudo profiles install` no longer exists. A configuration profile therefore only goes onto
  a guest by System Settings plus one human keystroke. An enrolment profile's SCEP challenge is valid
  for 15 minutes: mint it with the human already waiting.
- Restart the daemon before measuring convergence or any runtime surface: a daemon that failed closed
  at startup keeps polling and never starts its surfaces. Measure again after several minutes;
  inventory publication is change-triggered, so an empty table soon after an assignment means "not
  yet". A fleet with no Brewfile has no effective policy (`policy/effective` 404s) and the daemon never
  submits inventory, so every package surface is legitimately empty. Sequence daemon-dependent proofs
  after enrolment is proven. A daemon restart itself publishes inventory, so record baseline
  observation ids before restarting.
- A unix socket file proves nothing about a listener; `sudo lsof -U` does. Take a checked path from
  the source constant, not a previous report.
- The uninstaller is convergent but reports failure on runs that do work: `service-account-removal`
  `readbackFailed` (exit 70) is an impatient verification, so run it again. `endpoint-log-status-removal`
  `metadata` is the permanent wedge in packages built before `e233946`; recover with
  `sudo "/Library/Application Support/BrewMDM/brewmdm-install-lifecycle" install`. Read the stage,
  never just the exit code. APFS `st_dev` is not reboot-stable (the root inode is): identity checks on
  an installed prefix need `ATTR_VOL_UUID`. A reinstall creates a second active endpoint row.
- Release: `release-package.yml` is `workflow_dispatch` gated on the actor and declares eight required
  inputs (`version`, `minimum_agent_version`, `maximum_agent_version`, `minimum_macos_version`,
  `maximum_macos_version`, `channel`, `rollback_floor`, `build_variant`); an empty dispatch returns 422
  and creates no run. Seven are derivable from `docs/endpoint-update-release.md` (a bare `X.Y.Z` floor
  sorts above every prerelease build of that version); `rollback_floor` is operator-owned and every
  dispatched value is appended to that doc's ledger. The signing pool is `mbp14-1` and `mbp14-2`. A
  `curl (7)` to the secret store from a release job is a runner-side tailnet failure until proven
  otherwise. The OpenBao JWT mount is `gha/`, not `jwt/`; the roles bind `workflow_ref` to
  `release-package.yml@refs/heads/main`. A release makes eleven baseline calls to Apple's timestamp
  server and signs only after the full repository gate, so read the actual error before blaming the
  code. `Permission denied (publickey)` on a private-dependency checkout is an orphaned deploy key:
  read `gh api repos/m7kni/<repo>/keys` on the target, not the consumer.
- Tests: a double more permissive than its production counterpart passes by construction, and a
  fixture assembled from the fields your code reads never represents a third party's real response.
  Byte equality of two fixtures is not agreement between decoders. Count occurrences with `-o`/`-io`,
  never `-c`, which counts lines.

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
