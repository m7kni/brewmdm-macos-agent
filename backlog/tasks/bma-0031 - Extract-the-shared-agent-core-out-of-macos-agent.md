---
id: BMA-0031
title: Extract the shared agent core out of macos-agent
status: Done
assignee:
  - '@codex'
created_date: '2026-08-17 09:16'
updated_date: '2026-08-23 20:32'
labels:
  - v2
milestone: m-2
dependencies:
  - BMA-0030
type: feature
ordinal: 31000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Phase 3 of the v2 Linux programme (BMC-0044). Implements D3.

## Do not start this before the Linux CI job is green and stable

D3 settled on shared core plus two thin platform products, explicitly **staged**. BMA-0030 must be green and stable first, so this refactor is mechanical against a proven boundary rather than a guess at one. Starting early converts a mechanical move into a discovery exercise.

## Target

`brewmdm/linux-agent` exists (private, currently empty). The shared core becomes a package both products consume; the macOS product keeps its packaging, signing and notarisation path untouched.

## The constraint that shapes this

**No `#if os(Linux)` in the signing or packaging path.** That is why option A (extend macos-agent with conditionals) was rejected at D3 — it puts branches through exactly the code you least want branching. Option B (a fully separate Linux repo duplicating ~22k lines of neutral logic) was rejected because duplication is the worse failure.

## Pinning cost, and the trap in counting it

This repo pins the protocol by full 40-character SHA in **14 files / 37 occurrences** — a number that has been stale before, so count it rather than trusting any written figure:

```sh
rg --hidden -io -F <sha> . -g "!backlog/**" -g "!docs/history/**" | wc -l
```

Both flags are load-bearing: a case-sensitive sweep once returned 35 against the true 37 and left two pins stale while the repin looked complete, and `--hidden` is required because `.github/workflows/ci.yml` alone holds 11 pins with `release-package.yml` holding 10.

**The extraction adds a third repo to the lockstep.** Decide and record how the shared core is pinned by both products before moving any code, not after.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 The set of modules moving to the core is exactly the set the Linux CI job already proves compiles, with any addition justified individually
- [x] #2 No conditional compilation appears anywhere in the macOS signing, packaging or notarisation path
- [x] #3 The macOS product builds, signs and notarises through the existing workflow with no behavioural change, proven by a real dispatch rather than a dry run
- [x] #4 Scripts/check.sh passes, and the protocol pin count is re-counted with the documented command rather than carried forward from this description
- [x] #5 The pinning relationship between the core and both products is written down before code moves, including who repins whom and in what order
- [x] #6 A rarely-dispatched workflow is dispatched at least once after the path changes, since release-package.yml has silently rotted after a checkout-path change before
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [x] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Wave 59: integrate pushed Package.swift WIP d756341 onto current main; retain the direct protocol pin and equality-lock it to agent-core v0.1.0 with the frozen one-target define plus one assertion; wire read-only deploy-key checkout, immutable HEAD assertion and file mirror for agent-core in all three building CI jobs; update CI policy and mutations; remove the extracted source/test/fixture and Linux-neutral local boundary; run the full local gate, CodeRabbit, exact-head CI and the declared test release.

Wave 61: recover and rebase pushed WIP 6beebf7; apply only the authorised narrow stale-target dependency and package-policy count repairs; repin the core coordinate to revision v0.1.1 with immutable SHA assertions at 5918583 and interpolation guard; run focused checks and return the uncommitted file set to root for full gate, CodeRabbit, explicit-path commit/push, exact-head CI, and declared test-release inputs.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Wave 47 fallback eligibility was met because BMA-0030 landed and remained exact-head green. The required real release-package workflow dispatch could not be honestly constructed: an empty workflow_dispatch returned HTTP 422 and created no run, while the workflow requires exact release/signing inputs that the task and wave do not specify. Those inputs were not invented and no source moved. CodeRabbit was skipped because no code changed. Resume with an approved exact test release version/build variant and every required signing/notarisation input, then freeze the core pinning relationship, move only the Linux-CI-proven modules, run the full Swift gate, and complete a real release-package dispatch.

Wave 47 close-out correction (2026-08-19, assistant main thread): the park reason -- "an empty manual dispatch returned HTTP 422 and created no run; required release/signing inputs were not invented" -- was RIGHT about the 422 and WRONG about the inputs being unavailable.

release-package.yml declares EIGHT inputs, every one `required: true`: version, minimum_agent_version, maximum_agent_version, minimum_macos_version, maximum_macos_version, channel, rollback_floor, build_variant. An empty workflow_dispatch therefore ALWAYS returns HTTP 422 and creates no run. The 422 is a schema refusal, not a signal that the release inputs are operator-only secrets.

Seven of the eight are derivable from this repository with no operator input at all: the version convention is `X.Y.Z-waveN.<sha>` and the compatibility window is worked through in docs/endpoint-update-release.md, including the trap that a bare `X.Y.Z` floor excludes every prerelease build of that version and must be written as `X.Y.Z` so the normaliser makes it `X.Y.Z-0`. Only rollback_floor is genuinely operator-owned, and it had no durable record anywhere -- see the note added to docs/endpoint-update-release.md.

