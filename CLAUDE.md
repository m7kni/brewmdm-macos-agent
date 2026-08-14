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
