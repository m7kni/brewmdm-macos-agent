# Endpoint update release windows

What the `release-package.yml` compatibility inputs mean, and why the obvious
value for the agent-version floor was wrong until 2026-08-10.

## The version shape

Every BrewMDM agent version is a semver **prerelease**: `X.Y.Z-wave.N.<sha>`, for
example `0.3.15-wave.7.83b8174`. That string is the package's
`CFBundleShortVersionString`, it is what the daemon reports as `agentVersion`,
and it is what `EndpointUpdateStager.matchesTarget` range-checks against a
manifest's compatibility window. No BrewMDM build has ever been a plain `X.Y.Z`.

The wave is its own numeric identifier (`wave.N`), so semver precedence orders
releases by wave number: `wave.10` is above `wave.9` and `wave.102` above
`wave.91`. Builds before this shape wrote `waveN`, which compares as text and
puts `wave102` below `wave91`. Those rows stay in the ledger below as history;
the comparator still parses them, and the release workflow no longer accepts
the old shape.

`release-package.yml` refuses a `version` outside `X.Y.Z-wave.N.<sha>` (no
variant suffix, 7 to 12 lowercase hex digits) and one that does not sort above
the newest version in the ledger below, compared without the commit so a repeated
wave is refused. At one `X.Y.Z`, `wave.N` sorts below the old `waveM`, so the
first release in the new shape also raises `Z`. Append each dispatched version
to the ledger, because that table is what the check reads.

The packaged release version is a different string: `X.Y.Z-wave.N.<sha>-<variant>`,
for example `0.3.16-wave.8.94c4fb7-test`. That one identifies the artifact and the
installed receipt. It is **not** what the compatibility window is compared
against.

## Why a plain floor excludes everything

The comparator implements full semver precedence
(`Sources/BrewMDMEndpointUpdate/EndpointUpdateTestRootVerifier.swift`), including
the rule that a prerelease sorts **below** the release it belongs to:

```
0.3.15-wave.7.83b8174  <  0.3.15
```