Dispatched successfully at 2026-08-19T08:02:16Z as run 32230650008 against main (head d7347136ada95f93a401ffdae48e5a5fde1f6919) with: version=0.3.32-wave47.d734713, minimum_agent_version=0.3.31, maximum_agent_version=0.3.32, minimum_macos_version=26.0, maximum_macos_version=27.9, channel=beta, rollback_floor=400, build_variant=test.

The workflow is gated `github.actor == 'rknightion'`, so a codex lane cannot dispatch it whatever inputs it supplies. That gate -- not the inputs -- is the real reason this is assistant work. A future wave should ask for the dispatch rather than park on the 422.

This does not unpark BMA-0031's own extraction criteria, which remain untouched.

TEST-RELEASE BOUNDARY REMOVED — Rob, 2026-08-20. This task parked because 'the mandatory real signing/notarisation dispatch has unspecified required inputs; an empty dispatch returned HTTP 422 and no run', recording the resume boundary as 'approved exact test-release inputs plus authority to execute that dispatch'. Both halves of that boundary are now gone.

The 422 was never missing authority. `release-package.yml` declares eight inputs, all `required: true`, and seven are derivable from macos-agent with no operator input — the version convention is `X.Y.Z-waveN.<sha>` and `docs/endpoint-update-release.md` works the compatibility window through, including the trap that a bare `X.Y.Z` floor sorts ABOVE every prerelease build of that version. `rollback_floor` is the only genuinely operator-owned input and it now has a durable table in that same document. The real reason the dispatch is assistant work is the `github.actor` gate, nothing else.

Authority now exists: doc-0002 carries a standing authorisation for test-variant releases, and Rob raised the cap to TWO for a mega-wave on 2026-08-20. **This task holds one of wave 54's two dispatches.**

**A CODEX LANE STILL CANNOT DISPATCH IT.** The lane does the extraction and its gates; the assistant dispatches, hand-installs and proves on the lab endpoints afterwards. A lane must not attempt the dispatch and must not park waiting for it.

WAVE 54 ARCHITECTURE/PINNING PARK BEFORE WRITES. The test-release boundary is removed and was not treated as a blocker. Live mapping found the Linux-proven neutral targets are Sources/BrewMDMBuild and Sources/BrewMDMInventoryCore, but there is no shared-core repository/package in the workspace; brewmdm-linux-agent remains a one-file repository whose BMC-0044.01 bootstrap is itself parked on confirming the two-level protocol/core pinning design. Creating a local subpackage inside macos-agent would make macos-agent its own path source and would not establish how Linux consumes an immutable core, so it would violate AC5 rather than satisfy it. No file was requested, created, modified or moved; no SwiftPM build/test, CodeRabbit, dispatch or external mutation occurred. Resume after Rob approves the shared-core repository/package location and the immutable macOS-to-core-to-Linux repin/update order; then return the exact path list before code movement. Wave 54 declared BMA-0031 release is unused because the implementation parked; it is not reallocated.

SHARED-CORE LOCATION DECIDED -- Rob, 2026-08-21: a NEW repository, **m7kni/brewmdm-agent-core**. Both products consume it as an immutable tagged package; neither product hosts it.

The three rejected alternatives, so they are not re-proposed: hosting the core inside brewmdm-linux-agent was refused as asymmetric -- it would make macOS depend on the Linux product's repository. A local SwiftPM subpackage inside macos-agent was refused for exactly the reason the wave 54 lane gave: macos-agent becomes its own path source and Linux never gets an immutable core, which violates AC5 rather than satisfying it. Deferring until linux-agent is bootstrapped was refused because BMC-0044.01's bootstrap was itself parked on this decision, so deferring deadlocks both.

THE LOCKSTEP IS NOW THREE DEEP: protocol -> agent-core -> both agent products. AC5 already requires the pinning relationship be written down BEFORE code moves, and that requirement is now the binding first step of this task, not a parallel one. Record who repins whom and in what order, then return the exact path list, then move code.

The Linux-proven neutral targets found by the wave 54 live mapping are Sources/BrewMDMBuild and Sources/BrewMDMInventoryCore. AC1 still requires that set be exactly what the Linux CI job proves compiles, with any addition justified individually -- do not carry that pair forward as settled without re-proving it.

Unchanged: no conditional compilation in the signing, packaging or notarisation path; the test-release boundary remains removed; a codex lane still cannot dispatch release-package.yml because of the github.actor gate, so the lane does the extraction and its gates and must not park waiting for a dispatch. Re-count the protocol pins with the documented rg --hidden -io -F command rather than trusting the 14-files/37-occurrences figure.

SHARED-CORE REPOSITORY CREATED -- assistant main thread, 2026-08-21. m7kni/brewmdm-agent-core exists: private, default branch main, seeded with .coderabbit.yaml only, matching how brewmdm-linux-agent was seeded. Its config is byte-identical to the other wire-contract consumers apart from the header comment naming five repos rather than four; inheritance: true is load-bearing and must stay first.

