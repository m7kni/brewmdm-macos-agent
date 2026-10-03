# Loop: brewmdm-macos-agent
tier: guarded
gate: just check
ci-required: Installer service-bootstrap check, Installer uninstall check, Packaging checks, Policy checks, Swift tests (production), Swift tests (test), Workflow lint
release-on-push: no
deploy-on-push: no
receiver: https://loopwatch.m7kni.com
grafana-stack: none

Gate notes: `just check` is the complete gate (install `just` 1.58.0 with `brew install just`). Its
packaging recipe resolves the protocol and agent-core checkouts through `Scripts/resolve-*-root.sh`;
never "fix" a gate script by adding `BREWMDM_PROTOCOL_ROOT` or `BREWMDM_AGENT_CORE_ROOT` to a workflow
step. The package release is a manual `workflow_dispatch` (`release-package.yml`), never a push. The
repo holds identity, signing, Keychain custody and privilege-boundary code, so every task is guarded.

## Credentials

- OpenBao roles `brewmdm-macos-agent` (path `brewmdm/macos-agent`) and `brewmdm-macos-agent-production`
  (path `brewmdm/macos-agent-production`) hold the Apple signing identity, provisioning profile, notary
  key and the endpoint-update release key. The production key is read only by a production build. A
  loop never reads, mints or copies any of it; releases are dispatched by Rob.

## Traps

- **This repo holds the protocol pins, and counting them wrong half-lands a repin.** Count with
  `rg --hidden -i -F <sha> . -g '!backlog/**' -g '!docs/history/**' | wc -l`: `--hidden` is required
  because `.github/workflows/*.yml` holds most pins, and `-i` costs nothing. Acceptance for a repin is
  that a search for the old SHA returns nothing and the new count equals the old. Never write a full
  SHA into prose here; the counter counts it. A repin proves the repo compiles against the new
  revision, never that it reads a changed field.
- **Check `Package.resolved`'s `identity` by eye after any repin.** A revision-named mirror makes
  SwiftPM write `protocol-<revision>` where consumers require `protocol`. A local `swift build`
  rewrites it back, so local `just check` passes while CI's plain-checkout jobs read the committed
  bytes. Diff `Package.resolved` against `git show HEAD:Package.resolved`.
- **A rarely dispatched workflow rots silently.** After any dependency-path change, dispatch the manual
  workflows too, or move the resolution into the shared script.
- **The root helper signs and does nothing else.** No command execution, no Homebrew mutation.
- **Never attempt Secure Enclave, with no fallback path and no OS-version branch.** The fallback is
  banned too.
- **Read-only remote commands run in the daemon's non-root `brewmdm` context,** never the privileged
  mutation path and never the root helper. The companion is read-only with no new mach service.
- **There is no general brew wrapper.** `HomebrewContainmentInvocationGate` is a lease and mutex that
  maps only `install` and `uninstall`; nothing observes every brew invocation.
- **`Scripts/linux-neutral-targets.txt` is the one explicit Linux compile boundary.** `BrewMDMApp`,
  `BrewMDMXPC` and `BrewMDMRootHelper` are deliberately excluded; adding a module is a deliberate
  decision.
- Agent versions are `X.Y.Z-waveN.<sha>` prereleases ordered by full semver precedence; the one
  comparator is in `Sources/BrewMDMUpdate/EndpointUpdateTestRootVerifier.swift`. Do not write a second.
- `log` is a zsh builtin: use `/usr/bin/log` over ssh. Swift symbols are mangled: demangle before
  concluding a type is absent.

## Mutexes

- **SwiftPM builds are a resource mutex, one at a time.** Concurrent lanes run focused tests; one owner
  runs `just check` against the integrated tree.
- The protected package build holds a single repo-wide concurrency group; never queue two dispatches.
