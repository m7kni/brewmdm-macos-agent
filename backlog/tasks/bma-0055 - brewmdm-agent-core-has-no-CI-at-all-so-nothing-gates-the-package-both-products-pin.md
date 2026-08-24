---
id: BMA-0055
title: >-
  brewmdm-agent-core has no CI at all, so nothing gates the package both
  products pin
status: To Do
assignee: []
created_date: '2026-08-24 11:00'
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