There is no local checkout and no board, so this repo has NO task prefix. Do not invent one -- a prefix is permanent. BMA-0031 stays tracked here on the macos-agent board.

The hard blocker recorded in the wave 54 park -- 'there is no shared-core repository/package in the workspace' -- is therefore gone. AC5's written-down three-deep repin order (protocol -> agent-core -> both agent products) is now the binding FIRST step before any code moves.

WAVE 55 READ-ONLY AC5/PATH MAPPING. No file was created or moved. Proposed first-step document path is brewmdm-agent-core/docs/dependency-pinning.md, but creation was not granted because the frozen three-deep wording leaves a material graph decision open. Re-proven Linux CI moving boundary is exactly BrewMDMBuild (BrewMDMAgentBuild.swift, BrewCommandPathShimAssets.swift) and BrewMDMInventoryCore (HomebrewInventorySourceV2.swift, SourceJSONPreflight.swift), with their three test files and krb5-macos-arm64.json fixture. Successful run 32481894916 at 3014f97 built both targets in swift:6.1 Linux and its Darwin negative control failed as intended before both targets rebuilt. Current protocol SHA occurrence count is 42 in macos-agent using the required rg --hidden -io -F command; linux-agent has 0; agent-core is remote-only with .coderabbit.yaml and no command-measured local baseline. Exact extraction ownership also includes macos-agent Package.swift, Package.resolved, .github/workflows/ci.yml, Scripts/build-linux-neutral.sh, Scripts/linux-neutral-targets.txt, Scripts/check-ci-policy.sh, Scripts/check-ci-policy.test.sh and docs/architecture.md, plus the corresponding new core manifest, resolution, CI, scripts, sources and tests. PARK boundary: non-core macOS targets still import BrewMDMProtocol directly. Decide whether products may retain equality-locked direct protocol pins alongside their immutable core tag, or whether all direct imports/pins must be removed through a broader API/re-export migration. Linux product paths also remain owned by BMC-0044.01 bootstrap and were not invented here. Resume by deciding that graph, granting creation of docs/dependency-pinning.md and the exact listed paths, writing the pin order before code moves, then extracting and gating. The declared BMA-0031 release is unused because no code moved and is not reallocated.

SHARED-CORE PROTOCOL GRAPH DECIDED -- Rob, 2026-08-21: option A. Products RETAIN direct protocol pins for non-core imports, equality-locked to the protocol revision embedded in the selected core release. The lock is the point: one revision across the whole graph, enforced, rather than three independently drifting pins.

Option B -- removing every product-to-protocol import through a broader re-export/API migration -- was REJECTED because it converts a bounded mechanical move into a large API migration, which is the same reason D3 rejected extending macos-agent with conditionals. Do not re-propose it.

This resolves the last open design question on this task. AC5's written pin order (protocol -> agent-core -> both products) remains the binding FIRST step before any code moves, and it must now also state the equality lock between each product's direct protocol pin and the revision embedded in its chosen core release.

WAVE 56 AC5 DOCUMENT LANDED; EXTRACTION PARKED. Agent-core commit aa8dbc8 adds docs/dependency-pinning.md before any code movement. It freezes protocol -> agent-core -> both product releases, names repin ownership and order, retains direct product protocol pins for non-core imports, and equality-locks each product pin to the revision embedded in its selected immutable core release. The current macOS protocol inventory is 42 occurrences across 14 paths using the required hidden, case-insensitive match count. No package manifest, source move, product pin, tag, release, workflow dispatch or Swift build was created by this lane. The core remote has only main and no tags; the exact immutable core tag/version and authority for root to create and push it are not frozen. Resume after Rob supplies that exact tag/version and grants tag publication authority, then re-prove the Linux-CI moving set, move only that set, gate both package surfaces, repin the macOS product with the equality lock, and perform the declared real test release. The BMA-0031 release is unused and not reallocated.

## TAG AUTHORITY GRANTED - Rob, 2026-08-21

**The release coordinate is `v0.1.0`, and root may create and push it.** This is the block wave 56's lane parked on, and it is now cleared.

**The tag goes on the extraction commit, never on `aa8dbc8`.** The seed carries only `.coderabbit.yaml` and `docs/dependency-pinning.md` - tagging it would publish an immutable core release containing no core, and the equality lock has nothing to bind to because no protocol revision is embedded in it. The first pre-v1 immutable-package convention is established on the commit that actually contains the extracted source.

Everything the wave 56 document froze stands unchanged: the order is protocol -> agent-core -> both products; products RETAIN their direct protocol pins for non-core imports; and each product's direct protocol pin must EQUAL the protocol revision embedded in the selected core release. A product must never select a core release and a different direct protocol revision.

Still prohibited: a local path dependency as a substitute for the immutable package relationship, and any Linux-agent package or release path inferred from the pinning document.

