---
id: BMA-0073
title: >-
  Three CI read-only deploy keys were deleted on 2026-08-29, breaking every
  macos-agent and agent-core build
status: To Do
assignee: []
created_date: '2026-08-29 19:09'
labels: []
dependencies: []
ordinal: 80000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Root cause of wave 79's failed test-variant dispatch and of every red macos-agent run since 2026-08-29T13:22Z, diagnosed by the root thread on 2026-08-29.

The public halves of three read-only deploy keys were deleted from m7kni/brewmdm-protocol and m7kni/brewmdm-agent-core between 12:36Z and 13:22Z. The private halves are still present as repository secrets, so every checkout offers a key the target repository no longer knows and fails 'git@github.com: Permission denied (publickey)' after three retries.

Evidence. m7kni/brewmdm-protocol holds exactly ONE deploy key, brewmdm-control-plane-ci-2026-08-29, created 16:48:08Z - re-minted after the deletion by someone repairing control-plane only. m7kni/brewmdm-agent-core holds ZERO deploy keys. macos-agent still holds BREWMDM_PROTOCOL_DEPLOY_KEY (2026-08-02) and BREWMDM_AGENT_CORE_DEPLOY_KEY (2026-08-21); agent-core still holds BREWMDM_PROTOCOL_DEPLOY_KEY (2026-08-24). All three are orphaned.

Blast radius, confirmed by run inspection. Both consumers broke together: control-plane CI failed at 13:36Z, 14:06Z and 16:06Z with the identical publickey error and recovered at 16:43Z once its key was re-minted; macos-agent has failed continuously since and was last green at 33244270630 (4386791, 08:55Z). agent-core CI has not run since 2026-08-27 so its breakage is latent and undetected. The wave 79 authorised release dispatch 33267653799 (version 0.3.46-wave79.3cfc2b2, variant test, rollback_floor 400) failed at step 4 of 'Sign and notarise package'; every signing, notarisation and upload step is 'skipped' and the run produced zero artifacts, so no rollback_floor was consumed and no package or sidecar exists.

The workflow source is not implicated. The only change to macos-agent .github/workflows/ci.yml since the last green run is the BMA-0070 task-surface migration, which replaces extractions/setup-just and the actionlint download with runner-image assertions and touches no ssh-key or checkout input.

The fix is to mint three fresh ed25519 keypairs, register the public halves read-only, and store the private halves as the existing secret names. It requires GitHub credential-write authority the unattended lane does not have and the root thread's auto-mode classifier denied.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 Read-only deploy keys exist on m7kni/brewmdm-protocol for both macos-agent and agent-core, and on m7kni/brewmdm-agent-core for macos-agent, each with read_only=true confirmed by API readback
- [ ] #2 BREWMDM_PROTOCOL_DEPLOY_KEY and BREWMDM_AGENT_CORE_DEPLOY_KEY on macos-agent, and BREWMDM_PROTOCOL_DEPLOY_KEY on agent-core, hold the matching private halves and no private key material was written to a repository, a note, a transcript or a durable path
- [ ] #3 An exact-head macos-agent CI run on main is green in every job, and an exact-head agent-core CI run on main is green
- [ ] #4 The deletion mechanism is identified, or it is recorded that it could not be - the org audit log is Enterprise-only and returned 404 on 2026-08-29 - and a check exists that would surface the same orphaning before a release dispatch consumes a rollback_floor
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 just check
- [ ] #2 just --fmt --check
<!-- DOD:END -->
