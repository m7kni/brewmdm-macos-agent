---
id: BMA-0065
title: Accept pre-authorised enrolment
status: Parked
assignee:
  - '@codex'
created_date: '2026-08-24 18:49'
updated_date: '2026-09-22 22:08'
labels:
  - enrollment
  - security
milestone: m-3
dependencies: []
references:
  - >-
    https://github.com/m7kni/brewmdm-control-plane/blob/505c6048ff0da254f84c8758142fef4a8f8b0f04/docs/design/pre-authorised-enrolment-trust-boundary.md
priority: high
type: feature
ordinal: 67000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Endpoint half of the control-plane task 'Pre-authorised enrolment for zero-touch deployment' (BMC-0117). When a device is provisioned with a valid pre-authorisation (delivered at install time through the deployment tooling), the agent enrols without the interactive locator-code relay: it presents the authorisation during the claim flow, proceeds on acceptance, and falls back to the interactive flow loudly if the authorisation is refused (expired, exhausted, revoked). The companion app reflects the non-interactive path honestly - the user sees that the device enrolled under an organisational authorisation. Work against the frozen seam from the paired task; the security review there governs this half too. No authorisation material may persist on the endpoint after use, and it must never appear in logs.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 A device with a valid pre-authorisation enrols with no human interaction, proven on a lab endpoint.
- [ ] #2 Refused authorisations fall back to the interactive flow with a clear generic user-visible explanation and no refusal cause disclosure.
- [ ] #3 Authorisation material is gone from the endpoint after use and absent from product logs, diagnostics, command lines, environment, preferences, receipts and durable retry state, verified across relevant restart and failure paths.
- [ ] #4 The companion app states that the device enrolled under an organisational authorisation using public approval provenance only, never authorisation material or a secret-derived value.
- [x] #5 The implemented claim path preserves the frozen reservation-replay result, durable exact proof-request fingerprint, secret-safe bodyDigest projection, descriptor-safe deployment-tool to installer to daemon handoff, and replay-stable terminal placement-unavailable disposition.
- [x] #6 A fresh independent adversarial SECURITY ALLOW validates the exact repaired packet before any protocol cut, source implementation, release or deployment.
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [x] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Wave 78 design-repair only.

1. Treat /Users/rob/repos/brewmdm/brewmdm-control-plane/docs/design/pre-authorised-enrolment-trust-boundary.md as the frozen review packet and preserve the Wave 69/Wave 70 BLOCK history.
2. Keep the task Parked: no schema, generated binding, database, control-plane route, endpoint source, release, deployment, credential or host action is authorised.
3. Before any implementation cut, obtain a fresh independent adversarial SECURITY ALLOW against the exact packet, including capability theft, reservation and proof replay, concurrent consumption, revocation/expiry races, audit atomicity, scope and placement authority, oracle resistance, endpoint residue and unchanged device-key/final proof authority.
4. Only after that ALLOW, execute the paired BMP-0021 protocol cut and separately authorised control-plane and endpoint implementation; all live enrolment and residue proof remains future evidence.

Wave 78 review correction: implementation-plan item 1 is superseded. The only authorised review-packet locator is https://github.com/m7kni/brewmdm-control-plane/blob/505c6048ff0da254f84c8758142fef4a8f8b0f04/docs/design/pre-authorised-enrolment-trust-boundary.md. Do not use a machine-local or checkout-relative path.

1. Reuse the landed custody, prepare-signing, and response-trust code to orchestrate the frozen prepare, reconcile, and claim flow.

2. Prove generic interactive fallback, material removal, public-only companion provenance, and the frozen AC5 invariants.

3. After root supplies the stage epoch, package its public key as a test-only trust pin, run the gate and CodeRabbit, and return the exact candidate.

Wave134 E2e attempt 2/4 applies the preserved helper/XPC patch, extends the existing EnrollmentTransport state machine for pre-authorised initiation and exact replay, packages epoch 1 only in the test variant, and returns exact bytes for RE2e and SE2e.

Wave136: perform evidence-only exact-candidate reconciliation first. If already conforming, verify and review without a new implementation attempt. Otherwise root records the conditional 5/5 extension rationale before one bounded endpoint repair, followed by full gate, CodeRabbit, RE cycle 2 and SE cycle 2; only then reassess the single authorised test release and snapshot-backed macos26 live proof.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Wave 69 Lane K owns only the reviewed design slice. No endpoint implementation, protocol cut, generated binding, pin, release, or installed-host mutation is authorised in this lane.

