# Loop: brewmdm-macos-agent
guarded-paths: .github/workflows/**, .github/workflow-policy/**, justfile, LOOP.md, Sources/BrewMDMRootHelper/**, Packaging/**, Package.swift, Package.resolved, Scripts/check-ci-policy*.sh, Scripts/check-package-policy*.sh, Scripts/check-release-workflow-policy*.sh, Tests/BrewMDMBuildTests/BrewMDMAgentBuildProtocolRevisionTests.swift, Tests/BrewMDMLoggingTests/BrewMDMEndpointLogTests.swift
tier: guarded
gate: just check
ci-required: ci-success, pr-metadata-success
ci-budget: 16m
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

- The queue is open GitHub issues labelled `ready`. The retired board is historical only.
- A queue row names `#N`; a legacy id (`BMA-0074`) resolves with `just issue <ID>`.
- Never queue the Dependency Dashboard (#70) or a `blocked`, `needs-owner` or `needs-triage` issue.

## Credentials

- OpenBao role `brewmdm-macos-agent` (path `brewmdm/macos-agent`) holds the Apple signing identity,
  provisioning profile and notary key. Each variant's endpoint-update release key has its own role and
  path (`brewmdm-macos-agent-update-test`, `brewmdm-macos-agent-production`), read only by a build of
  that variant. A loop never reads, mints or copies any of it; only the root dispatches a release. Reference credentials
  by path only, and mask by key name, never by matching inside a value. CI holds none: the protocol and
  agent-core dependencies are public.

## Traps

- **`#1` to `#68` are archived issues** (deleted from GitHub before the board move; their text is in git history before the Phase 1 scrub commit); the board starts at `#86`.
- **This repo holds the protocol pins, and counting them wrong half-lands a repin.** Count with
  `just pin-count <sha>` (`rg --hidden -io -F <sha> . | wc -l`):
  `--hidden` is required because `.github/workflows/*.yml` holds most pins, `-o` counts occurrences
  rather than lines, and `-i` costs nothing. Acceptance for a repin is
  that a search for the old SHA returns nothing and the new count equals the old. Never write a full
  SHA into prose here; the counter counts it. A repin proves the repo compiles against the new
  revision, never that it reads a changed field.
- **Check `Package.resolved`'s `identity` by eye after any repin.** A revision-named mirror makes
  SwiftPM write `protocol-<revision>` where the committed pin requires `brewmdm-protocol`. A local
  `swift build` rewrites it back, so local `just check` passes while CI's plain-checkout jobs read
  the committed bytes. Diff `Package.resolved` against `git show HEAD:Package.resolved`.
- **A rarely dispatched workflow rots silently.** After any dependency-path change, dispatch the manual
  workflows too, or move the resolution into the shared script.
- **The root helper signs and does nothing else.** No command execution, no Homebrew mutation. Admin scripts
  will run through a separate root job that is not built yet: `AGENTS.md` "Privilege boundaries" has the ruling.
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
- Host fence, an allowlist of ssh aliases: the staging host and the lab VMs `macos27` (latest macOS) and
  `macos-dev` (latest developer beta), which are VMPal VMs on the ADE-enrolled Mac. That Mac is the
  owner's own: touch it only with task-local authority naming it, and never destructively. The earlier
  lab hosts no longer exist.
- Never remove a configuration profile or MDM enrolment on the enrolled Mac in an unattended run:
  re-enrolment raises a SecurityAgent prompt that only a human keystroke clears.
- Restart the daemon (`sudo launchctl kickstart -k system/uk.brewmdm.daemon`) before measuring
  runtime behaviour, then measure again: inventory is change-triggered, so an empty table soon after
  an assignment means "not yet". A socket file proves no listener; `sudo lsof -U` does.
- Before stopping on a failure signature, grep the boards for it: a Done task may document it as
  benign (an uninstaller exit 70 often is). Probe the operation the work needs, with the credential
  it will use, and read the body: a token endpoint returning 200 proves no registry access.
- A local gate pass is not CI-green. A pre-checkout `429` or a `404` from a degraded GitHub API is
  not a verdict on the commit.
- The root dispatches test and production builds itself, one at a time, from a green `main`, and a
  lane never does (owner decision, 2026-12-23: a signed build needs no approval). A production build
  goes out only after the test build of the same commit has been proven on a test Mac. Record each
  dispatched version and floor in the ledger in `docs/endpoint-update-release.md` in the same session.
- What protects the signing jobs: the workflow starts only by `workflow_dispatch`, both jobs run only
  on `main` for one named actor, the `release-signing` environment admits only `main`, the OpenBao
  roles bind the repository, `main`, the trigger, a GitHub-hosted runner, that environment and the
  workflow file, and `Scripts/check-release-workflow-policy.sh` pins the shape of both jobs.
- A dispatch that dies before the release gate spends no `rollback_floor`. Take a package digest from
  the build's own `.sha256` sidecar, never the upload log.
- Never name a rival product in code, docs, tasks or UI prose; a vendor BrewMDM integrates with may
  be named. The one pre-existing external-manager exception is not extended.

## Mutexes

- Builds, tests and full-repo lints run in hosted CI only; local load is not a mutex.
- Every CI job names the GitHub-hosted image that `.github/hosted-ci.md` lists; never add another label.
- The protected package build holds a single repo-wide concurrency group; never queue two dispatches.
  Both of its jobs sign on a fresh GitHub-hosted `xcode-27` Mac behind the `release-signing`
  environment. No self-hosted signing pool remains.
- One GUI session at a time on the enrolled Mac.

## Lane brief

Before pushing, changed-file formatting and light lint only (`just --fmt --check`, `git diff --check`,
`actionlint` on changed workflows, `swiftlint lint` on changed files) may run locally; no tests,
no compiles, no typechecks, no full-repo lint, and no local-load or concurrency caps. Swift builds,
tests, Docker (`linux-neutral`), macOS checks (`installer`, `packaging`, `swift-test`),
building, signing, notarising, deploying and any lab-host action stay with hosted CI and the root.

Use the shared landing rules for CI waits and main. When red proof is required, run it in hosted CI via `red-proof.yml`. Local runs cannot replace it.

Re-sync per run.md plus: dependency repins (the protocol and agent-core pins).

## Focused red proof

Run hosted Swift red proofs (and focused fix replays) without queueing the full `ci.yml` Swift matrix:

```sh
gh workflow run red-proof.yml -f ref="$sha" -f run_pattern="$filter" [-f variant=test] [-f repeat=1]
```

- `ref`: pushed branch, tag, or commit SHA to check out and test.
- `run_pattern`: `swift test --filter` pattern (test target, class, or method); fails if 0 tests execute.
- `variant`: optional `BREWMDM_BUILD_VARIANT` (`test` or `production`, default `test`).
- `repeat`: optional number of runs in one job (1 to 50, default 1). The job stops at the first run that fails.
