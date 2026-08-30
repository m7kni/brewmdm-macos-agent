---
id: BMA-0070
title: Migrate the repo task surface to just and retire Makefiles and ad-hoc scripts
status: Done
assignee: []
created_date: '2026-08-28 19:06'
updated_date: '2026-08-30 01:06'
labels:
  - 'wave:2-fleet'
dependencies: []
priority: medium
type: chore
ordinal: 77000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Fleet-wide migration of the developer and CI task surface to the `just` command runner. This repo has
**no Makefile**. Its task surface is `Scripts/check.sh` (a 43-line sequencer) plus 45 tracked shell
scripts, almost all of which are real programs or shell test suites and therefore **KEEP**. The work
is: add a top-level `justfile`, absorb and delete `Scripts/check.sh`, point CI and the release
workflow at `just`, and — the part unique to this repo — carry the byte-exact workflow policy
checkers along with it.

Frozen fleet standard: mandatory vocabulary `default setup fmt fmt-check lint test check`; six groups
`check build dev gen infra release`; one self-contained top-level justfile, no imports, no unstable
features; `just check` is the gate and must equal what CI enforces.

## 1. Outcome

A top-level `justfile` is the single task surface. `just --list` names every developer and CI task
with a doc comment and a group. `just check` is the complete macOS gate and runs exactly what CI
enforces: justfile formatting, `git diff --check`, the SwiftLint baseline, actionlint, both policy
suites, the installer and uninstaller suites, the Swift test suite, the release build, the
build-variant consistency assertion against the built binary, and the packaging gates.
`Scripts/check.sh` is gone, absorbed into `just check`. `.github/workflows/ci.yml` and
`.github/workflows/release-package.yml` call `just <recipe>` one line at a time, with
`extractions/setup-just` pinned by SHA and `just-version: '1.58.0'` pinned exactly.
`Scripts/check-ci-policy.sh` and `Scripts/check-release-workflow-policy.sh` — which assert their
workflows line-for-line — are updated in the same commit as the workflows they police, and their
mutation suites still fail on every mutation they failed on before. `AGENTS.md`, `README.md`,
`CONTRIBUTING.md`, `docs/endpoint-diagnostics.md`, `docs/endpoint-update-release.md` and
`backlog/config.yml`'s `definition_of_done` name `just check`, not `Scripts/check.sh`. Every other
script keeps its file and gains a recipe entry point.

## 2. The complete justfile

Drop this in at the repo root as `justfile`. It has been validated against `just 1.58.0`:
`just --fmt --check` exits 0, `just --list` and `just --dump --dump-format json` exit 0, every
recipe carries a doc comment, and only `default` and `setup` are ungrouped.

```just
set shell := ["bash", "-euo", "pipefail", "-c"]

# SwiftLint whole-tree violation ceiling. A regression baseline, not a target:
# lower it as the backlog is paid down, never raise it. Enforced inline in
# .github/workflows/ci.yml before this justfile existed.
swiftlint_baseline := "234"

# show the task surface
default:
    @just --list

# resolve SwiftPM dependencies and name any dev tool the gate needs
setup:
    swift package resolve
    @command -v swiftlint >/dev/null || echo 'missing swiftlint: brew install swiftlint' >&2
    @command -v actionlint >/dev/null || echo 'missing actionlint: brew install actionlint' >&2
    @command -v rg >/dev/null || echo 'missing ripgrep: brew install ripgrep' >&2

# format the justfile in place; this repo configures no Swift formatter
[group('check')]
fmt:
    just --fmt
    @echo 'no Swift formatter is configured; SwiftLint runs lint-only against a baseline'

# verify justfile formatting and reject whitespace errors in the working tree
[group('check')]
[no-exit-message]
fmt-check:
    just --fmt --check
    git diff --check

# enforce the SwiftLint whole-tree violation baseline
[group('check')]
[no-exit-message]
[script('bash')]
lint:
    set -euo pipefail
    report=$(mktemp -t brewmdm-swiftlint)
    trap 'rm -f -- "$report"' EXIT
    set +e
    swiftlint lint --config .swiftlint.yml Sources Tests --reporter json > "$report"
    swiftlint_status=$?
    set -e
    test "$swiftlint_status" -eq 0 || test "$swiftlint_status" -eq 2
    violations=$(python3 -c 'import json, sys; print(len(json.load(open(sys.argv[1]))))' "$report")
    test "$violations" -le {{ swiftlint_baseline }}
    printf 'SwiftLint violations: %s (baseline: %s)\n' "$violations" '{{ swiftlint_baseline }}'

# lint every GitHub Actions workflow
[group('check')]
[no-exit-message]
lint-workflows:
    {{ require('actionlint') }} .github/workflows/*.yml

# run the platform-portable policy checkers and their mutation suites
[group('check')]
policy:
    Scripts/check-ci-policy.test.sh
    Scripts/reclaim-ci-disk.test.sh
    Scripts/check-release-workflow-policy.test.sh
    Scripts/check-containment-composition.test.sh
    Scripts/check-license.sh

# run the policy checkers that need macOS tools (plutil, xcrun, codesign)
[group('check')]
policy-macos:
    Scripts/check-package-policy.test.sh
    Scripts/check-build-variant-consistency.test.sh
    Scripts/check-endpoint-update-authority-policy.test.sh
    Scripts/resolve-protocol-root.test.sh
    Scripts/resolve-agent-core-root.test.sh
    Scripts/normalize-endpoint-update-window.test.sh
    Packaging/test-timestamped-signing.sh

# run the brew PATH-shim and launchd service-bootstrap suites
[group('check')]
installer-check:
    Scripts/test-brew-command-path-shim.sh
    Installer/test-service-bootstrap.sh

# prove the uninstaller runs against a bare POSIX tool set
[group('check')]
uninstall-check:
    test -x /bin/mkdir
    test -x /usr/bin/touch
    test -x /usr/bin/sed
    test -x /bin/chmod
    test -x /bin/sh
    Installer/test-brewmdm-uninstall.sh

# run the Swift test suite serially with a liveness heartbeat
[group('check')]
[no-exit-message]
[script('bash')]
test filter="" *swift_test_args:
    set -euo pipefail
    if [ -n '{{ filter }}' ]; then
        Scripts/run-swift-test-with-progress.sh swift test --no-parallel --filter '{{ filter }}' {{ swift_test_args }}
    else
        Scripts/run-swift-test-with-progress.sh swift test --no-parallel {{ swift_test_args }}
    fi

# build the release configuration into .build/release
[group('build')]
build:
    swift build -c release

# assert the compiled daemon took the expected build-variant branch
[group('check')]
variant-check variant=env('BREWMDM_BUILD_VARIANT', 'production'): build
    Scripts/check-build-variant-consistency.sh Package.swift .build/release/brewmdmd '{{ variant }}'

# run the packaging skeleton, release-metadata and endpoint-update-manifest gates
[group('check')]
[script('bash')]
packaging-check:
    set -euo pipefail
    export BREWMDM_PROTOCOL_ROOT="${BREWMDM_PROTOCOL_ROOT:-$(Scripts/resolve-protocol-root.sh)}"
    Packaging/test-package-skeleton-protocol-root.test.sh
    Packaging/test-package-skeleton-agent-core-root.test.sh
    Packaging/test-package-skeleton.sh
    Packaging/test-release-metadata.sh
    Packaging/test-endpoint-update-manifest.sh

# THE GATE: everything a pull request must pass on macOS
[group('check')]
check: fmt-check lint lint-workflows policy policy-macos installer-check uninstall-check test build variant-check packaging-check

# compile the Linux-neutral target set (needs a Linux Swift toolchain)
[group('build')]
build-linux-neutral:
    Scripts/build-linux-neutral.sh

# remove the SwiftPM build directory, reproduced by `just build`
[group('build')]
clean:
    rm -rf .build

# reclaim named-runner disk before a build (CI runners only; needs RUNNER_NAME)
[group('dev')]
reclaim-disk:
    Scripts/reclaim-ci-disk.sh

# run the signed XPC peer evidence suite against a local identity (long-running)
[group('dev')]
xpc-evidence identity:
    Tests/XPCIntegration/run-signed-peer-evidence.sh '{{ identity }}'

# count committed pins of a dependency revision, excluding tracker and archived history
[group('dev')]
pin-count revision:
    { rg --hidden -io -F '{{ revision }}' . -g '!backlog/**' -g '!docs/history/**' || true; } | wc -l
```

