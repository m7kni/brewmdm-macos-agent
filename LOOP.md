# Loop: brewmdm-macos-agent
guarded-paths: .github/workflows/**, justfile, LOOP.md, Sources/BrewMDMRootHelper/**, Packaging/**, Package.swift, Package.resolved, Scripts/check-ci-policy*.sh, Scripts/check-package-policy*.sh, Scripts/check-release-workflow-policy*.sh, Tests/BrewMDMBuildTests/BrewMDMAgentBuildProtocolRevisionTests.swift, Tests/BrewMDMLoggingTests/BrewMDMEndpointLogTests.swift
tier: guarded
gate: just check
ci-required: ci-success
release-on-push: no
deploy-on-push: no
grafana-stack: none
tracker: github
landing: pr

Maintainers: the tracker working model is `~/repos/agent-docs/docs/github-tracker.md`.

Gate notes: `just check` is the complete gate (install `just` 1.58.0 with `brew install just`). Its
packaging recipe resolves the protocol and agent-core checkouts through `Scripts/resolve-*-root.sh`.
Set `BREWMDM_PROTOCOL_ROOT` only where a test reads protocol vectors from the mirrored checkout (the
packaging and swift-test steps and the release gate); never set `BREWMDM_AGENT_CORE_ROOT`, and never
add either to make a resolver script pass. The package release is a manual `workflow_dispatch` (`release-package.yml`), never a push. The
repo holds identity, signing, Keychain custody and privilege-boundary code, so every task is guarded.

## Queue

- `just tracker queue`: open issues of `m7kni/brewmdm-macos-agent` at Status `Ready` on m7kni
  Project 2. `backlog/` is frozen.
- A charter selects by labels and Project fields, never a list of legacy ids; a row names `#N`;
  `just issue BMA-0074` resolves a legacy id. Only the root writes, through `just tracker`.
- Never queue the Renovate Dependency Dashboard (#70) or a `needs-triage` issue.

## Credentials

- OpenBao roles `brewmdm-macos-agent` (path `brewmdm/macos-agent`) and `brewmdm-macos-agent-production`
  (path `brewmdm/macos-agent-production`) hold the Apple signing identity, provisioning profile, notary
  key and the endpoint-update release key. The production key is read only by a production build. A
  loop never reads, mints or copies any of it; releases are dispatched by Rob. Reference credentials
  by path only, and mask by key name, never by matching inside a value.

## Traps

- **`#1` to `#68` are archived issues** (`docs/history/issues/`); the board starts at `#86`.
- **This repo holds the protocol pins, and counting them wrong half-lands a repin.** Count with
  `just pin-count <sha>` (`rg --hidden -io -F <sha> . -g '!backlog/**' -g '!docs/history/**' | wc -l`):
  `--hidden` is required because `.github/workflows/*.yml` holds most pins, `-o` counts occurrences
  rather than lines, and `-i` costs nothing. Acceptance for a repin is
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
  mutation path and never the root helper. The companion is read-only except that it may submit
  self-service catalogue requests only to the daemon over the existing status XPC channel. The
  daemon decides what to forward under its own policy. The companion executes nothing and adds no
  new privilege path or mach service.
- **There is no general brew wrapper.** `HomebrewContainmentInvocationGate` is a lease and mutex that
  maps only `install` and `uninstall`; nothing observes every brew invocation.
- **Cask install is fail-closed; cask upgrade runs only as a policy-admitted remote operation on an
  installed, outdated cask.** It goes through the containment coordinator, never a second path.
- **The Linux-neutral Swift source boundary lives in agent-core**, not in this repository; see its
  `Scripts/linux-neutral-targets.txt`.
- Agent versions are `X.Y.Z-wave.N.<sha>` prereleases ordered by full semver precedence; the one
  comparator is in `Sources/BrewMDMEndpointUpdate/EndpointUpdateTestRootVerifier.swift`. Do not write a second.
- `log` is a zsh builtin: use `/usr/bin/log` over ssh. Swift symbols are mangled: demangle before
  concluding a type is absent.
- Host fence, an allowlist of ssh aliases: `macos26`, `macos27`, the staging host and `mbp14` (signing
  Mac, runner host and the only route to the lab VMs, by `ProxyJump`). `macmini` is the disposable
  ADE lab host: touch it only with task-local authority naming it.
- Never remove a configuration profile or MDM enrolment on a lab guest in an unattended run:
  re-enrolment raises a SecurityAgent prompt that only a human keystroke clears.
- Restart the daemon (`sudo launchctl kickstart -k system/uk.brewmdm.daemon`) before measuring
  runtime behaviour, then measure again: inventory is change-triggered, so an empty table soon after
  an assignment means "not yet". A socket file proves no listener; `sudo lsof -U` does.
- Before stopping on a failure signature, grep the boards for it: a Done task may document it as
  benign (an uninstaller exit 70 often is). Probe the operation the work needs, with the credential
  it will use, and read the body: a token endpoint returning 200 proves no registry access.
- A local gate pass is not CI-green. A pre-checkout `429` or a `404` from a degraded GitHub API is
  not a verdict on the commit.
- A production signed release is Rob's every time. A dispatch that dies before the release gate
  spends no `rollback_floor`. Take a package digest from the build's own `.sha256` sidecar, never
  the upload log, and append every dispatched floor to the ledger in `docs/endpoint-update-release.md`.
- Never name a rival product in code, docs, tasks or UI prose; a vendor BrewMDM integrates with may
  be named. The one pre-existing external-manager exception is not extended.

## Mutexes

- **SwiftPM builds are a resource mutex, one at a time.** Concurrent lanes run focused tests; one owner
  runs `just check` against the integrated tree.
- The protected package build holds a single repo-wide concurrency group; never queue two dispatches.
  The signing pool (`mbp14-1`, `mbp14-2`) takes one release at a time.
- One GUI session at a time per lab guest (peekaboo).

## Lane brief

Write source and run focused tests only. Building, signing, notarising, deploying and any lab-host
action stay with the root.