WAVE 57 OWNERSHIP-FIRST PARK. The Linux-neutral moving set was re-proven from the live CI boundary before any write: BrewMDMBuild and BrewMDMInventoryCore contain exactly four source files, three test files, and one fixture. The current direct protocol revision remains unchanged and has 42 occurrences across 14 paths using the required `rg --hidden -io -F ... -g !backlog/** -g !docs/history/** | wc -l` count. Exact extraction ownership also includes the two package manifests/resolutions, CI and release workflows, package/check policy scripts and tests, package-skeleton resolver paths, and maintained architecture prose; proposed core creation includes Package.swift, Package.resolved, CI, gate/policy scripts, the moved sources/tests/fixture, and a macOS core-root resolver. No source, manifest, workflow, tracker state, build, tag, release, or external credential changed. The extraction is PARKED before writes because the new private agent-core checkout needs a reviewed credential mechanism: the existing single BREWMDM_PROTOCOL_DEPLOY_KEY is repository-scoped, the release policy permits exactly one repository secret, and neither GitHub default token access nor a second credential/broker scope is authorised or durably specified. Resume after freezing and provisioning a no-broader read-only checkout credential for m7kni/brewmdm-agent-core in macOS CI/release and a private-protocol checkout credential for core CI; then grant the exact path ledger, extract and build core, tag the extraction commit v0.1.0, and repin macOS with the equality lock. The declared BMA-0031 test release is unused because no extractable release bytes exist.

## CREDENTIAL BLOCK CLEARED, 2026-08-21 - and the wave 57 premise was wrong

Wave 57 parked stating that 'no reviewed credential mechanism exists for the new private repository checkouts'. **A reviewed mechanism does exist, is in production in this repo, and is the answer.** It was missed because it does not look like a credential mechanism from Package.swift.

**How macos-agent already consumes a PRIVATE SwiftPM dependency.** `Package.swift:47` declares `.package(url: "https://github.com/brewmdm/protocol.git", revision: protocolRevision)`, and CI never lets SwiftPM resolve that over the network. Three jobs do this instead (`ci.yml` around :88-101, :223-234, :269-278):

1. `actions/checkout` with `ssh-key: ${{ secrets.BREWMDM_PROTOCOL_DEPLOY_KEY }}` into `.private-dependencies/protocol-<full-40-char-sha>`.
2. Assert `git rev-parse HEAD` equals the pinned revision - the immutable-mirror assertion.
3. `swift package config set-mirror` pointing the dependency URL at `file://$GITHUB_WORKSPACE/.private-dependencies/protocol-<sha>`.

**No credential ever reaches SwiftPM.** The deploy key authenticates one git checkout; resolution is then purely local. That is why this is safer than a token broker here, not merely equivalent.

**Provisioned for agent-core, 2026-08-21:** a read-only deploy key on `m7kni/brewmdm-agent-core` (id 160947339, `read_only=true`), with its private half set as `BREWMDM_AGENT_CORE_DEPLOY_KEY` on `m7kni/brewmdm-macos-agent`. **Scope verified live**, with the local ssh-agent disabled so the test could not be contaminated: GitHub answers `Hi m7kni/brewmdm-agent-core!` and `git ls-remote` against `brewmdm-macos-agent` with the same key is DENIED. The private key is not retained on disk; deploy keys are disposable, so regenerate rather than hunt for a copy.

**Two traps for the lane that wires this.**

`Scripts/check-ci-policy.sh` counts this workflow's secret references against an explicitly declared set, precisely to stop a key drifting into a job that does not need it. **Adding a second deploy key requires updating that expected set**, and the mutation suite must still fail as designed afterwards.

The policy matchers are plain substring/line matchers over `ci.yml`, so **a COMMENT that merely names a pinned token breaks the gate** - spelling out a secret-reference literal once pushed the count from 2 to 3, and naming the deploy-key variable made the suite's first-occurrence-only substitution hit the comment instead of the real reference, silently disabling `changed-secret-authority`. **Describe tokens, never quote them.**

Also note the mirror path embeds the FULL 40-character revision in the workflow, so an agent-core repin edits every occurrence - count with `rg --hidden -io`, never `-c`.

WAVE 58 PARTIAL: agent-core extraction landed and was pushed at 9b9acf8; annotated v0.1.0 points exactly to that extraction commit. The core gate passed with 25 inventory tests, 4 build-variant tests, Linux-neutral target builds and production build. Three CodeRabbit reviews completed; valid portability/false-pass findings were fixed. macos-agent remains clean and unrepinned after the implementation lane twice stopped making observable progress. Resume with the already-granted macOS path ledger from the Wave 58 goal: add immutable v0.1.0 agent-core dependency while retaining the direct protocol pin, reproduce the deploy-key checkout/HEAD assertion/file mirror in all required workflows, update CI secret-count mutation policy without naming token literals in comments, remove the extracted local source/test/fixture/scripts, prove the direct protocol revision equals the revision embedded in v0.1.0, recount 42 occurrences, run Scripts/check.sh, CodeRabbit, push, and obtain exact-head green CI. BMA-0031 test release was unused because no macOS product bytes changed.

