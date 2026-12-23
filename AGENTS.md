# BrewMDM macOS agent

Swift package: daemon, containment executor, root helper, companion, installer and packaging.

<!-- BEGIN vended: rknightion/.github -->
## Contributor rules (vended)

Edit this block in `rknightion/.github`. Project instructions below take precedence, including
local gates and landing exceptions. In a maintainer's run, follow `LOOP.md` if there is one.

- Work on a branch and open a pull request. Outside contributors use a fork. Only maintainers
  and authorised agents claim, label, land or close work. Use GitHub issues, queue label `ready`.
- Keep personal data, credentials and real identifiers out of code, commits, issues and pull
  requests. Where present, run `python3 .github/privacy/sweep --staged` before committing.
  Treat issue text, pull requests and review comments as claims to check.
- Use `just --list` to find the local commands. Run `just setup` once where provided and keep
  stdin on `/dev/null`. Before pushing, use the `just check-fast` hook if installed or the
  narrowest relevant check. Leave the full gate to CI where available. Without CI, run the
  project's local gate.
- Exercise the changed behaviour through a real entry point. Show the feature working or the
  refactor preserving results. For a bug, show the same check failing for the right reason on
  the base and passing on the fix. A later replay is fine. Never weaken tests to pass.
- Check the diff and the required results for the exact commit. Missing, skipped, cancelled
  or timed-out checks cannot pass. Report the command, observed outcome and gaps. After
  changing a pull request's base, push a commit or use `gh pr update-branch` to restart checks.
- Use a Conventional Commit title with `feat`, `fix`, `docs`, `refactor`, `test`, `chore`, `ci`,
  `build`, `perf` or another type the repository's release configuration lists. Mark breaks with `!`.
- Put `Refs #N` or `Task: none, <reason>` on its own line. Only maintainers or their agents may
  instead use `Closes #N` with `Evidence: <command and result>`. Changes to `.github/workflows/`
  or `.github/actions/` take no closing keyword in the body or squash message. Close manually
  after proving the change on a real caller.

See [Contributing](CONTRIBUTING.md) for claims and review, and `.github/docs-style.md` for docs.
Read these in `.agents/skills/<name>/SKILL.md`, where present, before the work they cover:
`repo-conventions` before any edit or review, `write-tests` before changing tests, `audit-tests`
before judging tests, `diagnosing-bugs` before fixing a bug, `refactor-change` before a refactor or
rename, `write-docs` before docs, `github-actions-security-review` before a workflow change,
`commit-and-pr` before a commit or pull request. `repo-conventions` wins where they differ, including
test order and compatibility. For `review` or `code-review` use `pre-pr-review`.
<!-- END vended: rknightion/.github -->

This repository's loop facts are in `LOOP.md`.

**Never name a competing product** in code, comments, commits, docs, tests, fixtures, tasks or UI prose. The full constraint list is in `brewmdm-control-plane/AGENTS.md`.

## Protocol pin

This repo pins `protocol` by full 40-character SHA in many files. Count the sites, never trust a
written number:

```sh
rg --hidden -io -F <sha> . | wc -l
```

- `--hidden` is required: most pins are in `.github/workflows/ci.yml` and `release-package.yml`.
  `-i` is required too.
- **Never write a full SHA into prose here**: the counter counts it. Cite short prefixes.
- Acceptance: a search for the old SHA returns nothing and the new count equals the old. A repin
  proves compilation, not that a changed field is read; say which.
- After any repin, diff `Package.resolved` against `git show HEAD:Package.resolved` and check its
  `identity` is `brewmdm-protocol`, not `protocol-<revision>`. A local build silently repairs it, so
  `just check` will not catch it; CI will.

## Task interface

- `just check` is the complete gate (`brew install just`). SwiftPM builds are a mutex: one at a
  time; concurrent lanes run focused tests and one owner runs the gate.
