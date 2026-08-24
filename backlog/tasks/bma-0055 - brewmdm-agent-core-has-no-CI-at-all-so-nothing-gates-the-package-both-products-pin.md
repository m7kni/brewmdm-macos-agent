---
id: BMA-0055
title: >-
  brewmdm-agent-core has no CI at all, so nothing gates the package both
  products pin
status: To Do
assignee: []
created_date: '2026-08-24 11:00'
updated_date: '2026-08-24 12:01'
labels:
  - ci
dependencies: []
priority: high
ordinal: 57000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
`m7kni/brewmdm-agent-core/.github/workflows/` contains exactly one file, `trigger-docs-sync.yml`. There is no build, no test and no policy job. Verified 2026-08-24: `gh run list` for the repository returns only documentation-sync runs, and the final wave 63 head `127000fe` exposes zero check runs, which is why wave 63 had to report agent-core CI as unproven rather than green.

This is the one repository in the three-deep pin chain with no gate on its own source. Both products consume it as an immutable tagged package - macos-agent and linux-agent each pin `v0.1.1` / `5918583c` - so a defect landed on agent-core `main` is invisible until someone cuts a tag and repins, at which point it surfaces inside a product's release path instead of in the package that caused it.

BMA-0031's wave 57 park note lists CI among the files the extraction was expected to create in the core repository. The extraction landed; the CI did not.

Wave 63 merged agent-core's Renovate onboarding PR (`127000fe`), so dependency PRs will now open against a repository that cannot check them. That makes the gap worse, not neutral: a green-looking Renovate PR there is green because nothing ran.

Scope note: agent-core is deliberately boardless and its work is tracked as `bma` here (Rob, 2026-08-21). Do not invent a task prefix for it.

The gate must build and test the package on both platforms the products need - Darwin and Linux - because the whole point of the core is that it is platform-neutral, and `docs/dependency-pinning.md` freezes the pin order that depends on it.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 brewmdm-agent-core builds and runs its tests in CI on every push to main and every pull request
- [ ] #2 The gate covers both Darwin and Linux, because the package exists to be platform-neutral and a Darwin-only gate would not have caught the class of defect BMP-0008 fixed
- [ ] #3 The protocol pin embedded in agent-core is asserted to equal the revision its manifest and resolution declare, so a silent pin drift fails the gate rather than reaching a product repin
- [ ] #4 A deliberate mutation of the pinned protocol revision fails the gate, proven by running it, not by inspection
- [ ] #5 The private-protocol checkout credential the core gate needs is no broader than the read-only access macos-agent CI already uses, and is referenced by path, never by value
- [ ] #6 A Renovate pull request against agent-core reports real check runs rather than appearing green because nothing executed
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
PRE-WAVE-64 BLOCKER FOUND 2026-08-24: this task cannot be done by a lane as it stands, because agent-core has no way to authenticate to its own dependency.

Verified live:
- `m7kni/brewmdm-agent-core` has ZERO Actions secrets, and its only deploy key is an INBOUND one, `brewmdm-macos-agent CI (read-only)`, which lets macos-agent read agent-core. Nothing lets agent-core read anything.
- `m7kni/brewmdm-protocol` carries three read-only deploy keys, one per consumer: `brewmdm-macos-agent-ci-readonly`, `brewmdm-control-plane-actions-readonly-2026-08-03`, `brewmdm-control-plane-ci-readonly-2026-08-04`. There is no agent-core key.
- macos-agent CI is the pattern to copy: `.github/workflows/ci.yml:89` checks out protocol with `ssh-key: ${{ secrets.BREWMDM_PROTOCOL_DEPLOY_KEY }}`.

So agent-core CI cannot build: its manifest pins `m7kni/brewmdm-protocol` at `1b8999df67e7`, protocol is private, and a workflow's default `GITHUB_TOKEN` cannot read another private repository.

WHAT IS NEEDED, and it is Rob-owned because it is a keypair: a fourth read-only deploy key on `m7kni/brewmdm-protocol` named for this consumer, with its private half stored as `BREWMDM_PROTOCOL_DEPLOY_KEY` in `m7kni/brewmdm-agent-core`. That is the same shape already provisioned twice, so it needs no new mechanism and no new design. Do NOT provision a PAT and do NOT widen an existing key's scope to cover a second repository.

Note for scoping: linux-agent also has zero secrets and its CI is green, which is not a counter-example — its gate runs dependency-policy and shell checks and never performs a private checkout. AC1 here requires a real build and test, which does.

Until the key exists a lane should park this rather than invent a credential path. Everything else in the task is unblocked.
<!-- SECTION:NOTES:END -->