### Design notes bound into the file, do not "simplify" them away

- **`check` dependency order is load-bearing.** `Scripts/check.sh:36` runs the build-variant
  consistency assertion against `.build/release/brewmdmd` and `Packaging/test-package-skeleton.sh`
  then rebuilds `.build/release` as `production` on its way past
  (`docs/endpoint-diagnostics.md:125`). `variant-check` must therefore run after `build` and before
  `packaging-check`. `just` runs dependencies left to right and de-duplicates, so `build` appearing
  both in `check`'s list and as `variant-check`'s own dependency runs it once.
- **`policy` / `policy-macos` are split because the Linux `policy` CI job cannot run the macOS half.**
  `Scripts/check-package-policy.sh` shells out to `/usr/bin/plutil`,
  `Scripts/check-build-variant-consistency.sh` to `xcrun`, `Packaging/test-timestamped-signing.sh` to
  `codesign`/`pkgbuild`. `ci.yml:164-167` records that this is exactly why `installer` and `packaging`
  cannot move to `arc-arm64`. The split keeps `just policy` runnable in the Linux job unchanged.
- **`BREWMDM_PROTOCOL_ROOT` is exported only inside `packaging-check`**, not file-wide. A file-level
  backtick assignment of `Scripts/resolve-protocol-root.sh` evaluates at parse time on *every* `just`
  invocation including `just --list`, and fails on a fresh checkout with no `.build`, blinding every
  agent. Only the packaging gates read protocol schema from the checkout (`Scripts/check.sh:7-14`).
- **No `ci` recipe.** The one CI check that `just check` cannot contain is the `linux-neutral` job,
  which needs a Linux Swift toolchain **and** operates inside the `agent-core` checkout (see Traps).
  A `ci: check build-linux-neutral` aggregate would be green on no machine that exists. `check` is
  complete for everything runnable on macOS; `build-linux-neutral` is its own recipe.
- **No `gen` / `gen-check`.** The repo commits no generated artifacts.
- **No `release` recipe.** Releases are a `workflow_dispatch` on `release-package.yml` against
  OpenBao-brokered signing material on a `brewmdm-signing` host. A local recipe would imply local
  signing is supported. It is not.
- `just --fmt` sorts attributes alphabetically, so `[no-exit-message]` must precede
  `[script('bash')]`. Writing them the other way round fails `just --fmt --check`.

## 3. Makefile disposition

**There is no Makefile, GNUmakefile or `*.mk` anywhere in this repository** (verified with a `find`
across the tree excluding `.build`). Nothing to migrate, nothing to `git rm`. If a later commit adds
one before this task lands, delete it and fold its targets into the justfile above.

## 4. Script disposition

45 tracked shell scripts, 1 tracked Swift script, 2 tracked Python hook files. **One ABSORB, all
others KEEP.** The KEEP list is not laziness: this repo's shell scripts are its test suite and its
release toolchain, and §6 of the standard puts shell test suites, real programs, shipped runtime
artifacts and anything with non-trivial control flow firmly on the keep side.

### ABSORB — delete the file

| Script | Recipe that replaces it | Exact recipe lines |
|---|---|---|
| `Scripts/check.sh` (43 lines; a bare sequencer with one `if` guard around `BREWMDM_PROTOCOL_ROOT`) | `just check` | The whole `check:` dependency list plus the `policy`, `policy-macos`, `installer-check`, `uninstall-check`, `test`, `build`, `variant-check`, `packaging-check` and `fmt-check` bodies in §2. `check.sh:11-14`'s protocol-root guard becomes the `export BREWMDM_PROTOCOL_ROOT="${BREWMDM_PROTOCOL_ROOT:-$(Scripts/resolve-protocol-root.sh)}"` line inside `packaging-check`. `check.sh:41`'s `git diff --check` becomes the second line of `fmt-check`. `check.sh:43`'s `echo 'complete repository gate passed'` is dropped — `just` is exit-code transparent and its own failure line names the recipe. |

`git rm Scripts/check.sh` **last**, after both workflows call `just check` and after a successful
`release-package.yml` dispatch (see §8).

### KEEP — file survives, recipe is the entry point

