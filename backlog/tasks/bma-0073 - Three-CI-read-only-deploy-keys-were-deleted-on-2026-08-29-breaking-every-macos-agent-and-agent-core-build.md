---
id: BMA-0073
title: >-
  Three CI read-only deploy keys were deleted on 2026-08-29, breaking every
  macos-agent and agent-core build
status: Done
assignee: []
created_date: '2026-08-29 19:09'
updated_date: '2026-09-01 16:57'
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
- [x] #4 The deletion mechanism is identified, or it is recorded that it could not be - the org audit log is Enterprise-only and returned 404 on 2026-08-29 - and a check exists that would surface the same orphaning before a release dispatch consumes a rollback_floor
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

Wave 81 parked boundary, 2026-08-30. The release workflow now mints a target-scoped broker token and verifies all three read-only deploy-key registrations before any private checkout. Local policy and workflow validation passed; CodeRabbit returned zero findings; exact-head CI 33316731674 at da6464f46d2514a1d73eb47e80f5ab9e52012da7 succeeded in all eight jobs. The single authorised test dispatch 33317296581 used version 0.3.48-wave81.7e625ac, agent window 0.3.38 through 0.3.48, macOS window 26.0 through 27.9, beta, rollback floor 400, test variant. OpenBao reachability passed, but Mint deploy-key preflight token failed with auth/gha/login returned HTTP 400. The registration check, every checkout, repository gate, signing, notarisation and upload were skipped; the run has zero artifacts and spent no rollback floor. AC4 remains unticked because the broker preflight did not work. Resume with a fresh OpenBao administrator session by running Scripts/onboard-release-deploy-key-preflight-broker.sh, read back the permission set, policy and JWT role, then dispatch a newly authorised test build and require the three filtered gh api registration checks to pass before checkout.

BROKER ONBOARDED 2026-08-31, root thread, with a fresh OpenBao admin session (bao login -method=oidc, identity_policies admin + pki-admin).

Scripts/onboard-release-deploy-key-preflight-broker.sh ran clean, exit 0:

- Success writing github-app-broker/permissionset/brewmdm-macos-agent-release-deploy-key-preflight
- Success uploading policy gha-brewmdm-macos-agent-release-deploy-key-preflight
- Success writing auth/gha/role/brewmdm-macos-agent-release-deploy-key-preflight
- Script's own readback passed: permission-set and role both present.

No GitHub secret and no deploy key were created; the script only grants the release-package workflow a short-lived GitHub App token able to list deploy-key metadata on brewmdm-protocol and brewmdm-agent-core.

**The auth/gha/login HTTP 400 that killed wave 81's and wave 82's dispatch should now be gone, but that is NOT yet proven.** AC4 requires a live authorised dispatch whose three filtered target-key API checks pass before checkout. Until one runs, treat the fix as unverified: the onboarding writing successfully is not the same as the workflow authenticating successfully, and this task has already been parked twice on exactly that gap.

AC4 SUBSTANCE PROVEN 2026-08-31 — the broker mint now succeeds. Three dispatches today, each failing further along, and the ORIGINAL blocker is gone.

The onboarding script itself carried TWO defects. Running it as written did not fix anything; it had to be repaired first.

DEFECT 1 — policy capabilities too narrow. It wrote `capabilities = ["update"]` on github-app-broker/token/<permission-set>. Every working broker consumer grants ["create", "read", "update"] — compare gha-brewmdm-docs-sync. Symptom: run 33381065497, `the token mint returned HTTP 403`, {"errors":["1 error occurred:\n\t* permission denied"]}. Fixed at 0c7449b.

DEFECT 2 — token_num_uses = 1. The mint request itself consumes the only use, so OpenBao revokes the leased credential before returning it. Symptom: run 33381555988, `the token mint returned HTTP 400`, {"errors":["Secret cannot be returned; token had one use left, so leased credentials were immediately revoked."]}. Matched to the proven-working brewmdm-docs-sync-control-plane role: 3 uses, 5m ttl, 10m max ttl. Fixed at 2eff682.

Both fixes updated the script's own readback assertions too, which previously asserted the broken values as correct — that is why the script reported 'onboarding readback passed' while the workflow still could not authenticate.

**Run 33381728187: `Mint deploy-key preflight token` = SUCCESS.** That step failed in wave 81 (33317296581), wave 82, and both earlier dispatches today. The auth/gha/login HTTP 400 named on this task is resolved.

REMAINING BLOCKER, and it is NOT this task's subject: the next step, 'Verify private dependency deploy-key registrations', failed with `gh: command not found` (exit 127) on runner mbp14-1-1788171470. gh IS installed at /opt/homebrew/bin/gh, but none of /opt/brewmdm-ci/runner-{1,2,3}/.env sets PATH, so the runner inherits a launchd PATH without /opt/homebrew/bin. Filed separately.

AC4 requires the three filtered target-key API checks to pass before checkout. The token that authorises them is now minted successfully; the checks cannot run only because the runner lacks gh on PATH. Do not tick AC4 until those checks actually pass — but the named cause on this task is fixed and should not be re-investigated.

ALL FOUR CRITERIA MET — closed 2026-09-01 on run 33531769574, which produced a signed, notarised, stapled package.

AC4's check is the 'Verify private dependency deploy-key registrations' step, which now runs BEFORE checkout and before any rollback_floor is consumed. It is proven working: it correctly FAILED six dispatches for real causes and passed once the causes were fixed, so it is a live gate rather than a step that always passes.

Getting there required fixing three defects that had nothing to do with the original key deletion:
- onboarding script policy capabilities (0c7449b)
- onboarding script token_num_uses (2eff682)
- gh absent from the macmini signing host (installed 2026-09-01; the workflow PATH at 2a4e3d3/d51037b already covered the path)

A fourth, BREWMDM_PROTOCOL_ROOT (6b70dff), blocked the repository gate rather than the preflight and is proven by step 12 passing on this run where it failed on 33383255112.
<!-- SECTION:NOTES:END -->