So `minimumAgentVersion = 0.3.15` puts the floor above every build made for
0.3.15, and the window matches nothing. Release `b79f3e8a` shipped that way: the
endpoint resolved the manifest on every 300-second poll, rejected it in
`matchesTarget`, never requested the package, and — because the poll loop
swallows failures without a diagnostic (#39) — said nothing for two hours.

`X.Y.Z-0` is the prerelease-inclusive form. A numeric prerelease identifier sorts
below a text one, so `0.3.15-0` is below every `0.3.15-wave.N.<sha>` and below
`0.3.15` itself.

## What the inputs mean now

`Scripts/normalize-endpoint-update-window.sh` runs before the gate, the build and
the notarisation, and decides the effective window.

| Input | Written as | Effective meaning |
| --- | --- | --- |
| `minimum_agent_version` | `X.Y.Z` | normalised to `X.Y.Z-0`: that version and every build made for it |
| `minimum_agent_version` | `X.Y.Z-<pre>` | taken literally, for a floor part-way through a version |
| `maximum_agent_version` | `X.Y.Z` | `X.Y.Z` and every `X.Y.Z-wave.N.<sha>` — **not** normalised |
| `minimum_macos_version` / `maximum_macos_version` | `X.Y` | literal; macOS versions are never prereleases and a prerelease bound here is rejected |

The ceiling is deliberately left alone. A bare `X.Y.Z` already outranks every
prerelease of `X.Y.Z`, so appending `-0` there would exclude exactly the builds
the ceiling exists to admit.

Rejected at dispatch, before anything is signed:

- a bound the comparator cannot parse, including build metadata (`+…`, excluded
  from semver precedence) and underscores — either way the window matches nothing
- an inverted window
- a window that does not admit the version being shipped

That last one is the ceiling's version of the same defect. `staged()` re-checks
the window against the running agent on every poll, so an endpoint that has just
applied the package re-reads it as the new version. `stagedForTerminalOutcome()`
is deliberately exempt and skips target matching, so the terminal report itself
survives a window it no longer fits.

The signer refuses a bare `minimumAgentVersion` as a last gate before the window
enters the signed bytes — after signing, a wrong window costs another Apple
notarisation, because it cannot be edited.

## Worked example

Shipping `0.3.17-wave.8.<sha>` to a fleet running `0.3.15-wave.7.83b8174`:

```
version=0.3.17-wave.8.<sha>
minimum_agent_version=0.3.15      # effective 0.3.15-0
maximum_agent_version=0.3.17      # admits 0.3.17-wave.8.<sha>
minimum_macos_version=27.0
maximum_macos_version=27.9
```

## The rollback floor has no other durable home

`rollback_floor` is a monotonic `UInt64` that the signer writes into the manifest
and the endpoint persists as `endpoint-update-rollback-floor-v1` in
**`/private/var/db/brewmdm-installer`**. `EndpointUpdateForwardApplyGate` calls
`advance(to:)` with the incoming manifest's floor and
`DarwinEndpointUpdateRollbackFloorStore` answers four ways: an empty store
accepts anything; an equal value is `.unchanged`; a higher value `.advanced`;
a lower value is `.rejected`, and the apply is refused at stage
`rollbackAuthorization` with cause `rollbackFloor`. **There is no lowering path
— no reset call, no protocol field.**

That makes it the one release input with no source of truth in this repository,
and on 2026-08-19 a sweep of both boards, both consumers and every doc found **no
record of any value ever dispatched**.

**CORRECTED 2026-08-23: the floor does NOT go away on re-enrolment, and the
2026-08-19 row below says it does.** The floor lives in
`/private/var/db/brewmdm-installer`; the enrolment binding and policy trust
state live in `/private/var/db/brewmdm`, a different directory that the
documented re-enrolment procedure removes. The floor is untouched by
re-enrolment and by a staging database drop. **The only way back down is
deleting a root-owned file on each endpoint by hand**, which is host mutation.
Treat a raise as permanent per endpoint.

### Authority — Rob, 2026-08-23

**The assistant's main thread may choose and dispatch any `rollback_floor`,
including a raise, without asking.** Every dispatched value is appended to the
table below in the same session.

**A codex wave or lane may never choose one.** It returns the exact inputs and
stops; the main thread dispatches. This is not only policy — `release-package.yml`
is `workflow_dispatch` gated on `github.actor == 'rknightion'`, so a lane cannot
dispatch at all. The rule exists so a lane does not *pick a value* that the main
thread then fires unexamined.

**Record every dispatched value here.** A release that raises the floor and
leaves no note makes the next one a guess.

| Date | Version | `rollback_floor` | Outcome |
| --- | --- | --- | --- |
| 2026-11-23 | `0.3.60-wave.1.1527523-test` | 400 | Succeeded on source `1527523`, the first signing run in a throwaway VMPal macOS VM (runner `mbp16-1-1795455798`). Beta, test variant, agent window `0.3.50` to `0.3.60`, macOS `27.0` to `27.9`, floor held at 400. The repository gate, OpenBao read, signing, notarization, stapling and upload passed. Artifact `14848750282`, package `BrewMDM-0.3.60-wave.1.1527523-test.pkg`, 22,374,893 bytes, SHA-256 `81733df4831fb780caf6deee9947114dd205779d8743bbac9cb9288ea3056a4a`. The package matched its checksum sidecar and provenance. Independent macOS checks accepted its staple and Notarized Developer ID installer signature. Not installed on any endpoint. [Run 45230903612](https://github.com/m7kni/brewmdm-macos-agent/actions/runs/45230903612) |
| 2026-11-19 | `0.3.60-stage.645e7a7-test` | 400 | Attempt 2 succeeded after the team agreement was accepted. The repository gate, signing, notarization, stapling, Gatekeeper assessment and upload passed on the same source and inputs. Artifact `14558932579`, package `BrewMDM-0.3.60-stage.645e7a7-test.pkg`, 22,347,718 bytes, SHA-256 `4fb2cbd2f58e5033d395b23f368bbf1589ba2ec8d1906fb1c4b0a0be4c6da2c5`. The package matched its provenance and checksum sidecars. Independent macOS checks accepted its staple and Notarized Developer ID installer signature. [Run 44575949719, attempt 2](https://github.com/m7kni/brewmdm-macos-agent/actions/runs/44575949719/attempts/2) |
| 2026-11-19 | `0.3.60-stage.645e7a7-test` | 400 | Protected beta test build on source `645e7a7` used agent versions `0.3.50` to `0.3.60` and macOS `27.0` to `27.9`. The repository gate and Developer ID signing passed. Apple notarization returned HTTP 403 because a required team agreement was missing or expired. No stapled artifact was uploaded. [Run 44575949719](https://github.com/m7kni/brewmdm-macos-agent/actions/runs/44575949719) |
| 2026-09-09 | `0.3.51-wave102.7d3ccf8-test` | 400 | WAVE 102 LANE C DECLARED. Exact source `7d3ccf8`, all eight CI jobs passed in run34330669896; repository and release queues idle before dispatch. Beta, test variant, agent window `0.3.38` to `0.3.51`, macOS `26.0` to `27.9`. One dispatch only. Package, sidecar and installed proof pending; terminal result follows as a separate row. |
| 2026-09-09 | `0.3.51-wave102.7d3ccf8-test` | 400 | WAVE 102 TERMINAL: run34331320165 succeeded at source7d3ccf8. Artifact10096357552 exists; package20614032 bytes, SHA256 `5645b293be785b56b49c8c7cbbcd4052867e58f76fde01bf7b3d616d267c9f05` from its own sidecar, matching provenance. Signature, Gatekeeper and staple passed. Both guests installed successfully; explicit daemon restarts and settled six-check doctor passes. macos26 concrete-version auto_updates Amethyst0.24.2 to0.24.3 produced changed/executed-contained; induced kitty artifact no-op produced unchanged/execution-failed-contained despite brew exit0; unsupported Rectangle receipt produced unavailable/containment-unknown. Populated kitty changed upgrade preserved settings, Dock, login item and inode under granted FDA, resolving BMA0062 AC1/4 and BMA0078 AC4 provisional proof. Five Owner operations: two success, three failure (unsupported, pre-launch denial, expected no-op). Production-key step skipped. One dispatch consumed, floor held400, no second dispatch or production release. |
| 2026-09-08 | `0.3.51-wave101.<sha>-test` (declared only) | 400 | **WAVE 101 LANE D: DECLARED, UNDELIVERED; NO DISPATCH.** Lane A completed two bounded corrections but its source did not land. Final independent SECURITY blocked the repeated false-pass/cleared-greedy-post-state family: the success test never consumes its changed post-state, while production rejects an actual cleared greedy flag despite a changed launch witness. Full local gate passed with SwiftLint234/234; this does not discharge the defect. This final stop supersedes the premature root orchestration checkpoint. Declared inputs: beta, `build_variant=test`, agent window `0.3.38` to `0.3.51`, macOS `26.0` to `27.9`. No workflow run, artifact, package sidecar, installation or live witness resulted. Floor400 was neither delivered nor spent, and the single dispatch was not consumed. BMA-0062 AC1/AC4 and BMA-0078 AC4 remain explicitly provisional because re-verification was not attempted. Resume in a newly authorized bounded BMA-0079 correction cycle, then accepted source and exact CI before any release. |
| 2026-09-07 | `0.3.54-wave99.3a98e67-test` | 400 | Wave 99 sole test release, source `3a98e67`, run `34169906943`, dispatched at `23:24:03Z` after exact-source CI `34169607732` passed all eight jobs. Beta channel, agent window `0.3.50` to `0.3.54`, macOS `26.0` to `27.9`. Floor held at 400. Both signing hosts were idle and their OpenBao health checks returned 200 immediately before dispatch. Run succeeded, including signing, notarisation, stapling, upload and cleanup; the production-key step was skipped. Package size 20422918 bytes, SHA-256 `a943d43cb5e9bcb03d0e4fdd12860f324dd7242252b6edd710a7be43c1263236`, verified against its own sidecar and provenance. Local Developer ID signature, Gatekeeper and staple checks passed. Installed successfully on macos26 then macos27; both daemons explicitly restarted and each passed all six doctor checks. Live include operation `23dda0bc-6283-491d-b876-bd6ce7245e1a` performed the greedy upgrade with changed executable bytes and preserved populated configuration, Dock and login-item state under granted FDA. Skip control `ea36bc97-1ef4-42a8-9fdf-3bafd2094ef2` correctly refused the greedy-only fixture before launch and preserved those settings. No second dispatch is authorized. |
| 2026-09-06 | `0.3.52-wave95.dd9cb4f-test` | 400 | Wave 95 single test release from `dd9cb4f1e8ee0199fd6f9a4ac9eb15072a3e58b9`, run `34042974550`, succeeded at `16:05:44Z`. The complete repository gate, signing, notarisation, stapling, upload and cleanup passed; the production endpoint-update key step was skipped for the test variant. Beta channel, agent window `0.3.50` to `0.3.52`, macOS `26.0` to `27.9`. Artifact `brewmdm-macos-agent-test-dd9cb4f1e8ee0199fd6f9a4ac9eb15072a3e58b9`, package `BrewMDM-0.3.52-wave95.dd9cb4f-test.pkg`, 20,313,953 bytes, SHA-256 `9ac0add6afe124bdbf369b1e954d6438bb25088f2d3f261ad1bbc2a384fb5f56`. Local sidecar, provenance, Developer ID signature, staple and Gatekeeper checks passed. Not installed yet; installation follows the stage rebuild and MDM reenrolment. No agent commit occurred while the release ran. |
| 2026-09-07 | `0.3.53-wave98.a6fe293-test` | 400 | Wave 98 single test release, dispatched by main before the wave from exact `main` SHA `a6fe293c6473d93b13089f85c93693ed5161e58d` (the head carrying the explicit cask upgrade policy and the generated device-facts null encoding). Run `34143775973`, created `16:32:57Z`, succeeded at `16:52:57Z`. The complete repository gate, signing, notarisation, stapling, artifact upload and cleanup passed; the production endpoint-update key step was skipped for the test variant. Beta channel, agent window `0.3.50` to `0.3.53`, macOS `26.0` to `27.9`. Artifact `brewmdm-macos-agent-test-a6fe293c6473d93b13089f85c93693ed5161e58d`, 20,116,745 bytes, package `BrewMDM-0.3.53-wave98.a6fe293-test.pkg`, 20,390,605 bytes, SHA-256 `ec36e246dcc7a8a472bd5e6b9105268aefae886b08a97241aa4a3045f5483057` from its own `.sha256` sidecar, verified locally. Floor held at 400. Not yet installed on any endpoint at the time of this row; wave 98 hand-installs it on macos26 then macos27. |
| 2026-09-04 | `0.3.51-wave91.2af7b88` | 400 | Wave 91 single declared test-variant dispatch for BMC-0179 AC2. Run 33916333837, source `2af7b88`, queued at 20:27:41Z. Window `0.3.50` to `0.3.51`, macOS `26.0` to `27.9`, channel beta. No package or installation proof yet; terminal outcome will be appended. Shared macOS pool unchanged. |
| 2026-09-04 | `0.3.51-wave91.2af7b88-test` | 400 | Terminal outcome: run 33916333837 succeeded at 20:38:02Z, including the repository gate, signing, notarisation, stapling and signing-material cleanup. Package SHA-256 `d53708d493b030706f365fe363b05a5c8beac7843f3e23637734f2fdfdd8636b`, 19,884,615 bytes, matched sidecar and provenance. macos26 accepted its installer signature and notarisation; first install and same-package reinstall retained the receipt version and passed all six doctor checks after the daemon settled. Immediate reinstall readback temporarily showed enrolment starting, then recovered. The test variant skipped the production endpoint-update signing-key step as intended. No production release was dispatched. |
| 2026-08-19 | `0.3.32-wave47.d734713` | 400 | **no package** — both dispatches failed at codesign on a gfmbp VM runner, see BMA-0039 |
| 2026-08-19 | `0.3.32-wave47.dfe996d` | 400 | dispatched on `macos-host-mbp14` after the runner pin |
| 2026-08-19 | `0.3.33-wave49.838568f` | 400 | BMA-0040 v4 keyed-binding ceremony. `channel=beta`, `build_variant=test`, window `0.3.32`-`0.3.33`, macOS `26.0`-`27.9`. Run 32307304174 from `main` at `838568f`, notarised and stapled. Hand-installed on both lab endpoints; both re-enrolled onto keyed v4 bindings. Floor deliberately held at 400: a raise buys nothing here and re-enrolment deletes the per-endpoint store anyway. |
| 2026-08-23 | `0.3.34-wave61.b5def04` | 400 | BMA-0031 shared-core extraction, closing AC3/AC6. `channel=beta`, `build_variant=test`, window `0.3.33`-`0.3.34`, macOS `26.0`-`27.9`. Run 32647213752 from `main` at `b5def04`. Both lab endpoints verified on `0.3.33-wave49.838568f-test` before dispatch, so the floor admits them. Floor held at 400. **NO PACKAGE — the run hit its 90-minute `timeout-minutes` inside "Run complete repository gate" and GitHub reported it as `cancelled`. Signing and notarisation never started, so no Apple submission was consumed and the floor was never delivered.** Cause: concurrent macOS builds on one physical Mac — see the runner-label note below. |
| 2026-08-23 | `0.3.34-wave61.9126801` | 400 | **BMA-0031 shared-core extraction — SUCCEEDED.** Run 32658684424 from `main` at `9126801`, 8m33s. Signed, notarised, stapled; artifact `brewmdm-macos-agent-test-912680109ed90283d738d3319409a3f1d8a70f49`, 17,145,006 bytes. `channel=beta`, `build_variant=test`, window `0.3.33`-`0.3.34`, macOS `26.0`-`27.9`. Floor held at 400 (`.unchanged` on both endpoints, which run `0.3.33-wave49.838568f-test`). Step 9, the production endpoint-update key, correctly skipped for a test variant. **First evidence of a successful signing run on `macmini-1` since BMA-0039** — it was the host that failed there, and this proves the parity work landed. | **THE PACKAGE DOES NOT INSTALL — see BMA-0044.** `installer` fails at `postinstall`, stage `command-path-shim-reconciliation`, after PackageKit has already shoved the payload, so macos26 is left with 0.3.34 binaries under a 0.3.33 receipt. macos27 was deliberately not touched. The defect is BMA-0005's PATH shim (`d345126`, 2026-08-21), not the extraction: 0.3.34 is the first build that wires a real shim rather than the noop. Nothing was delivered through the endpoint-update path, so the floor is untouched on both endpoints. |
| 2026-08-23 | `0.3.34-wave61.0561812` | 400 | **BMA-0044 fix — SUCCEEDED AND INSTALLED.** Run 32664137629 from `main` at `0561812` on `macmini-1`. Signed, notarised, stapled; artifact `brewmdm-macos-agent-test-05618127ce0b53f60397a5d1343200945b9abf2c`, sha256 `3a2ab759…`. `channel=beta`, `build_variant=test`, window `0.3.33`-`0.3.34`, macOS `26.0`-`27.9`, floor held at 400. Step 9 correctly skipped for a test variant. **Hand-installed on macos26 and macos27, both `installer` exit 0** — the first BrewMDM package carrying the real PATH shim that installs at all. Both endpoints verified on receipt, bundle, services, `policy-converged` and `inventory-published`. The shim writes its marker for the first time and stays correctly inert (`collision-check-unavailable`, no activation, no `/opt/brewmdm`). |
| 2026-08-23 | `0.3.35-wave62.df602bc` | 400 | **WAVE 62 RELEASE A — SUCCEEDED AND INSTALLED.** Run 32670682163 from exact `main` SHA `df602bcdc6c72cc601a9e2aedadb8cdc0f71bb3a` completed successfully in 8m50s after exact-head CI run 32670483911 succeeded. It signed, notarised and stapled artifact `brewmdm-macos-agent-test-df602bcdc6c72cc601a9e2aedadb8cdc0f71bb3a` (GitHub artifact 17,147,723 bytes; package 17,382,352 bytes; package sha256 `c19053c0e5eb5d72915fa4399a251cf9ad79dd1a1bfc978200fe48ef1fca0816`). `channel=beta`, `build_variant=test`, window `0.3.34`-`0.3.35`, macOS `26.0`-`27.9`, floor held at 400; the production endpoint-update key correctly skipped for the test variant. Hand-install returned exit 0 on both `macos26` and `macos27`; each then reported receipt `0.3.35-wave62.df602bc-test`, app and daemon bundle `0.3.35-wave62.df602bc`, fresh daemon/root-helper PIDs, all four system services and a live user agent. Staging independently recorded HTTP 200 policy reads for both devices at 22:39:50Z/22:40:19Z and HTTP 200 inventory publications at 22:37:49Z/22:37:50Z. The PATH shim remained inert on both: root-owned 0644 marker `collision-check-unavailable`, no `/private/etc/paths.d/00-brewmdm`, and no `/opt/brewmdm`. Verified temporary package copies were removed from both endpoints. Release B remained reserved and undispatched. |
| 2026-08-24 | `0.3.36-wave67.bb426f9` | 400 | **WAVE 67 RELEASE A — SUCCEEDED AND INSTALLED ON MACOS26.** Run 32826422888 from exact `main` SHA `bb426f9c3dc5e281b5617593f0aab8f53f848e3b` signed, notarised and stapled the test package with sha256 `3cf6068cb3d13d501efc7c5a77ca4542bf4ef83158630d6288871ed5e1b2bd3b`. `channel=beta`, `build_variant=test`, agent window `0.3.35`-`0.3.36`, macOS `26.0`-`27.9`, floor held at 400. Hand-install on `macos26` returned exit 0 and updated its receipt to `0.3.36-wave67.bb426f9-test`; activation remained unavailable and `macos27` was deliberately not touched. |
| 2026-08-25 | `0.3.37-wave68.f0c7462` | 400 | **WAVE 68 RELEASE B — SUCCEEDED; FIRST-HOST ACTIVATION FAILED AND WAS DEACTIVATED.** Run 32893911605 from exact `main` SHA `f0c74625603a8cf5264041aba2e576ac585585b5` completed successfully. It signed, notarised and stapled `BrewMDM-0.3.37-wave68.f0c7462-test.pkg`, sha256 `09b2b58cb1cd5e2e6b7d541612ea89b23f27ae8e934dca06c277f8e887963b12`. `channel=beta`, `build_variant=test`, agent window `0.3.36`-`0.3.37`, macOS `26.0`-`27.9`, floor held at 400. Hand-install on `macos26` returned exit 0 and updated the receipt, marker, runtime directory, launcher and paths.d activation surfaces. Native-versus-shim success and intentional-failure commands had identical stdout, stderr and exit behaviour. The required observation socket was nevertheless absent while the daemon and user agent were running, so `/private/etc/paths.d/00-brewmdm` was removed and a fresh login shell was verified back on native Homebrew. Per the first-host stop rule, `macos27` was not installed or touched. Follow-up BMA-0046.01 owns the socket bind failure. |
| 2026-08-26 | `0.3.38-wave69.1dc51a8` | 400 | **WAVE 69 RELEASE A — SUCCEEDED; FIRST-HOST ACTIVATION FAILED AND WAS DEACTIVATED.** Run 32913188713 from exact `main` SHA `1dc51a82ceea24c5574512e5d33b0763d2d9cb20` completed successfully. It signed, notarised and stapled `BrewMDM-0.3.38-wave69.1dc51a8-test.pkg`, sha256 `61df6ebdd90fa69ac7aebbeb3824c8727dfae18a09f5712b6ec8cea6370b925f`; `channel=beta`, `build_variant=test`, agent window `0.3.37`-`0.3.38`, macOS `26.0`-`27.9`, floor held at 400. Hand-install on `macos26` returned exit 0 and updated its receipt, marker, runtime directory, launcher, and paths.d activation surfaces. The repaired daemon restarted under a fresh PID, but `/private/var/db/brewmdm-runtime/command-observation.v1.sock` was still absent. The paths.d entry was removed and synced immediately; a fresh login shell resolved `/opt/homebrew/bin/brew` and reported Homebrew 6.0.17. Per the first-host stop rule, `macos27` was not installed or touched. |
| 2026-08-27 | `0.3.39-wave72.06d00f4` | 400 | **WAVE 72 RELEASE A ATTEMPT 1 — NO PACKAGE.** Run 33111185421 from exact `main` SHA `06d00f420a964ce795b8dacc6cd92bc4fe7566a1` passed its complete repository gate, then failed before signing with curl exit 7 because the signing runner could not connect to `openbao.saga-turtle.ts.net:443`. Signing-material installation, package build, notarisation and artifact upload were skipped. `channel=beta`, `build_variant=test`, agent window `0.3.38`-`0.3.39`, macOS `26.0`-`27.9`; floor remained 400 and was not delivered. |
| 2026-08-27 | `0.3.39-wave72.06d00f4` | 400 | **WAVE 72 RELEASE A ATTEMPT 2 — NO PACKAGE.** Unchanged retry run 33111852569 from the same exact `main` SHA again passed its complete repository gate, then failed before signing with the same curl exit 7 connection refusal to `openbao.saga-turtle.ts.net:443`. Signing-material installation, package build, notarisation and artifact upload were skipped. This consumed Wave 72's second and final authorised dispatch; Release B was not dispatched. The floor remained 400 and was not delivered. |
| 2026-08-27 | `0.3.39-wave73.cbad91e` | 400 | **WAVE 73 RELEASE A — SUCCEEDED; FIRST-HOST UNINSTALL FAILED AND THE CHAIN STOPPED.** Run 33123885044 from exact `main` SHA `cbad91e848ea5519c0299ff89d76af53a2af96d1` completed on runner `macmini-1-1787865654` (machine `macmini`). The full gate, OpenBao read, signing, notarisation, stapling, upload and cleanup passed. Artifact 9667760328 was 18,411,606 bytes; `BrewMDM-0.3.39-wave73.cbad91e-test.pkg` was 18,665,359 bytes with SHA-256 `f3b9bc4ec3bdce791b56e42b99e376fc747aa881cd496e1c2bdad5f0d1117882`. `channel=beta`, `build_variant=test`, agent window `0.3.38`-`0.3.39`, macOS `26.0`-`27.9`, floor held at 400. The package installed successfully on macos26 and upgraded its legacy v1 install state to descriptor-bound v2; the recorded volume UUID matched a no-follow descriptor readback. The first product uninstall then exited 70 at `service-account-removal`. It restored native Homebrew ownership and removed the service account, PATH activation and all four services, but left the package payload, v2 install state and service group. Per the first-host stop rule, no second uninstall, reinstall, re-enrolment or macos27 install followed; macos27 remains on 0.3.38. No written host release was issued. |
| 2026-08-28 | `0.3.40-wave74.23dbae6` | 400 | **WAVE 74 RELEASE B — SUCCEEDED; NOT RECORDED BY THE WAVE.** Run 33130081165 from exact `main` SHA `23dbae6a3bcf5b288e6ca317917f31e06ad87eda` on runner `mbp14-1-1787877130`. Signed, notarised and installed on macos26 as receipt `0.3.40-wave74.23dbae6-test` at 01:43:58 BST. **This row was added at root on 2026-08-28 because wave 74 never wrote it**, despite this file requiring a record of every dispatched value. The install and both uninstall attempts failed; the host was left half-uninstalled and preserved as the BMA-0056 reproduction. Floor held at 400. |
| 2026-08-28 | `0.3.41-wave75.3ae0129` | 400 | **WAVE 75 RELEASE 1 — SUCCEEDED; INSTALL FAILED BUT ITS ROLLBACK CLEARED THE PARTIAL ACCOUNT.** Run 33163507482 from `main` at `3ae0129842d7be4a842d869cc778f0c6c23816df`, carrying BMA-0056's `allowMissingRuntimeIdentity` repair. `channel=beta`, `build_variant=test`, window `0.3.38`-`0.3.41`, macOS `26.0`-`27.9`. Package sha256 `ee1f403a99533c1a5ffc487b3a0a8c0408f4358cac975900ab00928312730212`, verified end to end from artifact to host. Hand-install on macos26 reported `The upgrade failed`, logging `command=install stage=service-account-removal` — which is the ROLLBACK stage for a failed Homebrew ownership migration, not an account fault. The rollback itself succeeded and removed the partially-created account, which is what let the next release converge. Floor held at 400. |
| 2026-08-28 | `0.3.42-wave75.2cd4233` | 400 | **WAVE 75 RELEASE 2 — SUCCEEDED AND CONVERGED macos26.** Run 33165845944 from `main` at `2cd4233`, adding the installer failure diagnostics (error recorded on the failure line; rollbacks no longer swallow the originating error). Package sha256 `96a273be4cfe223373396daa67319d30d5d59675b61f52474a782aa7c349ae36`. Hand-install on macos26 returned **`The upgrade was successful`** with no failure line at all, ending the half-uninstalled state BMA-0056 preserved since wave 73: service user present, group present, four launchd services, state directory recreated, `/opt/homebrew` migrated to `brewmdm:brewmdm`, and `/etc/paths.d/00-brewmdm` active. Re-enrolled via claim `30850601` and the row is `active`. The observation socket did NOT appear and `containment-endpoint-log-loss` repeats every ~60s — BMA-0041 territory, not an install fault. Floor held at 400. |
| 2026-08-28 | `0.3.43-wave75.0b39f0a` | 400 | **WAVE 75 UNINSTALL-PROOF RELEASE — FAILED; NO PACKAGE.** Run 33169696175 from exact `main` SHA `0b39f0a5ca9605711b6688d5882e1f095d0e6173`. `channel=beta`, `build_variant=test`, agent window `0.3.38`-`0.3.43`, macOS `26.0`-`27.9`; floor held at 400. Dispatched only after Lane D captured macos26's continuous BMA-0041 reproduction and two signing slots were idle. Attempt 1 passed OpenBao preflight and the complete repository gate and signed every application binary, then `pkgbuild` failed before product-package creation with timestamp error -67882 (`A timestamp was expected but was not found`); notarisation and artifact upload did not run. The failed job was rerun under this same workflow dispatch and exact inputs; no second dispatch was created. Attempt 2 again passed OpenBao preflight and the complete repository gate. It signed the containment app, daemon app, GUI, user agent and install-lifecycle binary, then signing `brewmdm-command-observer` failed with `A timestamp was expected but was not found`; product-package creation, notarisation and artifact upload did not run. The one authorised dispatch is exhausted. No uninstall, second uninstall, reinstall or re-enrolment ran; macos26 remains recovered on 0.3.42 and macos27 remains untouched. |
| 2026-08-28 | `0.3.44-root.43fb4be` | 400 | **ROOT-THREAD RELEASE AFTER THE SIGNING REPAIR — SUCCEEDED.** Run 33188163193 from exact `main` SHA `43fb4be4610e6ab2883a8cb311c512f3bd641728`, the head that added the timestamp-signing retry (BMA-0068). `channel=beta`, `build_variant=test`, agent window `0.3.38`-`0.3.44`, macOS `26.0`-`27.9`; floor held at 400. Dispatched by the root thread under the standing test-release authorisation, to unblock BMA-0056, which had no package after wave 75's dispatch was destroyed by the defect this head repairs. Signing, `pkgbuild`, `productbuild` and notarisation all completed: notarytool `status: Accepted`, `The staple and validate action worked!`, `spctl` `accepted / source=Notarized Developer ID`. Artifact `BrewMDM-0.3.44-test.pkg` uploaded, package SHA256 `ef097101d81c2c4a31ef84a266d44c2488d9e6c820f94e2747e418e3791785f3`, matching the build's own `BrewMDM-0.3.44-test.pkg.sha256` sidecar and verified against the downloaded file on 2026-08-28. **CORRECTED: this row first recorded `c3ec84c7…`, which is NOT the package digest** — it is the `SHA256 digest of uploaded artifact` line that `upload-artifact` emits for the whole uploaded BUNDLE (the pkg plus its sha256, provenance and three endpoint-update manifests). Comparing a downloaded `.pkg` against it fails and reads like tampering. Take the package digest from the `.sha256` sidecar, never from the upload step's log line. **The retry branch did NOT fire** - the run log contains no `timestamp attempt` or `retrying in` line, so Apple answered all eleven calls first time. This run proves the wrapper does not break the signing path; it does not prove the retry works against a real Apple failure. **CORRECTED 2026-08-28 (later the same day): this WAS subsequently installed.** The root thread hand-installed 0.3.44-test on macos26, which converged first time; macos26 now reports receipt `uk.brewmdm.agent.test` version `0.3.44-test` with four launchd services. macos27 remains on 0.3.38. |
| 2026-08-28 | `0.3.45-wave77.e519499` | 400 | **ROOT-THREAD RELEASE CARRYING WAVE 77's AGENT FIXES — SUCCEEDED.** Run 33210498177 from exact `main` SHA `e519499f806c4f87ea9c4a6ff245db1d3dd4063a`, carrying BMA-0069 (a 404 from the effective-policy route maps to `noPolicyAssigned` and converges to an empty desired state) and BMA-0056 AC3 (60s bounded deletion read-back, transient lookup retry, failures and successes written to stderr/stdout). `channel=beta`, `build_variant=test`, agent window `0.3.38`-`0.3.45`, macOS `26.0`-`27.9`; floor held at 400. Dispatched by the root thread under the standing test-release authorisation, to unblock BMA-0069 AC4 and BMA-0056 AC3, both of which are parked solely on installed-runtime evidence. All three `brewmdm-signing` slots were idle at dispatch. Signing, `pkgbuild`, `productbuild` and notarisation all completed; the job concluded success on its first attempt. Package SHA256 `305ffeee8d555b4ed5e62232886c068dd55330bfb25817c2c36c1cb236f98882`, taken from the build's own `BrewMDM-0.3.45-wave77.e519499-test.pkg.sha256` sidecar and verified against the downloaded file with `shasum -a 256`; `spctl -a -t install` returned `accepted`, `source=Notarized Developer ID`, `Developer ID Installer: M7KNI Ltd (YU65KTP3N8)`. **NOT YET INSTALLED on any host** — see BMA-0069 for why the install must be planned rather than rushed: macos26 now carries an assigned policy, so installing there does NOT exercise the no-policy path AC4 asks about. |
| 2026-08-29 | `0.3.46-wave79.3cfc2b2` | 400 | **WAVE 79 RELEASE A — NO PACKAGE.** Run 33267653799 from exact `main` SHA `3cfc2b2263cf46fb2d41de498ce4a33dd32e24f4` failed at step 4 of `Sign and notarise package`, `Check out private protocol dependency`, with `git@github.com: Permission denied (publickey)` against `git@github.com:m7kni/brewmdm-protocol.git` after three retries. Every downstream step — agent-core checkout, the complete repository gate, both OpenBao reads, signing-material installation, build, sign, notarise, staple and artifact upload — reads `skipped`; only the `always()` cleanup ran. `gh api .../artifacts` returns `total_count: 0`, so **no package and no `.sha256` sidecar exist and the floor was neither delivered nor consumed — 400 remains available.** `channel=beta`, `build_variant=test`, agent window `0.3.38`-`0.3.46`, macOS `26.0`-`27.9`. Cause is BMA-0073, not the source under release: three read-only deploy keys were deleted from `brewmdm-protocol` and `brewmdm-agent-core` earlier the same day while the private halves stayed in the consumers' secrets. Do not re-dispatch until BMA-0073's acceptance holds — the failure is pre-gate and will repeat identically. |
| 2026-08-30 | `0.3.47-wave80.c3e8031` | 400 | **WAVE 80 RELEASE A — SUCCEEDED AND INSTALLED ON MACOS27.** Run 33284123707 from exact `main` SHA `c3e8031e3ad0c7813cc2089f22bb3f3bed9fa9f2` completed successfully in 9m38s. `channel=beta`, `build_variant=test`, agent window `0.3.38`-`0.3.47`, macOS `26.0`-`27.9`; floor held at 400. The production-key step correctly skipped. The signed, notarised and stapled `BrewMDM-0.3.47-wave80.c3e8031-test.pkg` has SHA-256 `bece5fe657d6213b96294a6490258d08edf16e27b2b29053170fd8c7cef6d907`, taken from its own `.sha256` sidecar and matched locally and on macos27; Gatekeeper accepted it as a notarised Developer ID package. Hand-install on macos27 succeeded. The required lifecycle proof then ran two consecutive uninstalls: both were loud and exited 70 at the convergent `service-account-removal/readbackFailed` stage, never at the permanent `endpoint-log-status-removal/metadata` wedge; the package receipt was absent after teardown. The first reinstall attempt hit the same convergent read-back failure after the group deletion committed. A plain lifecycle `install` then exited 0 and printed `BrewMDM install completed.`, and the package reinstall exited 0 and restored receipt `uk.brewmdm.agent.test` version `0.3.47-wave80.c3e8031-test`. macos26 was not installed and remains the populated-policy control. |
| 2026-08-30 | `0.3.48-wave81.7e625ac` | 400 | **WAVE 81 RELEASE A — NO PACKAGE.** Run 33317296581 from exact `main` SHA `da6464f46d2514a1d73eb47e80f5ab9e52012da7`. `channel=beta`, `build_variant=test`, agent window `0.3.38`-`0.3.48`, macOS `26.0`-`27.9`; floor held at 400. OpenBao reachability passed, then `Mint deploy-key preflight token` failed with `auth/gha/login returned HTTP 400`. The deploy-key registration check, every checkout, repository gate, signing-material read, package build, signing, notarisation, stapling and artifact upload were skipped. The run has zero artifacts, no package or `.sha256` sidecar exists, and the rollback floor was neither delivered nor consumed. The single authorised dispatch is exhausted; resume only after running `Scripts/onboard-release-deploy-key-preflight-broker.sh` with a fresh OpenBao administrator session and reading back the broker permission set, policy and JWT role. |
| 2026-08-31 | `0.3.49-wave83.7b8fd36` | 400 | **NO PACKAGE.** Run 33381065497. First dispatch after running `Scripts/onboard-release-deploy-key-preflight-broker.sh` with a fresh OpenBao admin session. `Mint deploy-key preflight token` failed `HTTP 403 permission denied`: the script wrote `capabilities = ["update"]` on the broker token path where every working consumer grants `["create", "read", "update"]`. Nothing signed or notarised; no Apple submission consumed; floor never delivered. |
| 2026-08-31 | `0.3.49-wave83.0c7449b` | 400 | **NO PACKAGE.** Run 33381555988, after the policy fix. `Mint deploy-key preflight token` failed `HTTP 400`: `Secret cannot be returned; token had one use left, so leased credentials were immediately revoked` — the role set `token_num_uses: 1`, which the mint request itself consumes. Nothing signed or notarised; floor never delivered. |
| 2026-08-31 | `0.3.49-wave83.2eff682` | 400 | **NO PACKAGE, but the preflight blocker is CLEARED.** Run 33381728187, after matching the role to the working `brewmdm-docs-sync-control-plane` shape (3 uses, 5m/10m). **`Mint deploy-key preflight token` SUCCEEDED** — the first time since wave 81. The next step, `Verify private dependency deploy-key registrations`, then failed `gh: command not found` (exit 127) on runner `mbp14-1-1788171470`: gh is installed at `/opt/homebrew/bin/gh` but no `/opt/brewmdm-ci/runner-*/.env` sets PATH. See BMA-0075. Nothing signed or notarised; floor never delivered. |
| 2026-08-31 | `0.3.49-wave83.2a4e3d3` | 400 | **NO PACKAGE.** Run 33383255112 on `mbp14-1-1788171470`. Preflight passed END TO END for the first time since wave 81 — mint, deploy-key verification, and checkouts of the repository and BOTH private dependencies. Failed at step 12, the complete repository gate, in 84s: `effective-policy-v2.json couldn't be opened`, suite `BrewMDMReportingTransportTests`. **Not the BMA-0074 hang** — an assertion, not a timeout. Cause: `BREWMDM_PROTOCOL_ROOT` was never set in this workflow, so the vector tests fell back to `.build/checkouts/protocol`, which the swift package mirror never materialises. `ci.yml` had set it at two call sites all along. Nothing signed; floor never delivered. |
| 2026-08-31 | `0.3.49-wave83.6b70dff` | 400 | **NO PACKAGE.** Run 33401366895 on `macmini-1-1788185890`, carrying the `BREWMDM_PROTOCOL_ROOT` fix. Regressed to step 4: `gh: command not found`. First evidence the signing pool is HETEROGENEOUS — the identical step had passed on mbp14. Nothing signed; floor never delivered. |
| 2026-08-31 | `0.3.49-wave83.d51037b` | 400 | **NO PACKAGE.** Run 33402281541 on `macmini-1-1788185907`, with PATH widened to both Homebrew prefixes. Still failed: `gh not resolvable on PATH; runner=macmini-1-1788185907`. **gh is at neither `/opt/homebrew/bin` nor `/usr/local/bin` on macmini-1**, so no PATH edit can fix it. See BMA-0075 for the three options. Nothing signed; floor never delivered. |
| 2026-09-01 | `0.3.49-wave83.ef5e8c3` | 400 | **SUCCEEDED — signed, notarised and stapled.** Run 33531769574, 30m06s. Artifact `brewmdm-macos-agent-test-ef5e8c3cb416d2ab3b5c0c2f570770c5723549b0`, 19,531,189 bytes. `channel=beta`, `build_variant=test`, agent window `0.3.38`–`0.3.49`, macOS `26.0`–`27.9`. Step 14, the production endpoint-update key, correctly SKIPPED for a test variant. Floor held at 400. **First successful package since wave 80.** Unblocked by installing `gh` on macmini: Homebrew was already present at `/opt/homebrew` but `gh` never was, and the host is Workbrew-managed so `/opt/workbrew/bin/brew` is the only working route — `/opt/homebrew/bin/brew` refuses with `conflicting Homebrew wrapper configuration`. This run also proves the `BREWMDM_PROTOCOL_ROOT` fix at `6b70dff`: step 12 passed where run 33383255112 failed on the missing vector. |
| 2026-09-02 | `0.3.49-wave85.375c946` | 400 | **WAVE 85 LANE B — SUCCEEDED, INSTALLED, AND PROVED CLEAN SOCKET SHUTDOWN ON MACOS27.** Exact-head CI run 33601683046 passed all eight jobs at source contract `375c946`. Restricted test-package run 33602911586 then completed successfully in 10m18s on `macmini-1-1788333154`; the full repository gate, OpenBao read, signing, notarisation, stapling, upload and cleanup passed, while the production-key step correctly skipped. Artifact `brewmdm-macos-agent-test-375c9460b2d0b90f2a8837f156a1087f34f15d9d` is 19,564,097 bytes. Package `BrewMDM-0.3.49-wave85.375c946-test.pkg` passed its own SHA-256 sidecar (`4bad3a5442def1b1fafd87d04eb72980ba3565082aef745e6e8a2460a59fe4d9`), Developer ID signature, Apple notarisation, Gatekeeper install assessment and staple validation locally; the digest matched on macos27 and the upgrade succeeded. Receipt became `0.3.49-wave85.375c946-test`. Two launchd stops each ended with no `lsof -U` row, no socket pathname and the service unloaded; the intervening start produced brewmdmd PID 56832 owning the socket, and final restoration produced PID 56986 owning it. Counts: one dispatch, one package upgrade, two daemon stops and two daemon starts. macos26 was untouched. |
| 2026-09-04 | `0.3.50-wave88.f35666a` | 400 | **WAVE 89 LANE A — SUCCEEDED, HAND-INSTALLED, AND PROVED AUTHENTICATED READER CAPABILITIES.** Run 33815528509 from exact `main` SHA `f35666aa5052c8db5fb3497d4fab827ce603a623` completed successfully; the complete repository gate, OpenBao read, signing, notarisation, stapling, artifact upload and cleanup all passed, while the production endpoint-update key correctly skipped for `build_variant=test`. Artifact `brewmdm-macos-agent-test-f35666aa5052c8db5fb3497d4fab827ce603a623` (19,615,843 bytes) contained `BrewMDM-0.3.50-wave88.f35666a-test.pkg`; its own `.sha256` sidecar and local/endpoint checks matched package SHA-256 `190483f8c275ba0bc69ca0ce6e5619e9eca7a3a7253031cba4f842e4a9b51f20`. Gatekeeper accepted the notarised Developer ID package. Hand-install proceeded on macos26 first: receipt became `0.3.50-wave88.f35666a-test`, fresh daemon/root-helper PIDs were 46854/46872, and fresh authenticated server sessions stored exactly `{upgrade-safety-reader/v1}`. Only then macos27 was upgraded: receipt became `0.3.50-wave88.f35666a-test`, fresh daemon/root-helper PIDs were 15276/15291, and fresh authenticated server sessions stored exactly `{upgrade-safety-reader/v1}`. The prior fresh sessions for both endpoints held `{}`. Floor held at 400. Counts: one pre-existing successful run, one artifact download, two hand-installs, two temporary endpoint package copies removed, and one local temporary artifact directory removed. No dispatch was made. |


**Never push to `macos-agent` while a release is running — 2026-08-23.** The
release job is `runs-on: brewmdm-signing`; CI's Swift jobs are `runs-on:
macos-pool`. Those are **not disjoint pools**. Every macOS runner carries all
four labels:

```
mbp14-1    labels=macos-mbp14,macos-pool,macos-host-mbp14,brewmdm-signing
mbp14-2    labels=macos-mbp14,macos-pool,macos-host-mbp14,brewmdm-signing
macmini-1  labels=macos-mbp14,macos-pool,macos-host-macmini,brewmdm-signing
```

`mbp14-1` and `mbp14-2` are two runners on the **same physical Mac**, so a
release and a CI build are scheduled onto one machine and then block on the
SwiftPM mutex — two concurrent `macos-agent` builds block silently with no
output. The release does not fail; it produces nothing for 90 minutes and is
then reported `cancelled`, which reads like someone cancelled it.

CI's `concurrency: ci-${{ github.ref }}` with `cancel-in-progress` protects CI
runs from each other. **Nothing protects a release from CI** — the release's
own group is `protected-package-build`, which only serialises releases against
other releases.

So: dispatch a release only when the macOS pool is idle, and land no commits on
`macos-agent` until it finishes. Check first:

```sh
gh api orgs/m7kni/actions/runners -q '.runners[]|select(.busy==true)|.name'
```

Values before 2026-08-19 were not recorded and are not recoverable. Both lab
endpoints held no floor record when 400 was dispatched, so 400 is the effective
floor for the lab fleet regardless of what preceded it.

Wave 95 installation follow-through (2026-09-06): the package above was hand-installed on macos26 at
16:32:07Z after the single stage rebuild and MDM reenrolment. Receipt
`uk.brewmdm.agent.test` reports `0.3.52-wave95.dd9cb4f-test`; fresh daemon/root-helper PIDs were
28467/28482. The collector subsequently reported both profile metadata and privacy grants.
The same signed package then installed through MDM twice, with the corrected-server attempt
finishing in native PackageKit at 17:40:24Z (guest log 10:40:24; receipt install-time 1788716424).
Its initial `Installing=true` inventory response remained acknowledged. Later native lists omitted
the UI bundle, so positive server verification remains unproven despite the successful installer.
A one-byte damaged copy was rejected by macOS with hash error 710 and reached `not-installed` after
three inventory checks. The archived UI app was restored after that negative result; the receipt
stayed unchanged. First-run UI reached “This Mac is already enrolled” using its existing binding.
macos27 retains its previous package. This was one release, with no production package dispatch.