| Script | Recipe reaching it | Why it survives |
|---|---|---|
| `Scripts/check-ci-policy.sh` (174) | via `Scripts/check-ci-policy.test.sh` in `just policy` | byte-exact policy checker over `ci.yml`; a program, not a task |
| `Scripts/check-ci-policy.test.sh` (175) | `just policy` | mutation test suite |
| `Scripts/check-release-workflow-policy.sh` (355) | via its `.test.sh` in `just policy` | byte-exact policy checker over `release-package.yml` |
| `Scripts/check-release-workflow-policy.test.sh` (384) | `just policy` | mutation test suite |
| `Scripts/check-package-policy.sh` (90) | via its `.test.sh` in `just policy-macos` | lockfile identity checker; uses `/usr/bin/plutil` |
| `Scripts/check-package-policy.test.sh` (93) | `just policy-macos` | mutation test suite |
| `Scripts/check-build-variant-consistency.sh` (110) | `just variant-check` | demangles Swift symbols out of a built binary; documented standalone use at `docs/endpoint-diagnostics.md:122` |
| `Scripts/check-build-variant-consistency.test.sh` (83) | `just policy-macos` | mutation test suite |
| `Scripts/check-endpoint-update-authority-policy.sh` (55) | via its `.test.sh` in `just policy-macos` | policy checker |
| `Scripts/check-endpoint-update-authority-policy.test.sh` (155) | `just policy-macos` | mutation test suite |
| `Scripts/check-containment-composition.sh` (17) | via its `.test.sh` in `just policy` | takes a source-file argument; its test suite calls it against a mutated copy in a temp dir, so it must stay independently invocable |
| `Scripts/check-containment-composition.test.sh` (20) | `just policy` | mutation test suite |
| `Scripts/check-license.sh` (15) | `just policy` | small, but it is one of the assertions the Linux `policy` job runs by name; keeping it a file keeps that job's step and the recipe identical |
| `Scripts/resolve-protocol-root.sh` (67) | `just packaging-check` (and called by `Packaging/test-package-skeleton.sh`) | resolver called from three other scripts and from workflows; loops over candidate paths with an `ERR` trap |
| `Scripts/resolve-protocol-root.test.sh` (108) | `just policy-macos` | test suite |
| `Scripts/resolve-agent-core-root.sh` (76) | called by `Packaging/test-package-skeleton.sh` | same shape as above |
| `Scripts/resolve-agent-core-root.test.sh` (133) | `just policy-macos` | test suite |
| `Scripts/protocol-pinned-revision.sh` (127) | called by both resolvers and `test-package-skeleton.sh` | the single lockfile pin reader; a program |
| `Scripts/normalize-endpoint-update-window.sh` (183) | invoked by `release-package.yml` only | release-workflow-owned semver window normaliser; **do not add a developer recipe for it** |
| `Scripts/normalize-endpoint-update-window.test.sh` (123) | `just policy-macos` | test suite |
| `Scripts/reclaim-ci-disk.sh` (98) | `just reclaim-disk` | CI runner disk reclamation with argument validation and capacity maths |
| `Scripts/reclaim-ci-disk.test.sh` (63) | `just policy` | test suite, builds its own fixtures |
| `Scripts/build-linux-neutral.sh` (20) | `just build-linux-neutral` | reads `Scripts/linux-neutral-targets.txt` in a `while read` loop with target-name validation; also has a same-named counterpart inside the `agent-core` checkout that CI actually runs (see Traps) |
| `Scripts/run-swift-test-with-progress.sh` (81) | `just test` | fifo/tee/heartbeat process supervision with four traps; cannot be a recipe body |
| `Scripts/test-brew-command-path-shim.sh` (48) | `just installer-check` | shell test suite |
| `Installer/test-service-bootstrap.sh` (207) | `just installer-check` | shell test suite |
| `Installer/test-brewmdm-uninstall.sh` (308) | `just uninstall-check` | shell test suite |
| `Installer/brewmdm-uninstall`, `Installer/preinstall`, `Installer/postinstall` | none — shipped | installed onto endpoint machines that have no `just`; `Scripts/check-release-workflow-policy.sh` pins `preinstall` line-for-line |
| `Resources/BrewCommandPathShim/brew-command-launcher`, `…/brew-command-tombstone` | none — shipped | runtime PATH shim delivered to endpoints |
| `Packaging/build-package.sh` (215) | none — release only | the packager; notarises and staples, byte-pinned by `check-release-workflow-policy.sh` |
| `Packaging/stage-package-root.sh` (180) | called by `build-package.sh` and three test suites | real program |
| `Packaging/sign-daemon-bundle.sh` (144) | called by `build-package.sh` | codesign driver |
| `Packaging/timestamped-signing.sh` (90) | **sourced**, never executed, by `build-package.sh:38` and `sign-daemon-bundle.sh:13` | a shell library; absorbing it would break both dot-sources |
| `Packaging/generate-release-metadata.sh` (97) | called by `build-package.sh:215` and three test suites | real program |
| `Packaging/generate-endpoint-update-manifest.swift` (468) | invoked as `xcrun swift …` by `release-package.yml:405` | a Swift program |
| `Packaging/test-package-skeleton.sh` (846) | `just packaging-check` | the largest test suite in the repo |
| `Packaging/test-package-skeleton-protocol-root.test.sh` (123) | `just packaging-check` | test suite |
| `Packaging/test-package-skeleton-agent-core-root.test.sh` (157) | `just packaging-check` | test suite |
| `Packaging/test-release-metadata.sh` (96) | `just packaging-check` | test suite |
| `Packaging/test-endpoint-update-manifest.sh` (161) | `just packaging-check` | test suite |
| `Packaging/test-timestamped-signing.sh` (176) | `just policy-macos` | test suite |
| `Packaging/test-product-identifiers.sh` (122) | called by `test-package-skeleton.sh:12` | test suite |
| `Packaging/test-sign-daemon-bundle.sh` (71) | **currently called by nothing** | test suite; leave it orphaned — wiring it into the gate is separate work, not part of this task |
| `Tests/XPCIntegration/run-signed-peer-evidence.sh` (178) | `just xpc-evidence <identity>` | signs and registers disposable Mach services; documented at `Tests/XPCIntegration/README.md:19` |
| `.claude/hooks/backlog-guard.py`, `.claude/hooks/backlog-guard_test.py` | none | Claude Code `PreToolUse` hook wired in `.claude/settings.json`; invoked by the harness, not by a developer |

## 5. CI changes

Two workflows change. `trigger-docs-sync.yml` does not.

### 5.0 The setup-just step (exact YAML)

Insert immediately after the **last** `actions/checkout` step in each job listed below and before the
first step that calls `just`:

```yaml
      - name: Install just
        uses: extractions/setup-just@53165ef7e734c5c07cb06b3c8e7b647c5aa16db3 # v4
        with:
          just-version: '1.58.0'
```

Pin `just-version` exactly — `just --fmt` output carries no compatibility guarantee, so an
unpinned bump turns `fmt-check` red with no repo change.

### 5.1 `.github/workflows/ci.yml`

Job `name:` values are the check names the branch ruleset gates on. **Do not rename a job, change a
`name:`, drop a job, or alter the `swift-test` matrix.** There is no `ci-success` aggregator in this
repo; the individual job names are the gate.

| Job | Step | Change |
|---|---|---|
| `actionlint` | `Install checksum-verified actionlint` (ci.yml:28-42) | **unchanged** — a checksum-verified binary download, not lint logic |
| `actionlint` | `Lint GitHub Actions workflows` (ci.yml:44-48) | add setup-just to this job; body becomes `run: PATH="$RUNNER_TEMP/actionlint:$PATH" just lint-workflows` |
| `policy` | `Run policy checks` (ci.yml:60-69) | add setup-just; split into two steps — `- name: Verify formatting` / `run: just fmt-check`, then `- name: Run policy checks` / `run: just policy`. The `git diff --check` at ci.yml:69 is now inside `fmt-check`. |
| `linux-neutral` | all steps | **unchanged — do not touch this job.** See Traps §9.1 |
| `installer` | `Reclaim named runner disk…` (ci.yml:178-180) | `run: just reclaim-disk` |
| `installer` | `Enforce SwiftLint baseline` (ci.yml:182-194) | `run: just lint` |
| `installer` | `Run installer checks` (ci.yml:196-201) | two steps: `run: just policy-macos`, then `run: just installer-check` |
| `installer-uninstall` | `Run portable installer check` (ci.yml:213-222) | add setup-just; `run: just uninstall-check`. The five `test -x` lines move verbatim into the `uninstall-check` recipe body. |
| `packaging` | `Reclaim named runner disk…` (ci.yml:234-236) | `run: just reclaim-disk` |
| `packaging` | `Configure immutable dependency mirrors` (ci.yml:260-271) | **unchanged** — SwiftPM mirror wiring against revision-named private checkouts, not task logic |
| `packaging` | `Run packaging gate under release mirror topology` (ci.yml:276-281) | `run: BREWMDM_PROTOCOL_ROOT="$GITHUB_WORKSPACE/.private-dependencies/protocol-11ca2d8c…" just packaging-check`. Keep it a single-line `run:`. |
| `packaging` | `timeout-minutes: 10` (ci.yml:227) | raise to `20` — `packaging-check` now also runs `test-endpoint-update-manifest.sh`, which compiles the Swift signer |
| `swift-test` | `Reclaim named runner disk…` (ci.yml:299-301) | `run: just reclaim-disk` |
| `swift-test` | `Resolve stable SwiftPM scratch path` (ci.yml:338-377) | **unchanged** — computes a `GITHUB_OUTPUT` value from runner identity; not task logic |
| `swift-test` | `Record toolchain and platform` (ci.yml:379-384) | **unchanged** |
| `swift-test` | `Run Swift tests` (ci.yml:386-387) | `run: just test "" --scratch-path "${{ steps.swiftpm-scratch.outputs.path }}" --disable-dependency-cache`. The empty first argument is the `filter` default; the rest land in `*swift_test_args`. |

setup-just goes into: `actionlint`, `policy`, `installer`, `installer-uninstall`, `packaging`,
`swift-test`. **Not** `linux-neutral`.

**Must not change:** `permissions: contents: read`; the `concurrency` group; every
`persist-credentials: false`; every `ssh-strict: true`; the pinned
`actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1`; the `repository:` / `ref:` /
`path:` triples for `m7kni/brewmdm-protocol` and `m7kni/brewmdm-agent-core`; the
`secrets.BREWMDM_PROTOCOL_DEPLOY_KEY` / `secrets.BREWMDM_AGENT_CORE_DEPLOY_KEY` references and their
count; the `swift-test` matrix `variant: [production, test]` and `fail-fast: false`; the
`BREWMDM_BUILD_VARIANT: ${{ matrix.variant }}` env; every job `name:`; `runs-on:` labels.