## WAVE 58 VERIFIED, AND THE REMAINING WORK IS FROZEN HERE - 2026-08-22

Independently checked against the live trees, not taken from the report:
- agent-core `main` = `9b9acf8` on the remote; annotated tag `v0.1.0` (`bff300f`) dereferences to exactly `9b9acf8`. Both pushed.
- The extraction is real: four sources, three tests, the krb5 fixture, two Linux-neutral build scripts, gate and policy scripts, manifest and resolution.
- macos-agent `main` = `567a982`, clean, and **still unrepinned** - it retains its own copies of the extracted targets.
- Partial repin preserved at `d756341` on pushed branch `wip/wave58-agent-core-repin`: one file, Package.swift, +12/-18.
- Direct protocol occurrence count is still **42**.
- **`ci.yml` contains exactly three secret references, all `BREWMDM_PROTOCOL_DEPLOY_KEY`.** The provisioned agent-core deploy-key secret is still unwired. That is the bulk of the remaining work, not the manifest edit.

**THE WIP's REMOVAL OF `.define("BREWMDM_PROTOCOL_REVISION_<sha>")` FROM macos-agent IS CORRECT. DO NOT RESTORE IT.** That define exists to satisfy the `#if` / `#error` pair in `Sources/BrewMDMBuild/BrewMDMAgentBuild.swift`, and BrewMDMBuild now lives in agent-core, whose own `Package.swift:13` carries the define. The compile-time guard is intact on the correct side of the boundary. Restoring it in macos-agent would define a symbol no macos-agent target reads.

**But that leaves the equality lock with nothing enforcing it, and this is the seam to freeze before writing.** The lock - each product's direct protocol pin EQUALS the revision embedded in its selected core release - is currently prose in this task and in docs/dependency-pinning.md. Nothing fails if the two drift. A manifest cannot check it: macos-agent's `Package.swift` cannot read the core's compiled define at manifest-resolution time.

**Frozen mechanism, so this does not become a fifth design park.** macos-agent passes its own `protocolRevision` literal through as a define on one macos-agent target, and a single macos-agent unit test asserts that value equals `BrewMDMAgentBuild.compiledProtocolRevision` from the core. Two lines plus one assertion. Do NOT build a manifest parser, a generator, or a script that greps two repositories - a wave 58 CodeRabbit finding asking for a general Swift manifest parser was correctly dismissed as outside the mechanical extraction, and this is the same trap.

**Remaining ledger, all already granted:** Package.swift, Package.resolved, .github/workflows/ci.yml, Scripts/check-ci-policy.sh, Scripts/check-ci-policy.test.sh, Scripts/build-linux-neutral.sh, Scripts/linux-neutral-targets.txt, docs/architecture.md, deletion of the four extracted sources, three tests and the fixture, and one new equality-lock test.

The two `check-ci-policy.sh` traps recorded on 2026-08-21 still apply verbatim to wiring the second deploy key: update the expected secret-reference set, keep the mutation suite failing as designed, and describe tokens rather than quoting them anywhere in the file including comments.

WAVE 59 PARKED AT SWIFTPM VERSION CONTRACT. The macOS repin was integrated locally through the frozen equality-lock test and three-job private checkout/immutable mirror policy, and the CI policy mutation suite passed. SwiftPM then refused dependency resolution because stable package brewmdm-agent-core 0.1.0 depends on protocol by revision: a stable-version dependency may not contain an unstable-version transitive requirement. The plausible revision requirement revision: "v0.1.0" would select the immutable tag and retain the exact CI SHA assertion, but the goal froze exact: "0.1.0", so root did not substitute it without approval. WIP is recoverable on pushed branch wip/wave59-agent-core-repin-blocked at 962bef6. No product bytes landed, CodeRabbit was not run, exact-head CI/release were not attempted, and the declared BMA-0031 test release is unused.

## PACKAGE REQUIREMENT DECIDED - Rob, 2026-08-23: revision form, tag coordinate

Wave 59's diagnosis is accepted: SwiftPM refuses `exact: "0.1.0"` because a stable-version requirement may not carry an unstable-version transitive requirement, and agent-core pins protocol by revision. Parking rather than substituting against a frozen constraint was the correct call.

**The frozen requirement is now `revision: "v0.1.0"`.** `exact: "0.1.0"` is withdrawn. Restructuring protocol to carry semver so a stable core release becomes legal was considered and REJECTED - protocol is immutable-per-revision by deliberate design, and versioning it converts a bounded mechanical repin into a protocol release-model change.

**A tag name is movable and a SHA is not, so the CI assertion carries the immutability.** Rob chose the tag coordinate in the manifest with that weakness stated. It is mitigated at no cost by the mechanism already in the workflow: **the agent-core mirror step asserts `git rev-parse HEAD` equals the full 40-character SHA `9b9acf8ad4e49bac57d4af217cc3ec7c055f82cb`, NOT the string `v0.1.0`.** If the tag is ever moved, resolution changes and that assertion fails loudly in CI instead of silently building different bytes. This is the same shape the protocol mirror already uses; it is not an extra mechanism.

