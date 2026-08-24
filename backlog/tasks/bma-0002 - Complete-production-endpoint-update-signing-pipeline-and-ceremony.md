---
id: BMA-0002
title: Complete production endpoint-update signing pipeline and ceremony
status: Parked
assignee: []
created_date: '2026-08-14 15:44'
updated_date: '2026-08-24 16:50'
labels:
  - release-pipeline
  - signing
dependencies: []
references:
  - docs/history/issues/0038.md
ordinal: 2000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
## What this is

The macOS-agent release pipeline (`release-package.yml`) can build and sign `test`-variant packages but has no way to produce a **production** build. This is not a design flaw in the test/production separation — that separation is real and already enforced independently in three places (control-plane's `ConcurrentManifestVerifier`/`CreateRelease`, the agent's compile-time module separation via `#if BREWMDM_BUILD_VARIANT_TEST`, and distinct per-variant installer identifiers from #29) — it is a **producer-side gap**: nowhere to put a production trust root, and no production signing key.

## Correction: the original body was wrong

It claimed test and production variants "cannot coexist" and that promoting the active root would break the runtime separation. That's wrong — concurrent variants are already built and hold; the actual problem is narrower: `endpoint-update-trust-roots.v1.json` has exactly **one `active` slot per family** (`projectRelease`, `rollback`), and the release workflow asserts that slot's `eligibility` equals the build variant — so a production dispatch fails, and the only way to make it pass would replace the active root and break every test build. Also worth noting: `BrewMDMAgentBuildVariant.rootEligibility` (`Sources/BrewMDMBuild/BrewMDMAgentBuild.swift:5-10`) is declared and referenced nowhere — it looks like the separation mechanism and is not; wire it into an assertion or delete it so nobody mistakes it for load-bearing.

## Both blockers are now cleared (as of 2026-08-10)

- **Blocker 1 (root list)** — landed across all three repos: protocol `517521d` makes `active` a list with at-most-one-per-`eligibility`, enforced by the generator (`duplicate active endpoint update <role> trust root eligibility`); macos-agent `e764f85` selects the active root by build variant, asserting exactly one match in both `Packaging/generate-endpoint-update-manifest.swift` and `release-package.yml`; control-plane `a2ba1ca` is a pin bump only (its verifier dispatch was already variant-correct). **One assumption in the original body was WRONG**: it claimed no ID-resolving consumer would need to change. TypeScript was the exception — `typescript/src/endpoint-update.ts` spread `overlap` but treated `active` as a scalar, so the whole list nested into one element and every signature check failed; seven tests caught it and it's fixed. Go and Swift genuinely were unaffected.
- **Blocker 2 (signing key)** — landed at `317609d`: the production project-release private key lives at its own OpenBao path `secret/brewmdm/macos-agent-production` (key `brewmdm_endpoint_update_release_private_key_production_base64`), a new policy `gha-brewmdm-macos-agent-production` and role `brewmdm-macos-agent-production` (same binding as the test role, different policy), separate from the test path so a test build never mints a token that can reach the production key. Selection fails closed under `set -u` if a build reads the wrong path. The production project-release keypair (P-256) was generated offline; its public half is `BAWbkcugAlyyA1CJvIJFSKyq6YGaTv690Q8Df3xLJwCZIf31bZX8APOrVKP6Y02bt0ttY4yKppYTK6ncA_eHhlI` and is already landed in the trust-roots file as `brewmdm-project-release-production-2026-08-v1`.

## Decision: rollback key custody changed (Rob, 2026-08-10)

The standing constraint used to be *the rollback private key must never enter the vault*. Rob changed it to: **stored in OpenBao, with CI structurally unable to reach it.** The property that actually mattered — no automated rollback-signing path — is preserved by making the path unreachable from every CI role rather than by keeping the key out of the vault. Both rollback private keys now live at `secret/brewmdm/rollback-custody` (deliberately not `macos-agent*`-named so no CI path is one typo away), and no policy grants any capability on it (verified by reading every policy). **Anywhere the old "never in OpenBao" wording survives — prompts, docs, other issues — it is now wrong; say "in the vault, unreachable from CI" instead.**

Roots now present: project-release has the existing test-only active plus the new production entry above. Rollback needed a **new** test-only active (`brewmdm-rollback-test-2026-08-v2`) too, because no rollback private key existed anywhere before this — the old test rollback active moved to `overlap` (still verifies, nothing dropped) and production got `brewmdm-rollback-production-2026-08-v1`.

## What's left

The ceremony is entirely Rob's, on Rob's machine — no agent generates, reads, transports or holds a production private key. Per this repo's standing constraint, production endpoint-update keypairs are Rob-owned and not to be attempted by an agent. What an agent CAN still do: prove the `test` dispatch still succeeds now that a production root exists (the regression this issue exists to prevent), and wire or delete `BrewMDMAgentBuildVariant.rootEligibility`.

Migrated from GitHub issue #38; full original at docs/history/issues/0038.md.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 A `test` dispatch still succeeds after a production root exists — the regression this issue exists to prevent.
- [x] #2 `BrewMDMAgentBuildVariant.rootEligibility` either wired into an assertion or deleted.
- [ ] #3 Ceremony performed by Rob; public keys landed; production release key in OpenBao; rollback private key in its dedicated OpenBao custody path and demonstrably unreachable from every CI role.
- [ ] #4 Wave 6 row ticked on the parent tracker.
<!-- AC:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Wave 64 premise recheck only; no ceremony was run. Test release run 32670682163 succeeded after the production roots existed, but BrewMDMAgentBuildVariant.rootEligibility remains referenced only by its own tests and is not wired into the production assertion. Rob-owned ceremony execution and current custody proof remain the precise resume boundary.

Wave 65 fallback landed the non-ceremony portion. Removed the dead BrewMDMAgentBuildVariant.rootEligibility accessor from brewmdm-agent-core and removed its two accessor-only tests; no replacement test was added because this is a trivial dead accessor deletion. The first local gate failed only because the ignored SwiftPM mirror targeted nonexistent file:///protocol. With a temporary mirror targeting the real immutable protocol checkout, the full package gate passed: policy mutation checks, Linux-neutral builds, 25 inventory tests, 4 build tests, and release build. SwiftPM-generated Package.resolved identity/originHash drift was restored before commit; the frozen protocol pin remained 1b8999df67e7f45f3a2b829b042a6509a9a9949d. CodeRabbit used the m7kni plan and returned zero findings. The additive final agent-core head is 75664d64839f75bea6a1b7b4bc391231fd35f7e9; exact-head CI run 32752572617 completed success across workflow lint, policy, Darwin, Linux, and aggregate gates. AC2 is complete. The task remains Parked because AC1/AC3/AC4 require Rob-owned ceremony/current custody evidence; no production private key was generated, read, transported, or held and no release was dispatched.
<!-- SECTION:NOTES:END -->