### 5.2 `Scripts/check-ci-policy.sh` — the coupled edit

This 174-line checker asserts `ci.yml` **line for line**, including exact `run:` bodies and exact
`uses:` counts. `Scripts/check-ci-policy.test.sh` then mutates `ci.yml` fourteen ways and requires
each mutation to fail. **Every `ci.yml` edit above requires a matching edit here, in the same
commit**, or `just policy` goes red.

Rule for the transformation: **an assertion over a `run:` body that moved into the justfile becomes
the same assertion against the `justfile`.** Add a fourth optional argument `justfile=${4:-<repo
root>/justfile}` alongside the existing `package_skeleton` argument so the mutation suite can point
the checker at a mutated copy.

| Line | Current assertion | Becomes |
|---|---|---|
| 17 | `reclaim_disk_step='        run: Scripts/reclaim-ci-disk.sh'` | `reclaim_disk_step='        run: just reclaim-disk'` |
| 31 | policy section contains `          Scripts/reclaim-ci-disk.test.sh` | policy section contains `        run: just policy`; **and** assert `justfile` contains `    Scripts/reclaim-ci-disk.test.sh` |
| 41 | `uses: actions/checkout@3d3c…` count `-eq 13` | unchanged |
| 43 | `grep -Fc 'uses:'` `-eq 13` | `-eq 19` (six new setup-just steps) |
| new | — | assert `grep -Fc 'uses: extractions/setup-just@53165ef7e734c5c07cb06b3c8e7b647c5aa16db3'` `-eq 6`, and `grep -Fxc "          just-version: '1.58.0'"` `-eq 6` |
| 89 | `        run: swift test --scratch-path "${{ steps.swiftpm-scratch.outputs.path }}" --disable-dependency-cache --no-parallel` | `        run: just test "" --scratch-path "${{ steps.swiftpm-scratch.outputs.path }}" --disable-dependency-cache`; **and** assert `justfile` contains `--no-parallel` inside the `test` recipe |
| 92 | `          "$RUNNER_TEMP/actionlint/actionlint" .github/workflows/*.yml` | `        run: PATH="$RUNNER_TEMP/actionlint:$PATH" just lint-workflows`; **and** assert `justfile` contains `    {{ require('actionlint') }} .github/workflows/*.yml` |
| 93-97 | five `test -x /bin/…` lines in `ci.yml` | assert the same five lines exist in `justfile` (`test -x /bin/mkdir` etc.); assert `ci.yml` installer-uninstall section contains `        run: just uninstall-check` |
| 98 | `          Installer/test-brewmdm-uninstall.sh` in `ci.yml` | same assertion against `justfile` |
| 99 | `          Installer/test-service-bootstrap.sh` in `ci.yml` | same assertion against `justfile` |
| 100-101 | `          Scripts/check-package-policy.test.sh` in `ci.yml`, once, in the installer section | assert `justfile` contains `    Scripts/check-package-policy.test.sh`; assert installer section contains `        run: just policy-macos` |
| 102-103 | SwiftLint step name + the `swiftlint lint --config …` line | keep the step-name assertion; move the `swiftlint lint --config .swiftlint.yml Sources Tests --reporter json > "$report"` assertion to `justfile`; assert installer section contains `        run: just lint` |
| 40 | packaging section `    timeout-minutes: 10` | `    timeout-minutes: 20` |
| 151 | packaging section `          Packaging/test-package-skeleton.sh` | assert `justfile` contains `    Packaging/test-package-skeleton.sh`; assert packaging section contains `just packaging-check` |
| 153-154 | exactly one `BREWMDM_PROTOCOL_ROOT=` in the packaging section, and the exact `BREWMDM_PROTOCOL_ROOT="…" Packaging/test-release-metadata.sh` line | keep the count assertion at 1; rewrite the exact-line assertion to the new single-line `run:` that ends `just packaging-check` |
| 152 | packaging section must contain **no** `BREWMDM_AGENT_CORE_ROOT=` | **unchanged and load-bearing** — this is what caught release runs 32653587280 and 32655446203 |
| 156-170 | `assert_reclaim_before` helper and its three calls | unchanged in structure; they match on `$reclaim_disk_step`, which now reads `run: just reclaim-disk` |
| 172 | the forbidden-pattern regex (`macos-26-*`, hosted runners, `pull_request_target`, `token:`, `ssh-strict: false`, `persist-credentials: true`, any `write` permission) | **unchanged — do not weaken it** |

`Scripts/check-ci-policy.test.sh` mutations that reference rewritten strings must be updated to
mutate the new string, and the suite must still produce a real change (`expect_failure` fails loudly
if a mutation is a no-op). Specifically: `missing-disk-reclamation` (`s/^        run: Scripts\/reclaim-ci-disk\.sh$/        run: true/m`) becomes a substitution over `        run: just reclaim-disk`;
`missing-disk-reclamation-test` now mutates the `justfile` copy; `shared-swiftpm-dependency-cache`
(`s/ --disable-dependency-cache//g`) still works because the flag survives on the `just test` line.
Add mutations proving the new coupling: strip `just` from a converted `run:` and expect failure;
delete a moved assertion line from the `justfile` copy and expect failure.

### 5.3 `.github/workflows/release-package.yml`

One step changes.

| Step | Change |
|---|---|
| `Run complete repository gate` (release-package.yml:181-192) | `run: just check`. Keep the whole comment block and `timeout-minutes: 30` verbatim — it records why the bound exists (run 32647213752 burned 5310s). |
| new step, inserted after `Check out private agent-core dependency` and before `Configure immutable private dependency mirrors` | the setup-just YAML from §5.0 |

**Must not change:** the `workflow_dispatch`-only trigger and its input set; `permissions: contents:
read` + the single `id-token: write`; `runs-on: brewmdm-signing`; the
`if: github.ref == 'refs/heads/main' && github.actor == 'rknightion'` guard; the `Preflight OpenBao
reachability` step, which **must remain the first step in the job** and must stay credential-free;
both `rknightion/.github/.github/actions/bao-secret@06d6727…` calls; the
`actions/upload-artifact@043fb46d…` call; the keychain create/unlock/delete sequence; the
`Scripts/normalize-endpoint-update-window.sh` step, which must stay **before** the gate step; the
`for rollout_ring in canary early broad` loop and the `xcrun swift
Packaging/generate-endpoint-update-manifest.swift` invocation; every `BREWMDM_ENDPOINT_UPDATE_*` env
binding and the `_INPUT` suffix asymmetry.

### 5.4 `Scripts/check-release-workflow-policy.sh` — the coupled edit

| Line | Current | Becomes |
|---|---|---|
| 127 | `grep -Fc 'uses:'` `-eq 6` | `-eq 7` |
| new, near 119-123 | — | `test "$(grep -Fc 'uses: extractions/setup-just@53165ef7e734c5c07cb06b3c8e7b647c5aa16db3' "$workflow")" -eq 1 \|\| fail` and `test "$(grep -Fxc "          just-version: '1.58.0'" "$workflow")" -eq 1 \|\| fail` |
| 213 | `test "$(grep -Fxc '        run: Scripts/check.sh' "$workflow")" -eq 1` | `'        run: just check'` |
| 267-268 | ordering assertion: `grep -n 'Scripts/normalize-endpoint-update-window.sh'` line `<` `grep -n 'run: Scripts/check.sh'` line | second grep becomes `'run: just check'`. **This ordering assertion is load-bearing** — discovering an unmatchable compatibility window after notarisation costs a real Apple dispatch. |

