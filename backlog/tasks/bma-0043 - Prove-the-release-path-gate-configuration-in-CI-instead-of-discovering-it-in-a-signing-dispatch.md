---
id: BMA-0043
title: >-
  Prove the release-path gate configuration in CI instead of discovering it in a
  signing dispatch
status: In Progress
assignee: []
created_date: '2026-08-23 18:05'
updated_date: '2026-08-23 21:38'
labels: []
dependencies: []
priority: high
ordinal: 45000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
The release workflow exercises the gate under a configuration CI never uses, so a whole class of defect is invisible to a green CI and only surfaces when a real signing dispatch burns.

## The divergence, stated exactly

`release-package.yml` runs `swift package config set-mirror` for BOTH private dependencies, mapping them to revision-named local mirrors under `.private-dependencies/`. SwiftPM then:

- derives package **identity** from the mirror URL's last path component, rewriting the root `Package.resolved` pins to `protocol-<40hex>` and `agent-core-<40hex>`; and
- writes **checkout directories** as `<stem>-<revision>` rather than the plain package name.

`ci.yml` configures no mirrors for the packaging job and passes `BREWMDM_AGENT_CORE_ROOT` explicitly (`ci.yml:277`). `release-package.yml` passes it zero times and reaches the same script through `Scripts/check.sh`.

So CI proves the gate works against plain identities, plain directories and an explicit override. The release runs it against rewritten identities, revision-qualified directories and no override. **Nothing proves the second shape until a signing runner is already held.**

## Evidence — three consecutive release failures, all release-path-only, all with CI green

| Run | Outcome | Defect |
|---|---|---|
| `32647213752` | 90 min, reported `cancelled` | `swift test` hung 5310s; no step-level timeout, so a hang was indistinguishable from a human cancel |
| `32653587280` | `failure` at 5m46s | `test-package-skeleton.sh` asserted the protocol revision against a second resolution of the same path -- a tautology whose message promised a check against `Package.resolved`. Fixed in `cf584c7` |
| `32655446203` | `failure` | the agent-core checkout was located by a hardcoded `.build/checkouts/brewmdm-agent-core` and its pin matched by exact identity; neither holds under a mirror |

Two of those were live defects that had been present and undetected. The third was a diagnosis failure that hid the first two.

## Scope

This task owns the DIVERGENCE, not the individual bugs -- those are fixed. The question it must answer: what makes the release-path configuration provable without dispatching a release?

Candidate directions, none frozen:

1. A CI job that runs the packaging gate under the SAME mirror configuration the release uses, with no `BREWMDM_AGENT_CORE_ROOT` override. This is the direct answer and probably the cheapest.
2. An assertion that the release workflow supplies no environment the gate depends on, so a future gate script cannot quietly acquire a release-only requirement.
3. An inventory check that every path or identity a gate script derives has a fixture covering both the plain and the mirror-rewritten spelling.

## Do not

- Do not fix this by adding environment variables to `release-package.yml` to match `ci.yml`. That patches one caller and rebuilds the asymmetry. `AGENTS.md` now carries this as a standing instruction. The tempting inline form also breaks `Scripts/check-release-workflow-policy.sh:174`, which pins the `run: Scripts/check.sh` line.
- Do not weaken `Scripts/check-package-policy.sh`. Its literal `protocol` identity assertion on the COMMITTED lockfile is deliberate and must stay: a committed lockfile carrying a mirrored identity is pollution, and that checker is what catches it. Only the resolvers tolerate the rewritten form, and only because they read a lockfile a mirrored resolution has legitimately rewritten.

## Already landed, do not redo

`cf584c7` introduced `Scripts/protocol-pinned-revision.sh` as the single pin reader with anchored identity matching. A follow-up generalised it to both dependencies and added `Scripts/resolve-agent-core-root.sh`. `release-package.yml` gained a 30-minute step bound on the gate so a hang fails honestly instead of consuming the job budget.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 A CI job proves the packaging gate under the release's exact mirror configuration -- both dependencies mirrored to revision-named paths, no BREWMDM_AGENT_CORE_ROOT and no BREWMDM_PROTOCOL_ROOT override -- and it fails if the gate regresses to assuming a plain checkout name or a plain pin identity
- [ ] #2 The proof is a real run of the gate against that configuration, not a fixture asserting the configuration exists
- [ ] #3 A release-path defect of this class introduced deliberately as a mutation is rejected by CI before any signing runner is held, demonstrated rather than asserted
- [ ] #4 No environment variable is added to release-package.yml to make a gate script pass
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Wave 62: reproduce the release mirror topology inside CI, add a mutation proof that CI rejects a plain-name/plain-identity regression before signing, and preserve the release workflow with no root overrides.
<!-- SECTION:PLAN:END -->