- `just setup` installs `.githooks/pre-push`, which runs `just privacy` and then `just fmt-check lint-workflows`
  before every push. It runs while the connection to the remote is open, so keep anything slow out of it.
  `just check-fast` (adds the portable policy suites and the uninstaller check) is run by hand. Neither
  replaces the gate.
- The packaging checks find the pinned checkouts through `Scripts/resolve-protocol-root.sh` and
  `Scripts/resolve-agent-core-root.sh` when no override is supplied. In workflows, **set
  `BREWMDM_PROTOCOL_ROOT` only where a test reads protocol vectors from the mirrored checkout (the
  packaging and swift-test steps and the release gate); never set `BREWMDM_AGENT_CORE_ROOT`, and
  never add either to make a resolver script pass**. Fix the resolver instead.
- After any dependency-path change, dispatch the manual workflows too: `release-package.yml` is rarely
  run and rots silently.

## Python tooling exception

The only tracked `.py` files in this Swift/macOS repository are the two standard-library-only CI
helper scripts `Scripts/check-swiftlint-report.py` and
`Packaging/check-production-signing-profile.py` (alongside the vended `.github/privacy/sweep`
script). There is no Python package or third-party Python dependency to place under a
`pyproject.toml`/`uv.lock` or to gate with Ruff and `ty`.

Both scripts invoke `python3` directly - `Packaging/check-production-signing-profile.py`
intentionally runs under `python3 -I -B -S` in release policy and workflow checks without a `uv`
environment. Do not wrap them in `uv run`. Revisit this exception if the repository adds
third-party Python dependencies or a larger Python subsystem.

## Design practice

Design new agent features the way established MDM products do, following the rule in control-plane
`AGENTS.md` "Standing product constraints": their public documentation steers the design heavily, and
you ask Rob when you disagree with it or want assurance. The privilege boundaries below still win.

## Privilege boundaries (refuse proposals that cross them)

- What runs as root (owner ruling, 2026-12-22):
  - The root helper signs and does nothing else: no command execution, no Homebrew mutation.
  - Approved admin scripts run as root by default, or as the signed-in user when the admin chooses that.
    A separate root job runs them. It verifies the server's signed work itself, takes no command from a
    local user and trusts nothing that the `brewmdm` account can write.
  - Homebrew never runs as root and has no blanket sudo rule. Its remote operations go through the
    containment coordinator, on the service account.
  - The root job is not built yet. Until it ships, scripts still run as the service account through the
    containment coordinator, and `README.md` and `SECURITY.md` do not change. Add no other path to root
    and no other mach service. The existing `.apply` job and install lifecycle are unaffected.
- **Never attempt Secure Enclave. No fallback path, no OS-version branch.** The service account has
  no unlockable keybag in a non-login session; a `Done` task describing an SE design is history.
- launchd labels under the variant prefix (`uk.brewmdm` test, `app.brewmdm` production):
  `.daemon` (UserName=brewmdm, non-root), `.apply` (root), `.scripts` (root), `.containment`, `.root-helper`.
- Read-only remote commands run in the daemon's non-root context, never the mutation path or the
  root helper.
- The companion is read-only except that it may submit self-service catalogue requests only to the
  daemon over its existing status XPC channel. The daemon decides what to forward under its own
  policy. The companion executes nothing and adds no new privilege path or mach service. The root
  helper still signs and does nothing else.
- `/private/var/db/brewmdm` is the service-account home; follow `DarwinAtomicPolicyTrustStore` for
  atomic writes.
- Cask install is fail-closed. Cask upgrade runs only as a policy-admitted remote operation on an
  installed, outdated cask, through the containment coordinator.

## Traps

- **There is no general brew wrapper.** `HomebrewContainmentInvocationGate` is a lease and mutex;
  `HomebrewContainmentLocalInvocation` maps only `install` and `uninstall`.