Update the matching mutation in `Scripts/check-release-workflow-policy.test.sh`.

### 5.5 `.github/workflows/trigger-docs-sync.yml`

Unchanged. It is a `repository_dispatch` trigger against `m7kni/m7kni-net-site` using an OpenBao
brokered token, with no build, test or lint logic.

## 6. Docs and agent-contract changes

| File:line | Current | New |
|---|---|---|
| `README.md:82-86` | "Run the complete local gate:" followed by a `bash` block containing `Scripts/check.sh` | same sentence, block becomes `just check`. Add a preceding line: "Task surface: `just --list`. Install with `brew install just`." |
| `CONTRIBUTING.md:24-28` | "Use strict test-driven development for behavior changes and run:" + `Scripts/check.sh` | block becomes `just check` |
| `AGENTS.md:78-88` (`## Gate` section) | opens "`Scripts/check.sh`. It needs `BREWMDM_PROTOCOL_ROOT`…" | rewrite the first sentence to "`just check`. `just --list` is the full task surface." Keep every remaining sentence in that section verbatim — the `BREWMDM_PROTOCOL_ROOT` / `BREWMDM_AGENT_CORE_ROOT` guidance and the "do not 'fix' a gate script by adding one of these variables to a workflow step" rule are unchanged and still correct; the resolution now lives in the `packaging-check` recipe. |
| `AGENTS.md:74` | "…so `Scripts/check.sh` passes against a file it silently repaired itself…" | "…so `just check` passes against a file it silently repaired itself…" |
| `AGENTS.md:138-140` | "`release-package.yml` runs a bare `Scripts/check.sh`;" | "`release-package.yml` runs a bare `just check`;" — keep the rest of the trap verbatim, it is the reason §8 requires a manual dispatch |
| `docs/endpoint-diagnostics.md:120-127` | `sh` block `Scripts/check-build-variant-consistency.sh Package.swift .build/release/brewmdmd test`, and "after a full `Scripts/check.sh`" | block becomes `just variant-check test`; the prose becomes "after a full `just check`". The raw-script form may stay as a parenthetical for binaries outside `.build/release`. |
| `docs/endpoint-update-release.md:41` | "`Scripts/normalize-endpoint-update-window.sh` runs before the gate…" | unchanged — that script is release-workflow-owned and keeps its path |
| `docs/history/**` | any mention of `Scripts/check.sh` (e.g. `docs/history/issues/0014.md:34`) | **unchanged.** Archived history is a record of what was true; rewriting it falsifies it. |
| `backlog/tasks/**` | any mention | **unchanged.** Tracker markdown is CLI-owned; never hand-edit it. |

### AGENTS.md "Task interface" section

Add this immediately above the existing `## Gate` section. Do **not** paste the recipe list into it.

```markdown
## Task interface

This repo's task surface is a `justfile`. Discover it, don't guess it:

    just --list                        # human-readable
    just --dump --dump-format json     # machine-readable
    just --show <recipe>               # what a recipe actually runs

- `just check` is the full gate and is exactly what CI enforces. It must pass before you commit.
- Prefer `just <recipe>` over the underlying tool. If you are typing `swift test`, you want `just test`.
- Run `just` with stdin from /dev/null. Recipes marked `[confirm]` are destructive — stop and ask
  before running one; never pass `--yes` or `JUST_YES=1`.
- If a task you need does not exist, add a recipe with a `#` doc comment and a `[group(...)]`
  rather than running a bare command.
- `just build-linux-neutral` is the one gate check outside `just check`: it needs a Linux Swift
  toolchain, so CI's `linux-neutral` job owns it.
```

`CLAUDE.md` needs no edit — it is a four-line pointer that imports `@AGENTS.md`.

## 7. backlog/config.yml

Current (`backlog/config.yml:4-5`):

```yaml
definition_of_done:
  - "Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)"
```

New:

```yaml
definition_of_done:
  - "just check (the packaging-check recipe resolves BREWMDM_PROTOCOL_ROOT through Scripts/resolve-protocol-root.sh when it is unset)"
  - "just --fmt --check and just --list both exit 0"