Wave 69 design draft is brewmdm-control-plane/docs/design/pre-authorised-enrolment-trust-boundary.md; exact Wave 70 schema/generated work is BMP-0021. Endpoint custody is one-request volatile state with explicit interactive fallback and no secret-bearing logs or durable product record.

Wave 69 independent SECURITY verdict: BLOCK. Freeze a valid reservation-replay wire outcome and the complete deployment-tool -> installer -> fixed protected file -> daemon secret handoff. Also bind idempotent proof replay to a durable exact request fingerprint, reconcile bodyDigest persistence, and define terminal placement-failure disposition before another review.

Wave 70 D4 disposition — 2026-08-27

The independent review of the exact pre-authorised-enrolment packet returned BLOCK. BMP-0021 records the unresolved findings. No protocol cut, generated binding, pin, endpoint implementation, release, or activation is authorised. Resume only after repairing the design and obtaining a fresh independent ALLOW.

Wave 78 §9.8 design repair — 2026-08-28

The previous BLOCK is retained as history. The review-ready packet at /Users/rob/repos/brewmdm/brewmdm-control-plane/docs/design/pre-authorised-enrolment-trust-boundary.md now closes every named paper gap: (1) equal live-reservation replay reconstructs the same created claim response from the persisted keyed reservation request digest and coordinates; unequal presentation remains an opaque refusal. (2) Custody is exact: deployment tooling writes one protected staging file; the installer descriptor-validates, unlinks while open, transfers through memory to the fixed daemon file, and the non-root daemon descriptor-validates, locks, unlinks while open and consumes it once; no secret uses argv, environment, URLs, receipts or logs. (3) The proof transaction persists a domain-separated exact request fingerprint over method, route, claim/challenge/device/key coordinates, public bodyDigest and exact request bytes, so only an exact replay receives the replay disposition. (4) The secret-bearing initiation body is equality-bound by keyed HMAC while bodyDigest is a defined secret-free canonical projection. (5) Placement loss is a terminal replay-stable 409 pre-authorised-placement-unavailable result: it creates no endpoint, restores no use and drives a fresh interactive fallback.

The packet also freezes opaque refusal handling, serializable reserve/proof/revoke transitions, expiry and audit behavior, immutable source-aware approval provenance, no-residue endpoint uncertainty handling, numeric bounds, strict generated types and the future-MDM delivery-only boundary. No source, schema, binding, database, route, pin, release, deployment, credential or live-host evidence was produced here.

Fresh independent adversarial SECURITY ALLOW is still required. It was not commissioned by this lane because independent child review is not authorised under the current no-delegation constraint. Resume exactly by giving an independent security reviewer the unchanged packet and the preserved Wave 70 BLOCK, then record a new verdict before authorising BMP-0021 or any control-plane/endpoint cut.

Review packet reference correction: the repository-stable, revision-pinned reference above is authoritative for the next independent SECURITY review. Machine-local absolute paths in earlier wave history identify the same packet but are not the handoff reference.

Wave 78 review correction: every earlier Wave 69, Wave 70 and Wave 78 machine-local or checkout-relative packet mention is superseded by https://github.com/m7kni/brewmdm-control-plane/blob/505c6048ff0da254f84c8758142fef4a8f8b0f04/docs/design/pre-authorised-enrolment-trust-boundary.md. That revision-pinned repository reference is the sole handoff to the fresh independent SECURITY review; the task remains Parked and no implementation authority is added.

Wave 78 independent SECURITY verdict — ALLOW, 2026-08-29

The unchanged repaired packet pinned at control-plane revision 505c6048 received a fresh SECURITY ALLOW. The review confirmed keyed exact-request reservation replay, durable exact proof fingerprinting, a secret-free canonical bodyDigest projection with keyed-HMAC binding for the secret-bearing initiation, descriptor-validated unlink-while-open custody, replay-stable terminal placement-unavailable behavior, and opaque bounded refusal/fallback. AC6 is proven for the design packet only. No schema, generated binding, source implementation, release, enrolment, or residue proof exists. The task remains Parked. Resume by authorising BMP-0021 and separately scoped control-plane/endpoint implementation.

