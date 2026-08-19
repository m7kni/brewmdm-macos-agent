# Endpoint update release windows

What the `release-package.yml` compatibility inputs mean, and why the obvious
value for the agent-version floor was wrong until 2026-08-10.

## The version shape

Every BrewMDM agent version is a semver **prerelease**: `X.Y.Z-waveN.<sha>`, for
example `0.3.15-wave7.83b8174`. That string is the package's
`CFBundleShortVersionString`, it is what the daemon reports as `agentVersion`,
and it is what `EndpointUpdateStager.matchesTarget` range-checks against a
manifest's compatibility window. No BrewMDM build has ever been a plain `X.Y.Z`.

The packaged release version is a different string: `X.Y.Z-waveN.<sha>-<variant>`,
for example `0.3.16-wave8.94c4fb7-test`. That one identifies the artifact and the
installed receipt. It is **not** what the compatibility window is compared
against.

## Why a plain floor excludes everything

The comparator implements full semver precedence
(`Sources/BrewMDMEndpointUpdate/EndpointUpdateTestRootVerifier.swift`), including
the rule that a prerelease sorts **below** the release it belongs to:

```
0.3.15-wave7.83b8174  <  0.3.15
```

So `minimumAgentVersion = 0.3.15` puts the floor above every build made for
0.3.15, and the window matches nothing. Release `b79f3e8a` shipped that way: the
endpoint resolved the manifest on every 300-second poll, rejected it in
`matchesTarget`, never requested the package, and — because the poll loop
swallows failures without a diagnostic (#39) — said nothing for two hours.

`X.Y.Z-0` is the prerelease-inclusive form. A numeric prerelease identifier sorts
below a text one, so `0.3.15-0` is below every `0.3.15-waveN.<sha>` and below
`0.3.15` itself.

## What the inputs mean now

`Scripts/normalize-endpoint-update-window.sh` runs before the gate, the build and
the notarisation, and decides the effective window.

| Input | Written as | Effective meaning |
| --- | --- | --- |
| `minimum_agent_version` | `X.Y.Z` | normalised to `X.Y.Z-0`: that version and every build made for it |
| `minimum_agent_version` | `X.Y.Z-<pre>` | taken literally, for a floor part-way through a version |
| `maximum_agent_version` | `X.Y.Z` | `X.Y.Z` and every `X.Y.Z-waveN.<sha>` — **not** normalised |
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

Shipping `0.3.17-wave8.<sha>` to a fleet running `0.3.15-wave7.83b8174`:

```
version=0.3.17-wave8.<sha>
minimum_agent_version=0.3.15      # effective 0.3.15-0
maximum_agent_version=0.3.17      # admits 0.3.17-wave8.<sha>
minimum_macos_version=26.0
maximum_macos_version=27.9
```

## The rollback floor has no other durable home

`rollback_floor` is a monotonic `UInt64` that the signer writes into the manifest
and the endpoint persists as `endpoint-update-rollback-floor-v1` in
`/var/db/brewmdm`. `EndpointUpdateStores` accepts any value into an empty store
and refuses anything below the stored one thereafter, so the floor is only ever
meaningful relative to what an endpoint has already seen.

That makes it the one release input with no source of truth in this repository,
and on 2026-08-19 a sweep of both boards, both consumers and every doc found **no
record of any value ever dispatched**. Its only home was per-endpoint state, and
re-enrolment deletes that — so the programme-wide counter was reconstructible
from nothing.

**Record every dispatched value here.** A release that raises the floor and
leaves no note makes the next one a guess.

| Date | Version | `rollback_floor` | Outcome |
| --- | --- | --- | --- |
| 2026-08-19 | `0.3.32-wave47.d734713` | 400 | **no package** — both dispatches failed at codesign on a gfmbp VM runner, see BMA-0039 |
| 2026-08-19 | `0.3.32-wave47.dfe996d` | 400 | dispatched on `macos-host-mbp14` after the runner pin |
| 2026-08-19 | `0.3.33-wave49.838568f` | 400 | BMA-0040 v4 keyed-binding ceremony. `channel=beta`, `build_variant=test`, window `0.3.32`-`0.3.33`, macOS `26.0`-`27.9`. Run 32307304174 from `main` at `838568f`, notarised and stapled. Hand-installed on both lab endpoints; both re-enrolled onto keyed v4 bindings. Floor deliberately held at 400: a raise buys nothing here and re-enrolment deletes the per-endpoint store anyway. |

Values before 2026-08-19 were not recorded and are not recoverable. Both lab
endpoints held no floor record when 400 was dispatched, so 400 is the effective
floor for the lab fleet regardless of what preceded it.