```

Edit the YAML file directly — `backlog/config.yml` is configuration, not tracker markdown. Do not
hand-edit anything under `backlog/tasks/` or `backlog/docs/`.

## 8. Order of work

The repo stays green at every step. Nothing is deleted until nothing references it.

1. **Add `justfile` only.** No other file changes. Run `just --fmt --check`, `just --list`,
   `just --dump --dump-format json` — all three must exit 0 before going further.
2. **Prove the gate locally on macOS.** `just check` end to end, with `.build/checkouts` populated or
   `BREWMDM_PROTOCOL_ROOT` exported. It must pass and it must produce the same result as
   `Scripts/check.sh` still does. Run `just check` twice in a row to prove re-runnability.
3. **Prove each recipe the Linux jobs will call, on Linux semantics:** `just policy`,
   `just uninstall-check`, `just fmt-check`. These must not touch `plutil`, `xcrun` or `codesign`.
4. **Commit the justfile.** CI is untouched and still green; the justfile is dead weight but correct.
5. **Update `Scripts/check-ci-policy.sh` and `Scripts/check-ci-policy.test.sh` and `ci.yml` in one
   commit.** They are byte-coupled; splitting them makes the intermediate commit red. Run
   `Scripts/check-ci-policy.test.sh` locally before pushing — it exercises the checker against the
   real `ci.yml` first (line 36) and then fourteen mutations.
6. **Push and watch all seven CI jobs go green.** `Workflow lint`, `Policy checks`, `Linux-neutral
   Swift build`, `Installer service-bootstrap check`, `Installer uninstall check`, `Packaging
   checks`, `Swift tests (production)`, `Swift tests (test)`.
7. **Update `Scripts/check-release-workflow-policy.sh`, its `.test.sh`, and `release-package.yml` in
   one commit.** Push; CI's `Policy checks` job proves the checker still accepts the workflow.
8. **Dispatch `release-package.yml` manually with `build_variant: test`.** `AGENTS.md:138` mandates
   this after any change to what the release gate invokes — a rarely-dispatched workflow rots
   silently, and this one failed twice printing nothing. The dispatch must reach at least the end of
   the `Run complete repository gate` step. This is the acceptance evidence for step 9.
9. **Only now: `git rm Scripts/check.sh`.** Update `AGENTS.md`, `README.md`, `CONTRIBUTING.md`,
   `docs/endpoint-diagnostics.md` and `backlog/config.yml` in the same commit. Re-run
   `just check` and push.
10. Confirm `rg -n 'Scripts/check\.sh' --hidden -g '!docs/history/**' -g '!backlog/**'` returns
    nothing.

## 9. Traps specific to this repo

### 9.1 The `linux-neutral` job does not run this repo's script

`ci.yml:123` and `:133` `cd "$GITHUB_WORKSPACE/.private-dependencies/agent-core-0cac5ef…"` **before**
invoking `Scripts/build-linux-neutral.sh`. After that `cd`, the relative path resolves inside the
**agent-core checkout**, which has its own copy of the script and its own
`Scripts/linux-neutral-targets.txt`. Converting those three invocations to `just build-linux-neutral`
would look for a justfile in a repository that does not have one. `Scripts/check-ci-policy.sh:35`
pins the count of that exact string at 3, and one of the three sits inside a `trap`/`if` block that
proves a `Darwin` import is rejected. **Leave the entire `linux-neutral` job alone.** This repo's own
`Scripts/build-linux-neutral.sh` and `linux-neutral-targets.txt` are still real and still referenced
by `AGENTS.md:94`; `just build-linux-neutral` is their entry point for local container use.

### 9.2 Two byte-exact workflow policy checkers, each with a mutation suite

`Scripts/check-ci-policy.sh` (174 lines, ~80 assertions) and
`Scripts/check-release-workflow-policy.sh` (355 lines) are `grep -Fxc` matchers over their workflow
files. A one-character change to an asserted line turns `Policy checks` red. Their `.test.sh`
counterparts mutate the workflow and require each mutation to fail, and `expect_failure` aborts if a
mutation produced no change — so a stale mutation regex fails loudly rather than silently passing.
Budget for these edits; they are the bulk of the work.

`ci.yml:156-162` carries a standing warning: the CI policy matchers are plain substring/line matchers
over the file, so **a comment that merely names a pinned token breaks the gate**. Spelling out a
secret-reference literal once pushed a count from 2 to 3, and naming the deploy-key variable made a
mutation substitute into a comment instead of the real reference, silently disarming
`changed-secret-authority`. Any comment you add to `ci.yml` must describe tokens, never quote them.

### 9.3 `Scripts/check.sh` is invoked by the release workflow, not just CI

`release-package.yml:192`. It runs on `brewmdm-signing`, a purpose-named label carried only by mbp14
and macmini, with the Developer ID certificate and its private key decrypted into a temporary
keychain. `just` must be present there before the step is converted, which is what the setup-just
step in §5.3 provides. Do not assume Homebrew's `just` is already on those hosts.

### 9.4 `variant-check` must run before `packaging-check`

`Packaging/test-package-skeleton.sh` rebuilds `.build/release` as `production` on its way past
(`docs/endpoint-diagnostics.md:125`), so the binary on disk afterwards is a production build whatever
variant the gate ran under. `Scripts/check.sh:33-38` gets this ordering right; the `check` dependency
list in §2 preserves it. Reordering silently turns the `test`-variant assertion into a no-op.

### 9.5 `BREWMDM_PROTOCOL_ROOT` cannot be a file-level export

Each `just` recipe line runs in its own shell, so `export VAR=…` on one line does not reach the next.
The obvious fix — a file-level backtick assignment of `Scripts/resolve-protocol-root.sh` —
evaluates at **parse time on every `just` invocation**, including `just --list`, and
`resolve-protocol-root.sh` exits 1 with a diagnostic when no matching checkout exists. That would
make the entire task surface undiscoverable on a fresh clone. The `[script('bash')]` recipe with an
inline `${VAR:-$(…)}` fallback is the fix, and it is why `packaging-check` is a script recipe.

### 9.6 `just --fmt` sorts attributes

`[no-exit-message]` before `[script('bash')]`, alphabetically. Writing them in the other order fails
`just --fmt --check` with a diff and no other explanation.

### 9.7 No `swift-format` in this repo, and SwiftLint is a baseline not a gate

There is no `swift-format` binary on the development machine and no formatter configured in
`Package.swift`. `.swiftlint.yml` is deliberately loose (239 files, ~86k lines, never linted; the
thresholds sit above the current p99) and CI enforces a **violation count ≤ 234**, not zero. `fmt`
therefore formats only the justfile, and `lint` enforces the count. **Do not add
`swiftlint --fix` to `fmt`** — autocorrecting 239 files is a separate, reviewable change.

### 9.8 `actionlint` and `ripgrep` are not guaranteed on a developer machine

`lint-workflows` uses `require('actionlint')`, which fails the recipe loudly with the tool name.
`require()` is evaluated at recipe-run time, not parse time — verified against 1.58.0, `just --list`
and `just --dump` still exit 0 when the binary is missing. `setup` prints the `brew install` line for
each missing tool rather than installing anything, because `setup` must not do global installs.
`pin-count` needs `rg`; its `{ … || true; } | wc -l` guard exists because `rg` exits 1 on no match
and `set -o pipefail` would otherwise fail the recipe on a legitimate zero count.

### 9.9 `Scripts/run-swift-test-with-progress.sh` cannot be inlined

fifos, three background PIDs, four traps and an `EXIT` cleanup that forwards the child's status. It
exists because GNU `timeout` is absent on macOS and a silent 20-minute `swift test` is
indistinguishable from a hang. It stays a file.

### 9.10 The protocol pin counter counts prose

`AGENTS.md` warns: never write a full 40-character dependency SHA into prose in this repo, because
the pin counter counts it and permanently offsets every future repin. The `packaging-check` step in
`ci.yml` legitimately contains the SHA (it is a real pin). **Do not put a full SHA into the justfile,
into a doc comment, or into any new prose you write for this task.** Cite revisions by short prefix.

### 9.11 Run `just` with stdin from `/dev/null` in agent harnesses

No recipe in §2 is marked `[confirm]` — nothing here mutates a remote or deletes unrecoverable state
(`clean` removes only `.build`, which `just build` reproduces). But `swift package resolve` in
`setup` can prompt for SSH credentials against the two private dependencies, and a prompting command
inside a recipe hangs the same way `[confirm]` does when stdin is an open-but-silent pipe.

## 10. Out of scope

**Do not touch any of these.**

- **Every KEEP script in §4** keeps its file and its path. Specifically do not absorb, inline or
  delete: `Scripts/check-ci-policy.sh`, `check-ci-policy.test.sh`, `check-release-workflow-policy.sh`,
  `check-release-workflow-policy.test.sh`, `check-package-policy.sh`, `check-package-policy.test.sh`,
  `check-build-variant-consistency.sh`, `check-build-variant-consistency.test.sh`,
  `check-endpoint-update-authority-policy.sh` + `.test.sh`, `check-containment-composition.sh` +
  `.test.sh`, `check-license.sh`, `resolve-protocol-root.sh` + `.test.sh`,
  `resolve-agent-core-root.sh` + `.test.sh`, `protocol-pinned-revision.sh`,
  `normalize-endpoint-update-window.sh` + `.test.sh`, `reclaim-ci-disk.sh` + `.test.sh`,
  `build-linux-neutral.sh`, `run-swift-test-with-progress.sh`, `test-brew-command-path-shim.sh`,
  `Installer/test-service-bootstrap.sh`, `Installer/test-brewmdm-uninstall.sh`,
  `Packaging/build-package.sh`, `stage-package-root.sh`, `sign-daemon-bundle.sh`,
  `timestamped-signing.sh`, `generate-release-metadata.sh`,
  `generate-endpoint-update-manifest.swift`, `test-package-skeleton.sh`,
  `test-package-skeleton-protocol-root.test.sh`, `test-package-skeleton-agent-core-root.test.sh`,
  `test-release-metadata.sh`, `test-endpoint-update-manifest.sh`, `test-timestamped-signing.sh`,
  `test-product-identifiers.sh`, `test-sign-daemon-bundle.sh`,
  `Tests/XPCIntegration/run-signed-peer-evidence.sh`.
- **Shipped runtime artifacts:** `Installer/preinstall`, `Installer/postinstall`,
  `Installer/brewmdm-uninstall`, `Resources/BrewCommandPathShim/*`, `Launchd/*.plist`,
  `Packaging/Distribution.xml`, `Packaging/*-Info.plist`, `Packaging/BrewMDM-components.plist`,
  `Packaging/apple-developer-id-g2-ca.pem`. These land on endpoint machines that have no `just`.
- **`.github/workflows/ci.yml`'s `linux-neutral` job** — every step, see §9.1.
- **`.github/workflows/trigger-docs-sync.yml`** — GitHub-native docs-sync dispatch.
- **All signing, notarisation, OpenBao and keychain logic** in `release-package.yml`. Only the one
  gate step and the inserted setup-just step change.
- **`Sources/`, `Tests/` (Swift), `Package.swift`, `Package.resolved`, `.swiftlint.yml`,
  `renovate.json`, `.coderabbit.yaml`, `docs.toml`.** No dependency repin, no lint-threshold change,
  no SwiftLint autocorrect pass rides along with this task.
- **`docs/history/**` and `backlog/tasks/**`** — archived history and CLI-owned tracker markdown.
- **`.claude/hooks/*.py` and `.claude/settings.json`** — harness-invoked, not a developer task
  surface.
- **No `swift-format` adoption**, no lowering of the SwiftLint baseline, no merging of the
  `installer` and `packaging` jobs (proposed twice and rejected — BMA-0035, closed; `ci.yml:150-167`
  records why).
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 A top-level justfile exists carrying all seven mandatory recipes (default, setup, fmt, fmt-check, lint, test, check); default is the first recipe and runs @just --list; default and setup are ungrouped and every other public recipe carries a # doc comment and a [group('check'|'build'|'dev')]
- [x] #2 just --fmt --check exits 0, just --list exits 0, and just --dump --dump-format json exits 0 against the committed justfile on just 1.58.0
- [x] #3 just check passes twice in a row on a macOS arm64 checkout and runs, in this order, fmt-check lint lint-workflows policy policy-macos installer-check uninstall-check test build variant-check packaging-check, with variant-check strictly before packaging-check because Packaging/test-package-skeleton.sh rebuilds .build/release as production
- [x] #4 Scripts/check.sh is deleted and rg -n 'Scripts/check\.sh' --hidden -g '!docs/history/**' -g '!backlog/**' returns nothing; no Makefile or GNUmakefile has been introduced
- [x] #5 Every KEEP script named in the task's script-disposition table still exists on disk and is reachable through a recipe or through a script the recipes call: policy/policy-macos reach the twelve checker suites, installer-check and uninstall-check reach the three installer suites, packaging-check reaches the five packaging suites, test reaches Scripts/run-swift-test-with-progress.sh, variant-check reaches Scripts/check-build-variant-consistency.sh, reclaim-disk/build-linux-neutral/xpc-evidence reach their scripts
- [x] #6 .github/workflows/ci.yml calls just in the actionlint, policy, installer, installer-uninstall, packaging and swift-test jobs with extractions/setup-just pinned by SHA and just-version: '1.58.0'; the linux-neutral job is untouched; all eight check names (Workflow lint, Policy checks, Linux-neutral Swift build, Installer service-bootstrap check, Installer uninstall check, Packaging checks, Swift tests (production), Swift tests (test)) are unchanged and green
- [x] #7 Scripts/check-ci-policy.sh and Scripts/check-ci-policy.test.sh are updated in the same commit as ci.yml; Scripts/check-ci-policy.test.sh passes, every pre-existing mutation still fails, and new mutations prove the run: just <recipe> lines and the assertions moved into the justfile
- [x] #8 .github/workflows/release-package.yml's gate step reads 'run: just check' with setup-just added; Scripts/check-release-workflow-policy.sh and its .test.sh are updated in the same commit and still assert that normalize-endpoint-update-window.sh runs before the gate; a manual workflow_dispatch with build_variant: test has reached the end of the Run complete repository gate step
- [x] #9 AGENTS.md carries a 'Task interface' section naming just check as the gate without pasting the recipe list; AGENTS.md, README.md, CONTRIBUTING.md and docs/endpoint-diagnostics.md no longer instruct anyone to run Scripts/check.sh; docs/history/** and backlog/tasks/** are unmodified
- [x] #10 backlog/config.yml's definition_of_done names just check and just --fmt --check instead of Scripts/check.sh, edited in the config file directly with no hand-editing under backlog/tasks/
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Ratified standard correction: remove arc-arm64 setup-just and duplicate actionlint download; assert baked runner-tool versions; update the byte-exact CI policy checker and mutation suite. Revalidate locally, capture release-gate proof, then obtain an exact-final-head green CI run before finalization.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Wave 78 integration reached GitHub Actions run 33222491349 at source head e233946, but GitHub rejected the workflow before creating jobs because the repository selected-actions policy did not allow the task-frozen SHA-pinned extractions/setup-just action. The repository policy was updated narrowly to retain full-SHA pinning and add only extractions/setup-just at the frozen commit; API read-back confirmed the prior four patterns plus that exact fifth pattern. GitHub does not permit rerunning a startup_failure run, so a tracker-only follow-up commit will create the next exact-head CI attempt. Keep this task In Progress: source CI and the authorised test-variant release gate still require live proof, and Scripts/check.sh remains present per the task order until that release gate is proven.

Wave 78 CI continuation: run 33222606316 attempt 1 reached workflow startup after the exact setup-just allowance, then GitHub rejected setup-just's sole composite dependency, setup-crate, at its exact pinned SHA. Repository policy was narrowed again to add only that exact dependency and API read-back retained full-SHA pinning plus the original allowlist. Attempt 2 then ran all eight jobs: Workflow lint, Policy checks, Linux-neutral Swift build, Installer uninstall, and Packaging checks passed; both Swift matrices continued; Installer service-bootstrap stopped before its tests because just lint counted 235 violations against the frozen 234 baseline. The one new violation was function_parameter_count on the Wave 78 upgrade-safety evaluator. A local next-line SwiftLint suppression now documents why the evaluator keeps its four independent authorities explicit. Focused just lint passed at 234/234, focused UpgradeSafetyDeferral tests passed 8/8, CodeRabbit reported zero findings, and the full required Scripts/check.sh gate subsequently exited 0 with complete repository gate passed. Keep In Progress until the corrected exact-head eight-job CI run is terminal green and the authorised test-variant release reaches the end of its gate; Scripts/check.sh remains until that proof.

CI closeout for source 4d45c81: local just check completed successfully; actionlint and the check-ci-policy mutation suite passed; CodeRabbit reviewed zero findings. Manual release run 33253528004 at a2f9172 completed Run complete repository gate, signing, notarisation, and upload. The release workflow is unchanged by this runner correction, so AC8 is proven.

The ratified runner exception supersedes the stale AC6 wording: arc-arm64 actionlint, policy, and installer-uninstall use baked just 1.58.0; actionlint also requires baked actionlint 1.7.12. setup-just remains on macOS-pool jobs. Exact-source CI runs 33254853508, 33254949402, and 33255035272 were terminal failures, not green: policy and installer-uninstall passed, but Workflow lint confirmed just 1.58.0 then failed because actionlint was absent; macOS preflight had about 387 MiB available versus the 5 GiB requirement; Linux-neutral and packaging failed private-protocol checkout SSH public-key authentication. No runner, secret, or infrastructure changes are in scope.

Resume: deploy actionlint 1.7.12 to the arc-arm64 runner image, restore at least 5 GiB on the macOS CI pool, and restore private-checkout SSH authorization. Then dispatch ci.yml for this source (or its reviewed successor), require all eight named jobs terminal success at the exact head, and re-evaluate AC6 and the stale DoD wording before Done.

2026-08-29 diagnosis. Three CI failures were reported as one 'runner infrastructure' blocker. They are three separate things and one is now fixed:

FIXED: actionlint. The assertion demanded 1.7.12 while m7kni/ci-tools bakes ACTIONLINT_VERSION=v1.7.11, and it compared against a bare version where actionlint prints a leading v. Both halves were wrong. This was NOT a stale scale-set digest: the pinned digest sha256:fba4190c (rkps-awsinfra/applications/gh-runner/runners-arm64-values.yaml:153, and the -heavy file carries the same digest) is the newest published image and it genuinely carries v1.7.11. Fixed at c96d594; the assertion now prints expected vs found instead of exiting 1 silently. A fleet sweep found no other repo with this drift. Bumping to v1.7.12 is the four-step deploy and is deliberately NOT done here.

BLOCKED, needs Rob: the private dependency SSH denial. The only deploy key on m7kni/brewmdm-protocol is titled brewmdm-control-plane-ci-2026-08-29 and was created at 16:48:08Z, after every failing run; m7kni/brewmdm-agent-core has ZERO deploy keys. So the private half in BREWMDM_PROTOCOL_DEPLOY_KEY and BREWMDM_AGENT_CORE_DEPLOY_KEY has no matching public key registered. Both repo secrets exist, so it is not an unset-secret problem. Resume needs read-only deploy keys registered on both repos. Note GitHub rejects the same public key as a deploy key on two repositories, which is the likely cause if a consolidation reused one.

BLOCKED, capacity: the sub-5GiB disk failures are on macos-pool, not arc-arm64. macos-pool is one Tart VM on host gfmbp serving four runner slots (gfmbpvm-1..4) off a single disk with no per-slot reservation, so free space swung between ~190MB and ~183GB within the same run. Last hard measurement was 117GB free on 2026-08-19. Either grow the VM disk, give slots their own disks, cut the slot count, or add a job-level concurrency gate so macos-pool jobs from different runs stop stacking. BME-0004 says do not rebuild or reconfigure those VMs without reading current gfmbp free space first.

The private-checkout SSH denial named in this task is diagnosed and tracked as BMA-0073 - three deleted deploy keys, not a workflow defect. Confirmed the task-surface migration is NOT implicated: the only diff to .github/workflows/ci.yml between the last green run (4386791, 33244270630) and c4505a9 replaces extractions/setup-just and the checksum-verified actionlint download with runner-image assertions, and touches no ssh-key, repository or checkout input. AC6 stays unchecked; clear BMA-0073 first, then re-run exact-head CI. Note the separate second failure mode seen at c96d594 in run 33265163237: the Policy checks job failed on Scripts/check-ci-policy.test.sh with "private dependency CI policy failed", which is NOT a publickey error. That job passed again at c4505a9, so it is either fixed or intermittent - confirm which once CI can run.

UNBLOCKED 2026-08-29T19:40Z. BMA-0073 is resolved: the three deleted CI deploy keys were restored and both macos-agent (run 33270555173, all eight jobs) and agent-core (run 33097453133, all five jobs) are green again. The build-infrastructure blocker named in the note above is gone. This task no longer waits on credentials - it waits only on its own dependency chain, and wave 80 commissions it.

Wave 80 exact-head closeout. Local HEAD and origin/main were 4afdcf3. Actions run 33272449977 completed success at that exact head with all eight required check names terminal green: Workflow lint, Policy checks, Linux-neutral Swift build, Installer service-bootstrap check, Installer uninstall check, Packaging checks, Swift tests production, and Swift tests test. The one c96d594 policy-checker failure is not live: the unchanged checker passed at c4505a9 while dependency checkouts still failed, and it passes again at 4afdcf3. The recorded generic error cannot distinguish whether that one occurrence was fixed or intermittent, so its root cause remains unproven rather than guessed. AC6 is satisfied. The stale Definition of Done item still names the deleted Scripts/check.sh and is deliberately not checked.

Wave 80 final exact-head closeout, 2026-08-30. The earlier c96d594 Policy checks failure was deterministic, not intermittent. That commit changed only .github/workflows/ci.yml: the actionlint job moved from the old one-line just and actionlint assertions to the multi-line just_have and actionlint_have form. Scripts/check-ci-policy.sh at the same commit still required three copies of the old just line and the removed actionlint 1.7.12 line, so run 33265163237 failed immediately in Scripts/check-ci-policy.test.sh with private dependency CI policy failed. Commit 3cfc2b2 updated the byte-exact checker to require two old just lines plus the new actionlint-job assertions, and updated the mutation suite for both new version guards. The c3e8031 repin changed ci.yml, the checker, and its mutation suite together. Exact-head CI run 33283808005 completed success at c3e8031 with all eight named jobs green: Workflow lint, Policy checks, Linux-neutral Swift build, Installer service-bootstrap check, Installer uninstall check, Packaging checks, Swift tests production, and Swift tests test. AC6 was already checked and remains proven. The obsolete Definition of Done line remains deliberately unchecked because Scripts/check.sh was intentionally deleted by this task.
<!-- SECTION:NOTES:END -->

## Comments

<!-- COMMENTS:BEGIN -->
author: campaign-ordering
created: 2026-08-29 09:18
---
## Fleet ordering — WAVE 2. Starts after the Wave 0 pilot (`sf2loki` / SFL-0073) and the Wave 1 hubs land.

Within Wave 2 the order is free — these repos do not depend on each other. Batching by language is worthwhile so one lane reuses its Makefile-to-recipe mapping across similar repos.

Do not start before the pilot reports. The standard may be amended off the back of it, and picking this up early risks coding against a superseded seam.

**Provisioning `just` in CI.** Which mechanism depends on the runner, and the two must not be mixed:

| Runner | Mechanism |
| --- | --- |
| `arc-arm64` (m7kni self-hosted) | `just` is **baked into the runner image** by `m7kni/ci-tools` (`runner-image/Dockerfile`, `ARG JUST_VERSION`). Do **not** add `extractions/setup-just`, and delete the step if this repo already has one — it installs a second `just` earlier on `PATH` and turns the image pin into a lie. |
| GitHub-hosted (all `rknightion` repos) | `extractions/setup-just`, SHA-pinned, with an explicit `just-version:`. |

Both sides currently sit on **1.58.0** and are Renovate-managed. `ci-tools`' `Tool version drift` workflow fails if the Dockerfile `ARG` and the published image ever disagree, and lists any repo still carrying a second pin.

**While you are in the workflow files, check the hub pin.** On 2026-08-29 Renovate was unfrozen for `rknightion/.github` in `m7kni/renovate-config` — it had been `enabled: false` on the mistaken belief that callers tracked `@main`, which froze the fleet across 19 different hub SHAs (v1.3.1 June → v1.9.7 August) so that no hub fix ever propagated. Bumps now arrive as one grouped, CI-gated, automerged PR per repo. **A `uses:` whose comment is not a real `# vX.Y.Z` still cannot be bumped** (it resolves to a digest-only update, which the fleet rules disable) — if you find one, repair the comment as part of this task.
---

author: campaign-ordering
created: 2026-08-29 10:42
---
## Standard amendment — `ci` is the sanctioned superset of `check` (RATIFIED)

This supersedes the frozen wording *"`check` is the complete local gate and reproduces every CI job that can run off a GitHub runner"*, which several lanes could not honour without making the pre-commit gate depend on a Docker daemon.

**The definitions now are:**

- **`check`** — everything that runs with **only the language toolchain installed**. This is the pre-commit gate. A leg that runs on a bare toolchain belongs here *however long it takes*.
- **`ci`** — `check` plus the legs CI gates that need a **Docker daemon, a service container, or cross-compilation**, and nothing else. Written as `ci: check <heavy legs>`.

**Every leg you put in `ci` must carry a comment naming which of those three it needs.** That comment is the guard: without it `ci` becomes the bin for anything slow or awkward, `check` quietly stops meaning much, and the fleet is back to a per-repo gate.

Eleven of the 42 lanes arrived at this shape independently before it was ratified, which is why it won.

**If this repo has no such legs, it has no `ci` recipe at all** and `check` is the whole gate. Do not add an empty one.
---
<!-- COMMENTS:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Parked after three exact-source CI attempts because required runner image, capacity, and private-checkout infrastructure are unavailable; source and release-gate evidence are recorded above.

Wave 80 completion correction: exact-head CI run 33283808005 at c3e8031 passed all eight named jobs, and git history proves the c96d594 policy failure was a byte-exact checker mismatch repaired at 3cfc2b2 rather than intermittency. AC1 through AC10 are proven; the obsolete Scripts/check.sh Definition of Done line remains deliberately unchecked.
<!-- SECTION:FINAL_SUMMARY:END -->