Wave127 RP did not repin this repository. Protocol target 1ebd010f4dcbdf7c62d74f1de740ebe410d4d77d is immutable, but current agent-core v0.1.7 at 7cf7ecb5138724515843afd296654739086c0134 embeds old protocol 0cd98badb7c5bf46b7135a02842d155319470bca. Moving any of the 42 active direct protocol pins now would create the mismatch forbidden by docs/dependency-pinning.md. The validated core repin candidate is preserved on pushed branch wave127-rp-core at 0a15a855ca65e26d96397e2fd22cbce9a1a29388. Resume owner: publish a new immutable core release from that landed candidate under explicit release authority, then repin this product core coordinate and all direct protocol references together. No endpoint source, criterion, release or live enrolment changed.

Decision M (Rob, 2026-09-18, wave128 preparation). The ordered agent-core release is authorised: land the reviewed core candidate on pushed branch wave127-rp-core at 0a15a855ca65e26d96397e2fd22cbce9a1a29388, collect its exact-head CI, publish a new immutable agent-core tag, then repin this repo core and direct protocol coordinates together in one change against protocol 1ebd010f4dcbdf7c62d74f1de740ebe410d4d77d, then rebase and regate the control-plane candidate on wave127-rp-cp at 254dc26605ca0761eaaef7135ab21bc5d59b6d05. Count pins with rg --hidden -io -F <sha> . | wc -l, never -c; --hidden and -i are both load-bearing. Expected residue after the repin is exactly the two historical prose citations in BMA-0059, which are records and are never updated. Read brewmdm-agent-core/docs/dependency-pinning.md first. Known risk for the CI leg: BMA-0074 records that Swift tests (production) hangs indefinitely in EndpointUpdateProductionRootVerifierTests and burns the full CI timeout - that is a documented signature, not a new stop, and the repin CI must be judged against it rather than parked on it.

Wave128 ordered dependency release, 2026-09-18. Agent-core commit 17d77afbda37e143aebbd82ec46e6142d176f0aa passed CI 35323321968 and was published as immutable annotated tag v0.1.8 (tag object e28ddff3fa9012a7aa55ad13e580b4fe505d6295). macOS commit 2c426712835eac26a4de3f5c2518a38f7246b701 jointly repinned core and direct protocol coordinates and passed all eight jobs in CI 35326823023; the documented BMA-0074 production-test hang did not occur. Control-plane protocol repin 631b384930520d6f77c4a785e8b87e25fb3f0c29 is contained by green current-head CI 35339704020. This completes the prerequisite pin chain only. AC1-AC5 and the DoD remain unchecked because no live lab enrolment or endpoint residue proof was commissioned.

Decision Q (Rob, 2026-09-19, wave129) commissions the endpoint claim path against frozen packet A r2 and protocol 1ebd010f, followed by joint RE/SE review, one test release and a snapshot-backed live proof only after both halves land. E2 attempt 1 returned a partial patch at SHA-256 c1e3f043bb076b76ede8300e3733b0a40589451505977a94435b18949dfa990b. Build and focused tests pass, but durable public companion provenance is absent and fixed O_NOFOLLOW paths are not descriptor-anchored through parent traversal. Do not land this partial. AC1-AC5 and the DoD remain unchecked. A repair attempt must address both named gaps before repeating the gate.

Wave130 decisions U/V (Rob, 2026-09-19): the wave declares at most two test-variant release dispatches; release 1 is reserved for BMA-0065/BMC-0117 live proof and release 2 is fallback. E1b keeps control-plane migration 015; B1r uses 016. The endpoint lane consumes the frozen packet A r2 and protocol 1ebd010f seam.

Wave130 endpoint implementation park, 2026-09-19. Root independently confirmed the frozen-seam gap returned by E2b before implementation. Packet A r2 requires signed prepare/reconcile requests carrying instanceId, authorizationId and a root-helper-derived trusted response-signing epoch list, with responses verified against a package-authenticated key set. The frozen endpoint design permits exactly the 43 canonical ASCII capability bytes in the deployment staging file, the current configuration exposes neither required UUID, and the pinned protocol supplies codecs but no initial package-authenticated epoch/key-store ownership contract. Inventing either coordinate derivation or trust authority would amend the frozen packet, which wave130 forbids. No source changed and no implementation attempt was consumed. Resume only after a reviewed contract freezes the non-secret coordinate handoff and signed-package initial response-key/epoch custody; then re-run E2b against protocol 1ebd010f.