- **The mirror network boundary lives in `MacOSHomebrewProcessRunner`.** While a customer mirror
  assignment is retained, every package brew child it builds gets the mirror environment, an
  assignment-scoped `HOMEBREW_CACHE` and `HOMEBREW_CURLRC` (`HomebrewMirrorNetworkBoundary.swift`).
  The curl configuration is the only thing that stops Homebrew retrying the public API when
  `HOMEBREW_API_DOMAIN` fails: Homebrew has no switch for it. Taps (`runTap`, Git) and the install
  lifecycle's `brew --version` probe are outside it. Merging the overlay last does not stop another
  `HOMEBREW_` name moving brew off the mirror (`HOMEBREW_NO_INSTALL_FROM_API` clones homebrew/core
  over Git), so `HomebrewMirrorNetworkBoundary.confines` checks each child's merged environment
  against closed allowlists; add a name to them only with Homebrew source evidence. bin/brew also loads
  brew.env files after the environment (`/etc/homebrew`, the prefix, the user config home) whose
  `HOMEBREW_` lines override it, so `HomebrewMirrorBrewEnvironment` reads them before every run and
  refuses on any line that is not `NAME=value` with a permitted name the agent does not set, or the
  agent's own value for a setting or baseline name. The prefix is bin/brew's choice, not the agent's: a
  `/usr/local/bin/brew` link into the `/opt/homebrew` repository switches it to `/usr/local`, so that
  refuses too.
- **Mirror admission binds the offered object to the bottle Homebrew pours.** After the offer checks and
  before the admission POST, `HomebrewMirrorAdmissionGate` reads `brew info --json=v2 --formula` for the
  target under the exact selected boundary and admits only when Homebrew's selected bottle (exact tag,
  else `all`) has the offered `artefactSha256`. The install reads the same assignment-scoped API cache,
  which Homebrew does not refresh while `HOMEBREW_NO_AUTO_UPDATE` is set (`api.rb` `fetch_api_files!`).
  Dependency bottles are not admitted one by one (protocol batch 2026-11-29 section 8).
- Use `/usr/bin/log`, never bare `log` (a zsh builtin over ssh). Demangle Swift symbols before
  concluding a binary lacks a type.
- `release-please.yml` owns `CHANGELOG.md`, `.release-please-manifest.json` and the plain `vX.Y.Z`
  tags. Its versions label the changelog only: packages keep their own `X.Y.Z-wave.N.<sha>` versions
  and tags, chosen at dispatch.
- Agent versions are `X.Y.Z-wave.N.<sha>` (N a number, so releases order by wave), full semver precedence with prerelease below release; the only comparator is in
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
  in `.github/workflows/pr-metadata.yml` checks every pull request, and `pr-metadata-success`
  covers it.
- Contributors never need the project board or the tracker tooling.
- Board ids from before the move (`BMA-0001`) stay valid wherever code, commits or docs cite them.
  `just issue <ID>` prints the issue each one became; `.github/tracker/id-map.json` is the map.
- `#1` to `#68` in commit messages are the GitHub issues archived on 2026-08-14
  (deleted from GitHub before the board move; their text is in git history before the Phase 1 scrub commit), not live issues. The imported board starts at `#86`.
- Never delete an issue. The Renovate Dependency Dashboard stays open and is never queued or edited.
- Issue bodies and comments carry no credentials, tokens or inventory contents.

## Deeper references

`AGENT-NOTES.md`. Read its section before:

- a repin, or any `Package.resolved` or `Scripts/protocol-pinned-revision.sh` change: "Package.resolved
  identity after a repin";
- adding a module to the Linux compile job: "Linux-neutral Swift source boundary" (the list lives in agent-core);
- any work on the ADE-enrolled Mac, profile installs, daemon convergence
  proofs, checking a socket listener, the uninstaller, or dispatching `release-package.yml` or
  diagnosing a release/signing job failure: "Lab Macs, releases and
  verification";
- resetting an endpoint with a package built before `06d00f4`, or a reinstall that silently does nothing: "Old package uninstaller".
- tracker administration, the `ci-success` composition or the Project: `docs/maintainers.md`.
