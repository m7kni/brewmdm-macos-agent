---
id: BMA-0073
title: >-
  Three CI read-only deploy keys were deleted on 2026-08-29, breaking every
  macos-agent and agent-core build
status: In Progress
assignee: []
created_date: '2026-08-29 19:09'
updated_date: '2026-08-29 21:33'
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
- [x] #1 Read-only deploy keys exist on m7kni/brewmdm-protocol for both macos-agent and agent-core, and on m7kni/brewmdm-agent-core for macos-agent, each with read_only=true confirmed by API readback
- [x] #2 BREWMDM_PROTOCOL_DEPLOY_KEY and BREWMDM_AGENT_CORE_DEPLOY_KEY on macos-agent, and BREWMDM_PROTOCOL_DEPLOY_KEY on agent-core, hold the matching private halves and no private key material was written to a repository, a note, a transcript or a durable path
- [x] #3 An exact-head macos-agent CI run on main is green in every job, and an exact-head agent-core CI run on main is green
- [ ] #4 The deletion mechanism is identified, or it is recorded that it could not be - the org audit log is Enterprise-only and returned 404 on 2026-08-29 - and a check exists that would surface the same orphaning before a release dispatch consumes a rollback_floor
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 just check
- [ ] #2 just --fmt --check
<!-- DOD:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
RESTORED 2026-08-29T19:20Z by Rob, running the root thread script. Three fresh ed25519 keypairs were minted, the public halves registered read_only=true and the private halves written to the existing secret names; the private keys existed only in a mktemp directory removed on exit and were never printed, committed or pasted.

Readback confirms m7kni/brewmdm-protocol now carries three read-only deploy keys - one each for control-plane, macos-agent and agent-core - and m7kni/brewmdm-agent-core carries one for macos-agent. That is the full set the workflows reference.

Cosmetic only: the script derived each title from the consumer repo name that already begins with brewmdm-, so two titles read brewmdm-brewmdm-macos-agent-ci-2026-08-29 and brewmdm-brewmdm-agent-core-ci-2026-08-29. Deploy key titles are labels with no functional role and the API has no rename, so fixing them would mean delete-and-recreate. Left as is deliberately; do not churn the keys for it.

AC4 remains open and is the real remaining work: the org audit log is Enterprise-only and returned 404, so the deletion mechanism could not be recovered after the fact. What is needed is a check that surfaces the same orphaning BEFORE a release dispatch spends a rollback_floor - the failure mode is that a consumer secret proves nothing, because the half that gets deleted is the half you cannot list from the consumer side.

PROVEN GREEN 2026-08-29T19:40Z. macos-agent CI run 33270555173 at head 7da60e1 rerun to conclusion success with all eight jobs green: Packaging checks, Swift tests (production), Swift tests (test), Linux-neutral Swift build, Installer uninstall check, Policy checks, Workflow lint, Installer service-bootstrap check. agent-core CI run 33097453133 at head eebbd1b rerun to conclusion success with all five jobs green: Package policy checks, Darwin Swift gate, Linux Swift gate, Workflow lint, All platform gates. The four macos-agent jobs that carry a private-dependency checkout are exactly the four that had been failing publickey, so this is a direct proof of the restored keys and not a coincidence of scheduling.

Two side findings from the same runs. The Policy checks job now passes, so the separate check-ci-policy.test.sh failure seen once at c96d594 in run 33265163237 was transient or was fixed by a later commit - it is NOT a second live defect. And agent-core CI is push-triggered only, so it had been broken and unnoticed from 2026-08-27 until this rerun; that latency is the reason AC4 asks for a preflight check rather than trusting CI to notice.

AC1, AC2 and AC3 are satisfied. AC4 is the remaining work.

Wave 80 AC4 implementation boundary. A source-only preflight using github.token was built and its policy tests passed, but it was not landed because the consumer repository token cannot enumerate deploy keys on sibling private target repositories. The required target-side checks need a short-lived GitHub App installation token carrying Administration read on brewmdm-protocol and brewmdm-agent-core. No matching OpenBao broker permission set, ACL policy, or repository-bound JWT role exists, and the current OpenBao session cannot provision one. The unworkable github.token patch was removed. Resume by provisioning and read-back-verifying that narrowly scoped broker consumer for main/self-hosted release-package.yml, then use broker-token before the first private checkout and prove all three read-only consumer pairings through filtered gh api metadata without logging key material. Until that external authority exists, AC4 remains open; AC1-AC3 stay proven.
<!-- SECTION:NOTES:END -->