Everything else the wave 59 lane built stands and must be recovered rather than rewritten. **WIP is complete and pushed at `962bef6` on `wip/wave59-agent-core-repin-blocked`**: 18 files, +134/-1796, carrying the equality-lock test, the three-job private checkout and immutable mirror wiring, the CI policy update with its mutation suite passing, and the removal of the four extracted sources, three tests and the krb5 fixture. **Change the package requirement, keep the rest.**

WAVE 60 PARK. Rebased wave 59 WIP and applied revision: v0.1.0 plus regenerated resolution at SHA 9b9acf8ad4e49bac57d4af217cc3ec7c055f82cb. CI policy passed, 29/29 mutations failed as intended, protocol count 42. Full gate exposed defects already in 962bef6: stale local BrewMDMBuild/BrewMDMInventoryCore dependencies after target removal; package policy expects 26 protocol product references and one package while manifest has 23 and two; a test target imports removed BrewMDMBuild. Repair exceeds the frozen one-line/do-not-rewrite boundary. Preserved at pushed wip/wave60-agent-core-repin-parked commit 6beebf7. CodeRabbit completed zero findings after one uncaptured no-complete invocation. No exact-head CI or release dispatch; the declared release is unused for this exact gate failure.

DECISION 1A -- Rob, 2026-08-23. Repair scope on the preserved WIP is authorised, NARROW. Repair only what blocks the package gate on wip/wave60-agent-core-repin-parked at 6beebf7: dependencies pointing at targets the extraction removed, and stale package-policy occurrence counts. Rebase onto current main; do NOT rewrite the WIP and do NOT redesign the extraction. Option B (abandon the WIP and redesign) was REJECTED -- nothing has shown the extraction design to be wrong, and the repin itself already proved out: 29/29 mutations rejected, three CI mirror assertions on the full SHA rather than the movable tag, protocol occurrence count 42.

CORE COORDINATE CHANGED TO v0.1.1 -- Rob, 2026-08-23. v0.1.0 (9b9acf8) is SUPERSEDED and must not be selected. It stays published and immutable; no retag, no move, no delete. The product now selects revision: "v0.1.1", which dereferences to 5918583, and every CI mirror assertion pins the 40-character SHA 5918583 rather than 9b9acf8ad4e49bac57d4af217cc3ec7c055f82cb or any tag string. The WIP at 6beebf7 pins the OLD SHA throughout, so that repin is part of the narrow repair, not separate from it.

Why v0.1.0 was superseded: c495786 fixed a latent manifest defect it had frozen. Package.swift retyped the protocol SHA into the BREWMDM_PROTOCOL_REVISION_ define instead of interpolating protocolRevision, so repinning the dependency alone built clean while compiledProtocolRevision reported the OLD revision. The define now interpolates, and Scripts/check-package-policy.sh rejects a hard-coded, drifted or missing define with three negative fixtures in its .test.sh. v0.1.0 had no landed consumer when it was superseded, so no repin cycle is owed. See brewmdm-agent-core/docs/dependency-pinning.md, updated 5918583.

macos-agent carries the IDENTICAL define defect at Package.swift:13 and Sources/BrewMDMBuild/BrewMDMAgentBuild.swift:44. It was deliberately NOT fixed on main: the WIP rewrites that manifest and deletes that source file outright, so a main-side fix would only conflict. Whichever manifest survives this repair must interpolate, not retype.

WAVE 61 IMPLEMENTATION LANDED; REAL RELEASE DISPATCH REMAINS. The Linux-CI-proven moving set is now consumed from immutable agent-core revision v0.1.1 at full SHA 5918583, with the product direct protocol pin equality-locked to the revision embedded in that core release. No conditional compilation was added to signing, packaging, or notarisation paths. The required hidden, case-insensitive full-match inventory reports 27 selected-SHA occurrences including release-package.yml and zero superseded-core-SHA occurrences. Scripts/check.sh completed exit 0 with complete repository gate passed; Package.resolved remained stable at SHA-256 3f906f36f59b78c552c25ca84867860ff993578f45f3a106bdd67c3273b2fd57. Implementation commit 75d51e93fb810a12eb96efa46001c71548e6652c is pushed on main and exact-head CI run 32640894863 completed success, including both Swift matrices, Linux-neutral build, policy/workflow/installer jobs, and the repaired isolated packaging check using package-local private mirrors. AC1, AC2, AC4 and DoD1 are therefore proven. AC3 and AC6 remain unchecked because the one declared real release-package dispatch was not used: github.actor must be rknightion, so Codex cannot dispatch it. Keep the task In Progress until Rob dispatches the returned exact inputs and that real signing/notarisation run succeeds.