Wave131 preparation correction (2026-09-20): the wave127 note above is STALE and its repin blocker no longer exists. It said agent-core v0.1.7 at 7cf7ecb5138724515843afd296654739086c0134 embeds old protocol 0cd98badb7c5bf46b7135a02842d155319470bca, so moving the direct protocol pins would create a forbidden mismatch. That was resolved by the agent-core v0.1.8 release. Verified live against the current manifests at macos-agent origin/main: Package.swift line 6 sets protocolRevision = 1ebd010f4dcbdf7c62d74f1de740ebe410d4d77d, Package.resolved pins protocol at the same 1ebd010f, and it pins agent-core at branch v0.1.8 revision 17d77afbda37e143aebbd82ec46e6142d176f0aa, whose own Package.swift line 6 also sets protocolRevision = 1ebd010f. The three-deep pin order protocol to agent-core to product is therefore already consistent at 1ebd010f, which is the commit carrying the merged BMP-0021 cut (81d0af0). NO REPIN IS REQUIRED for this task and none should be planned. Anything citing 0cd98bad as a live blocker is reading this stale note rather than the manifests; read Package.swift and Package.resolved.

Decision Z (Rob, 2026-09-20, Wave131): a conforming BMA-0065 coordinate-handoff and initial-trust design exists inside the frozen contracts; packet A r2 is not amended. E2c-a implements the capability path and mode corrections, the two closed enrollment.v1.json key sets, structured helper prepare signing, and durable in-flight recovery now. E2c-b waits for the landed response-signing trust-root protocol types and implements the monotonic union-never-replace trust store plus fail-closed unknown-epoch refusal. Neither half alone closes AC1-AC5; those still require the server half and live enrolment.

Wave131 E2c-a/E2c-b implementation, 2026-09-20: the endpoint custody/configuration half and package-authenticated monotonic response-trust half are implemented together on repinned base c996ceda. Durable trust is union-never-replace, unknown/cross-variant/conflicting trust fails closed, helper-generated outstanding epoch arrays bind response verification, and real subprocess crashes immediately before/after the trust-record fsync restart on the complete old set with orphan temps ignored. Final lock handling creates with O_EXCL, never mutates reused inodes, and refuses wrong type/uid/gid/mode/link-count before flock; focused RootHelper 31 tests, custody/configuration 18, XPC 56, release helper build, strict changed-file lint and CodeRabbit final rerun are green. Full just check remains non-green only on four greedy-cask observer tests reproduced at immutable base c996ceda; the broad EnrollmentTransportModels lint diagnostic is likewise baseline-reproduced. BMA-0065 ACs remain unchecked: daemon/network orchestration, control-plane landing, test release and live zero-touch enrolment are unproven; the product pin lists intentionally remain empty until an authorised signing epoch is provisioned and packaged.

Decision EE (Rob, 2026-09-21, wave133): take BMA-0065 through endpoint orchestration and, only after the root provides the stage epoch, a test-only packaged trust pin. Production pins remain empty; one conditional test release is permitted only when every L-C precondition holds.