COUNT CORRECTION 2026-08-23 (assistant). The wave 61 note reports "27 selected-SHA occurrences including release-package.yml". The measured figure at 6c1f7c0 was 28, not 27, using the required rg --hidden -io -F <sha> with backlog/, docs/history/ and .build/ excluded. The rest of that note verified exactly: Package.resolved SHA-256 3f906f36f59b78c552c25ca84867860ff993578f45f3a106bdd67c3273b2fd57, zero superseded-core-SHA occurrences, exact-head CI 32640894863 success. Acceptance for a future repin is that the new count equals the old, so a wrong baseline offsets the next repin permanently -- the corrected core-SHA baseline is 28.

PROTOCOL PIN COUNT RESTORED TO 42 at 27a2bd1. It had drifted to 43. The cause was the assistant, not the lane: the hard-coded-revision-define fixture mirrored into Scripts/check-package-policy.test.sh carried the protocol SHA as a literal. That is an occurrence no repin maintains, and the audit counts documentation, so it would have offset every future count by one forever -- the exact trap doc-0002 records. The fixture now reads the revision out of Package.swift at run time, preserving the "even the correct SHA hard-coded is rejected" semantics with no literal. Same fix mirrored into agent-core at f7ab57f. Both policy self-tests witnessed green; CodeRabbit completed with 0 findings.

agent-core main has moved past v0.1.1 (5918583) to f7ab57f, and v0.1.1 is NOT superseded by that move. The change is test-script only and is not consumed by any product; the manifest v0.1.1 froze is unchanged. Keep the product pinned at v0.1.1 / 5918583.

RELEASE ATTEMPT 1 PRODUCED NO PACKAGE -- 2026-08-23. Run 32647213752, dispatched at 15:00:56Z from main at b5def04 with version=0.3.34-wave61.b5def04, channel=beta, build_variant=test, window 0.3.33-0.3.34, macOS 26.0-27.9, rollback_floor=400. It ran 90 minutes and GitHub reported conclusion "cancelled". Nobody cancelled it: release-package.yml sets timeout-minutes: 90 and the job hit it inside step 7 "Run complete repository gate". Steps 8-12 -- OpenBao signing material, the production release key, install, build/sign/notarise/staple, and artifact upload -- all show "skipped". No Apple notarisation was submitted and no signing material was ever read, so nothing was consumed and nothing leaked. AC3 and AC6 remain UNPROVEN.

CAUSE, and it is structural rather than a one-off. The release job is runs-on: brewmdm-signing. CI Swift jobs are runs-on: macos-pool. Those labels are NOT disjoint -- every macOS runner in the org carries macos-mbp14, macos-pool, brewmdm-signing, and mbp14-1 and mbp14-2 are two runners on the SAME physical Mac. A release and a CI build therefore land on one machine and block on the SwiftPM mutex, which produces no output at all rather than an error. CI concurrency ci-${{ github.ref }} with cancel-in-progress protects CI runs from each other; the release group protected-package-build only serialises releases against other releases. NOTHING protects a release from CI.

The trigger was the assistant pushing to macos-agent while the release ran: 9718220 at 15:01:31Z started CI on the same pool 35 seconds after the release job began, and 84db8af at 16:30 started another. Both are assistant commits. This was avoidable and the rule was already written in the wave 61 goal ("two concurrent macos-agent builds block silently with no output").

RULE, now recorded in docs/endpoint-update-release.md: dispatch a release only when the macOS pool is idle, and land NO commits on macos-agent until it completes. Verify with gh api orgs/m7kni/actions/runners -q ".runners[]|select(.busy==true)|.name" before dispatching.

RE-DISPATCH IS PENDING, NOT ABANDONED. It must be at the then-current head, not b5def04, and the version string must match that head. The declared wave 61 test release is therefore still unused in the sense that matters -- no bytes were produced.

RELEASE SUCCEEDED 2026-08-23. Run 32658684424 from main at 9126801, version 0.3.34-wave61.9126801, 8m33s. Every step green: repository gate, OpenBao signing material, install, build/sign/notarise/staple, artifact upload, and signing-material removal. Artifact brewmdm-macos-agent-test-912680109ed90283d738d3319409a3f1d8a70f49, 17,145,006 bytes. Step 9 (production endpoint-update release key) correctly SKIPPED because build_variant=test. Recorded in docs/endpoint-update-release.md.

This is the declared wave 61 test release, USED. It had been declared and unused across six consecutive waves.

FOUR ATTEMPTS, and the three failures were all real pre-existing defects rather than flakes:
- 32647213752: swift test hung 5310s and the job hit timeout-minutes: 90, which GitHub reports as "cancelled". Environmental contention. Fixed the DIAGNOSIS by bounding the gate step to 30 minutes.
- 32653587280: FAILED in 5m46s naming the step -- the bound working as intended. Surfaced that test-package-skeleton compared a resolution against a second resolution of the same path, a tautology whose message promised a check against Package.resolved. Fixed at cf584c7.
- 32655446203: FAILED at the agent-core block, which hardcoded .build/checkouts/brewmdm-agent-core and matched the pin by exact identity. Neither holds under the release mirrors. Fixed at 9126801.
- 32658684424: SUCCESS.