Wave133 E2d attempt 1/4 stopped on an ownership gap. The complete claim/proof/challenge/completion state machine and URLSession transport are package-internal under Sources/BrewMDMEnrollmentTransport/**, outside the commissioned E2d paths. A conforming pre-authorised initiation and durable exact proof/completion replay cannot reuse it without editing that tree; duplicating it in BrewMDMDaemon would invent a parallel security-critical architecture. Uncommitted partial helper/XPC reconcile patch SHA-256 882d6a391e7b9eb2db8d44b48eaa3333d2526a1003e05b4ccb466de573f4e3a3 is preserved at /private/tmp/brewmdm-wave133-e2d; focused tests passed, but no full gate, CodeRabbit, review, commit, release or host mutation followed. Resume when the owner explicitly adds Sources/BrewMDMEnrollmentTransport/** plus tests to scope or commissions a separate shared-transport lane. L-C was ineligible, so release dispatch count is zero.

Decision II (Rob, 2026-09-21): the endpoint lane owns the full BrewMDMEnrollmentTransport claim, proof, challenge and completion state machine as well as daemon, helper and XPC integration. No second implementation is permitted; public API changes require packet A r2 justification and SECURITY review.

Wave134 E2e attempt 2/4 produced a preserved but unlandable prototype at /private/tmp/brewmdm-wave134-e2e, complete diff SHA-256 03af656ae4bdfaa3d848b5664ec4dc33a0aaedb06dc57e35f88facbdcea8f39b. Focused validation passed 98 selected tests plus isolated production/test root-helper builds, and production contained no stage trust root while the test build did. The repository variant-policy gate failed because root-helper variantSwiftSettings requires the root-owned Package.swift change. More importantly, Packet A r2 ordering is not met: no durable daemon continuation/terminal journal commits before action, capability removal precedes proven helper custody, helper release can precede a durable terminal commit, and fallback can occur before durable terminal/removal/fsync/release ordering. AC1-AC5 remain open; no RE2e, SE2e, commit, release or live proof ran. Resume at implementation attempt 3/4 by adding crash-tested durable continuation/terminal journalling and post-commit helper release, plus the root-owned manifest settings, then run the full gate and independent reviews.

Decision PP (Rob, 2026-09-21, wave135): endpoint attempt 3/4 may add exactly swiftSettings: variantSwiftSettings to the BrewMDMRootHelper target in Package.swift. No other Package.swift line and nothing in Package.resolved changes. The substantive work remains packet A r2 durable continuation/terminal journalling, custody/removal/release ordering and real-subprocess crash tests.

Wave135 E2e final disposition, implementation attempts 3-4/4: preserved candidate /private/tmp/brewmdm-wave135-e2e on base bfac49517ad53411a6930e2d1dddcbc003e9e479, final diff SHA-256 08df7fda86a96a8f44b0fc561ab2f66e444074a3ab449655bc918fc3a7402dd6; Package.resolved unchanged and Package.swift retains only the authorised RootHelper variant setting. Attempt-3 frozen diff 66a90cb6d880caf774e659a476d1f994dc6c36090651bb22fbb63d1c6aee089d received RE2e BLOCK and SE2e BLOCK: restart discarded exact replay material; helper release lacked authenticated lifecycle authority and preceded journal removal; capability unlink was not descriptor-safe; terminal-without-binding was misclassified; public journalling defaulted to no-op; actual subprocess tests did not cover cleanup/restart boundaries. CodeRabbit completed with one major reconciliation prepareMode signature mismatch and three unique minor issues. Attempt 4 changed the preserved bytes but ended before a new test/review freeze. No source landed, no release dispatched and L-C did not run. Resume requires a new authorised implementation budget, finish the exact review repairs without inventing a wire/Owner contract, then RE2e/SE2e cycle 2, CodeRabbit, exact-head CI and only then reassess L-C.

Wave136 decision XX, Rob 2026-09-21. Endpoint implementation remains 4/4. First audit exact retained diff SHA-256 08df7fda86a96a8f44b0fc561ab2f66e444074a3ab449655bc918fc3a7402dd6 against packet A r2 and lifecycle revision 3, including every prior RE/SE finding and durable replay/release/removal crash boundary. A fifth and final implementation attempt is available only if the audit identifies a concrete bounded construction failure and discriminating check within the frozen contracts; no sixth attempt, wire redesign or Owner-contract invention. No test release is eligible before accepted source, CodeRabbit, RE ACCEPT, SE ALLOW and exact-head CI.

Wave136 E-audit artifact codex/wave136-e-audit.md SHA-256 9226e12d4b69fdbe5bb5091ac8f714c671a1a6c59032f63089e19452cf026c9a returned CORRECTION-JUSTIFIED on unchanged candidate 08df7fda86a96a8f44b0fc561ab2f66e444074a3ab449655bc918fc3a7402dd6. Root authorised the conditional fifth and final implementation attempt. Concrete construction failures: startup reads only journal phase and ignores persisted exact replay/binding payload; capability remove retains a final fstatat-to-unlinkat replacement race; subprocess coverage stops at journal replacement instead of lifecycle boundaries. E-final was limited to phase-aware exact replay/binding reconstruction, same-object conditional removal, and discriminating subprocess cases. No wire/server/Owner/trust-root/pin change and no sixth attempt.

Wave136 final disposition, 2026-09-22: PARK after conditional endpoint attempt 5/5. The preserved 31-path candidate at /private/tmp/brewmdm-wave136-e has complete binary diff SHA-256 c7eec488a329b98298cd94ac1de610fdbc862447ed4b10e4f6088e9e1b5f9bfe; Package.resolved remains 0eb8892a67c016bae4398b2c0e1df628afd95fb98c2764cd5f1c677408fa13a9. The injected last-unlink-boundary discriminator proved the pathname race: remove returned success and deleted a different valid replacement while the saved original bytes remained intact. Exact replay after crash and lifecycle subprocess proof also remain open. Full just check exited 1 before release, variant and package legs. No source was accepted, committed, pushed or released; no test endpoint release was dispatched. Result artifact codex/wave136-e-final-result.md SHA-256 a6368517d14279e4071fee6d20c6656f60d45003cd3dacd04522d8425553fef4. Resume requires an established identity-conditioned Darwin removal primitive or separately authorised custody/namespace design, then fresh implementation authority; no sixth wave136 attempt is authorised.

Wave137 launch, Rob decisions YY-HHH, 2026-09-22: commissioned under goal revision 1, SHA-256 63062bb39548edacfc9b054ac739c3ad3f9d0f8d292505dbc18e33b0268a7f16. Relevant frozen decisions, lane route, attempt cap, test release slot and no-production boundary apply exactly as goal section 1.

Wave137 source result, 2026-09-22: Astra/high attempt 1 produced a preserved 33-path candidate in /private/tmp/brewmdm-wave137-e. After two CodeRabbit passes and root repairs, final working-tree identity is SHA-256 6294eb942c17b1cb823734109860b4462834725fb35811c9dd9b83e4d7fccbd2 using the handoff hashing method. Exact replay, receipt-only binding reconstruction, 24 subprocess lifecycle cases, release/variant and final packaging gates pass; the full check remains red only on 12 containment issues reproduced identically at exact f739741. CodeRabbit pass 1 minor test-harness findings and pass 2 major premature-helper-release finding were fixed; 32 custody/lifecycle tests pass afterward. Source is not accepted or landed because mandated independent RE/SE verdicts were not obtained. R1 and L-C did not run. Resume at the frozen candidate: independent correctness ACCEPT plus SECURITY ALLOW, then exact-head CI, R1 and L-C. Same-UID final-name replacement remains the explicitly accepted ZZ residual.

Wave137 accepted-source and live disposition, 2026-09-22: correctness ACCEPT and SECURITY ALLOW covered final candidate 6294eb942c17b1cb823734109860b4462834725fb35811c9dd9b83e4d7fccbd2. Source landed as 08487aa (lifecycle), 2a6e6c4 (exact fixture binding) and 747b522 (lint-preserving test relocation); CodeRabbit ended with zero findings and exact-head CI 35680700768 passed all required jobs. The accepted implementation and its exact replay, receipt-only binding reconstruction, public-only provenance, custody/residue and subprocess crash tests prove AC5 and the repository gate. R1 run 35686114886 produced notarised/stapled package SHA-256 c18573d9ae4fc8e04dd26845a2dc0022800013d29e506405363471a7ee1115c3, but live macos26 installation stopped before enrolment at command-path-shim-reconciliation: preserved /private/var/db/brewmdm was brewmdm:brewmdm 0700 while the new custody contract requires root:brewmdm 0770. Both unused one-use authorisations were revoked, the exact snapshot was restored, and receipt, profiles, v4 binding, four services, Homebrew ownership, Peekaboo socket and enrolled doctor state matched pre-state. AC1-AC4 remain unchecked because no live pre-authorised enrolment or residue proof ran. Resume only after a reviewed package-path parent-directory migration and a newly declared notarised release slot; do not mutate custody manually.

Wave138 EP final disposition, 2026-09-22. Goal revision 1, SHA-256 6a68b162076eb5b91ba9a26104fea478ae53323cdf146e66de160e9ff1f7196a. X0 proved the macos27 R2 regression was the preserved service-owned 0700 parent failing transition-journal custody before any absent record open; macos27 remained User Approved MDM but doctor 4/6. Design revision 1760c7c29a996a60857f39e268a4ad49fe5038a6a14f35ba8a9266998835544b received SECURITY ALLOW. The fourth and final EP attempt produced 46-path candidate c361fe2890d12324ca607dfd403813d41ae95a2888c99f4e8df8d63d40f5e86d and passed 78 focused plus 143 regression tests and lightweight checks, but independent RE and SE both BLOCKED. SE found compensation is skipped after ownership transfer but before 0770 publication, and consumer quiescence occurs outside the lifecycle operation lock, permitting a two-installer race. RE also found the 0.3.51/0.3.55 fixtures are not provenance-bound and no present-capability legacy-parent discriminator test exists. Attempt cap 4/4 is exhausted. No endpoint code landed, no R3 package was created, and neither macos27 recovery nor macos26 L-C ran. Resume requires explicit new implementation authority covering all four findings, followed by fresh RE ACCEPT, SE ALLOW, CodeRabbit, full gate and exact-head CI before any release.

Wave139 PPP (Rob, 2026-09-22): settle the endpoint custody design fork before implementation. EPD chooses between Option A, where an enrolled endpoint with no capability never enters pre-authorisation custody, and Option B, the repaired in-place migration. Independent SECURITY ALLOW is required before EP. EP receives two new Astra/high attempts; prior 4/4 history remains consumed.

Wave139 QQQ (Rob, 2026-09-22): zero-touch L-C runs as a fresh install on one disposable macOS 27 Tart VM. Use R3 if EP lands, otherwise notarised R2 0.3.57-wave137.4e92d73-test after LC0. Prove valid zero-touch placement plus exhausted, expired and revoked refusals and generic interactive fallback, then retire server-side and destroy the clone.

Wave139 TTT (Rob, 2026-09-22): every UTM package install, profile removal or enrolment change requires an immediately preceding same-wave snapshot. Add persistent fixture brewmdm-lab-fixture-27-0351 from the never-booted golden image, with random serial/MAC before first boot, exact 0.3.51 package hash verification, stage MDM and agent enrolment, and stopped persistence. Upgrade clones are single-instance, keep identity only when explicitly requested, and are destroyed at close.

Wave139 UUU (Rob, 2026-09-22): if EP parks or R3 fails L-27, macos27 may be reset fresh only after a same-wave snapshot. Retire the old enrolment through BMC-0118.02 and read it back server-side. Record this as a reset, never a restore. This authority is macos27-only.

Wave140 Q1: EPD revision 2 (SHA-256 eb851fe5...) landed at 95a2959e selecting in-place option B. Wave139 EP exhausted 2/2, preserved patch SHA-256 182cda05..., not landable. LC0: stage keys and R2 trust pins passed; R2 fresh-install service-home parent remained legacy 0700; control-plane InstallEnterpriseApplication lacked Configuration. EPC now compares dedicated path C against finishing B before two new EP Astra/high attempts. macos27 remains 0.3.57 doctor 4/6; no new proof.

Wave140 G-EP discriminator at macos-agent bbbd8ede classified wave139's 12 greedy-cask failures as /private/tmp path-environmental: 82 filtered tests and full just check pass in a repository-path worktree, seven opt-in skips separate. EPC selected dedicated custody Option C over unfinished shared-home B. Revision 1 design SHA-256 79eb6f8f00bfc0926891f492023283845900239422229bb4ac2baf758f127c01 received independent SE BLOCK for interrupted staged handoff and reboot after 0770 publication before journal completion. Root prepared design revision 2 at /Users/rob/repos/brewmdm/.wave140-epc/codex/wave140-epc-design.md, SHA-256 f36d0cd3907e97348d653376273a3d96eb9eef4f26b907f7f0bb5b939a9eb3e2, specifying journal-bound temporary/atomic handoff and publication-ready recovery; fresh independent SE has not yet returned. No EP implementation attempt, release R3, L-27 or L-C. Do not admit EP until SE ALLOW on exact revised design.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Wave133 endpoint orchestration remains parked on a frozen ownership gap; no candidate landed and no release was dispatched.

Wave137: accepted source landed and exact-head CI passed, but R1 live installation stopped before enrolment on the preserved parent-directory custody mismatch. The snapshot was restored and the task remains parked pending a reviewed package-path parent-directory migration plus a newly declared notarised release.

Wave138: package-path repair parked after final attempt failed independent correctness and security review. R2 had broken macos27 working enrolment; no R3 or live recovery was attempted.
<!-- SECTION:FINAL_SUMMARY:END -->