Both landed fixes are release-path-only defects that CI structurally could not catch, because CI configures no mirrors for packaging and passes BREWMDM_AGENT_CORE_ROOT explicitly while the release passes nothing. That divergence is now filed as BMA-0043.

SIGNING WORKS ON macmini-1 -- first evidence since BMA-0039, where that host failed with "1 certificate imported / 0 valid identities found" for want of the _ghrunner account and the Apple G2 intermediate. BMA-0008 recorded bringing it to parity; this run proves it. The run landed there because both mbp14 slots were occupied by portie and backlog.md-iOS CI at dispatch time, so the scheduler had exactly one choice.

REMAINING FOR AC3 AND AC6: the package exists and is notarised, but it has NOT been hand-installed on the lab endpoints, so neither criterion is checked yet. Both VMs run 0.3.33-wave49.838568f-test and the floor at 400 admits them.

HAND-INSTALL BLOCKED, 2026-08-23. AC3 and AC6 stay unchecked. The notarised package cannot be installed on a stock Mac: `sudo installer -pkg BrewMDM-0.3.34-wave61.9126801-test.pkg -target /` fails on macos26 at `postinstall`, stage `command-path-shim-reconciliation`, AFTER PackageKit has shoved the payload. Filed as **BMA-0044**, which carries the full root cause.

**This is NOT a wave 61 regression.** The failing code is BMA-0005's, landed at `d345126` on 2026-08-21. At `838568f` (0.3.33) `DarwinBrewCommandPathShimProbe` did not exist and the lifecycle wired no real shim, so it used the noop that cannot throw. 0.3.34 is simply the first build in which that code runs on an endpoint. The agent-core extraction is not implicated: the two shim defects are a gid check against `/Library/Application Support` (`root:admin` on stock macOS) and an unwrapped error path in `reconcile()`, neither of which moved.

macos26 is left mixed - 0.3.34 binaries on disk, 0.3.33 receipt, services still loaded by the postinstall's compensating trap, `brewmdmd` still the pre-install process. **macos27 was deliberately not touched** and remains wholly on `0.3.33-wave49.838568f-test`; reproducing a known failure on the second lab endpoint buys nothing.

AC3 reads "builds, signs and notarises through the existing workflow with no behavioural change, proven by a real dispatch rather than a dry run", and AC6 asks only that the rarely-dispatched workflow be dispatched. **Run 32658684424 satisfies both on their literal wording** - it built, signed, notarised and stapled from `main` at `9126801`, and it is the first release-package dispatch since the path change. They are being held unchecked anyway, because the package that dispatch produced does not install, and checking them would record the release path as proven while a shipped build is uninstallable. Close them together with BMA-0044, or split the install proof onto BMA-0044 explicitly - do not check them silently.

AC3 AND AC6 CLOSED, 2026-08-23. Release run 32664137629 from `main` at `0561812` built, signed, notarised and stapled `0.3.34-wave61.0561812-test`, and the package **installs**, which the previous successful dispatch's package did not. Hand-installed on macos26 and macos27; both report receipt and bundle agreeing, services loaded, `policy-converged` and `inventory-published` on the new build.

The blocker was BMA-0044, not this extraction. Nothing in the agent-core repin was implicated - the two defects were BMA-0005's PATH shim, and the fix touched only `BrewMDMInstallLifecycle.swift` and its tests. The extraction itself has now been exercised end to end through the release path twice.

macos26's mixed state from the failed install is repaired by this install, since the receipt only updates when postinstall succeeds.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Parked before code movement because the mandatory real signing/notarisation dispatch has unspecified required inputs; an empty dispatch returned HTTP 422 and no run. BMA-0030 is green, so the precise resume boundary is approved exact test-release inputs plus authority to execute that dispatch.

Wave 54 removed the test-release blocker but parked before code movement on the still-unresolved shared-core package location and immutable two-product pin order. No files or builds occurred; the reserved test release is unused.

Wave 55 re-proved the exact Linux-neutral moving set and 42 protocol occurrences, but parked before the mandatory AC5 document or any code movement because current non-core macOS targets retain direct protocol imports and the frozen pin graph does not say whether equality-locked direct pins are allowed. No files or builds occurred; the declared release is unused.

Wave 56 completed the mandatory documentation-first step at agent-core aa8dbc8, then parked before source movement because no immutable core tag/version or tag-publication authority is specified. AC1-AC4 and AC6 remain unproven; the declared BMA-0031 test release is unused.

Wave 59 reached a SwiftPM contract contradiction: exact stable v0.1.0 cannot resolve because agent-core transitively pins protocol by revision. The complete bounded WIP is pushed at 962bef6 on wip/wave59-agent-core-repin-blocked. Parked for the package-requirement decision; no product bytes or release landed.

Wave 60 parked after the authorised repin exposed pre-existing inconsistencies in frozen WIP. Resume by authorising stale target dependency and package-policy repair, then full gate, exact-head CI and release.
<!-- SECTION:FINAL_SUMMARY:END -->
