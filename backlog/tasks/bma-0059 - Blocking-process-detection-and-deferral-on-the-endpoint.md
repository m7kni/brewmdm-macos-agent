---
id: BMA-0059
title: Blocking-process detection and deferral on the endpoint
status: Parked
assignee:
  - '@codex'
created_date: '2026-08-24 18:48'
updated_date: '2026-09-04 06:25'
labels:
  - containment
  - ux
milestone: m-3
dependencies: []
priority: high
type: feature
ordinal: 61000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Endpoint half of the control-plane task 'Upgrade safety policy' (BMC-0095). Today a policy-driven upgrade or remediation proceeds regardless of whether the target application is running - killing a developer's active editor costs more trust than the upgrade earns. Against the frozen seam from the paired task: before a mutating operation on a package whose policy names blocking processes, detect whether those processes are running; apply the policied behaviour (defer / notify-then-proceed / proceed); on defer, record a structured deferral the control plane can display and retry on the policy cadence; as a deadline approaches, escalate user-visible notifications through the companion app; after the deadline, proceed at the next opportunity. All detection and any process interaction stays inside the existing containment and privilege model - no new privilege paths.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 A mutating operation on a package with a running blocking process defers, records the deferral, and later converges, proven on a lab endpoint
- [ ] #2 The companion app shows deferral state and escalating notifications as the deadline approaches
- [ ] #3 Post-deadline behaviour applies the upgrade at the next opportunity and records that the deadline forced it
- [ ] #4 No new privilege path or process-kill capability is introduced without explicit policy naming it
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Wave 69 design slice only: freeze the endpoint blocking-process and deferral state model, fail-closed detection behavior, deadlines/quiet hours, reporting seam, exact wave-70 protocol delta, and future-MDM attachment; obtain an independent upgrade-safety review verdict.

Wave 78: implement blocking-process detection, bounded deferral state, retry/deadline transition and companion reporting against the frozen BMP-0020 seam; add focused regressions; do not add process-kill or privilege paths; return live-install proof as unproven unless the authorised package path is actually exercised.

Wave 78 capability-gate correction: retain the rollout gate. No producer may emit upgradeSafety until every target reader is capability-gated, unless a successor protocol revision coordinates the rollout. Authorization against BMP-0020 remains contingent on that reader-readiness proof.

Wave 87: freeze the authenticated upgrade-safety reader-capability advertisement in protocol; cascade the pin through agent-core and both products; advertise it only over the authenticated session; integrate the existing evaluator into the real mutation path with durable deferral reporting and companion status; run focused and repository gates; leave lab behaviour explicitly unproven unless a signed package is authorised and exercised.

Wave 89: install the completed 0.3.50-wave88.f35666a-test package on macos26 first and then macos27 only after first-host verification; prove the authenticated reader capability reaches server state; investigate the rejected acknowledgement path; close only live-evidenced criteria.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Wave 69 Lane K owns only the reviewed design slice. No endpoint implementation, protocol cut, generated binding, pin, release, or installed-host mutation is authorised in this lane.

Wave 69 design draft is brewmdm-control-plane/docs/design/upgrade-safety-policy-and-deferral-contract.md; exact Wave 70 schema/generated work is BMP-0020. No process-kill or new privilege authority is introduced. Live deferral and convergence remain unproven.

Wave 69 independent REVIEW verdict: BLOCK. Restrict terminal transitions to started -> applied|failed, give deadline-blocked-detection-unavailable an outbound re-entry/supersession path, and clarify whether upgradeSafetyStates is an exact 13-state count or an upper bound before another review.

Wave 70 D4 disposition — 2026-08-27

The independent review of the exact upgrade-safety packet returned BLOCK. BMP-0020 records the unresolved findings. No protocol cut, generated binding, pin, endpoint implementation, release, or activation is authorised. Resume only after repairing the design and obtaining a fresh independent ALLOW.

Wave 71 protocol cut boundary — 2026-08-27

Fresh independent SECURITY/REVIEW verdict: ALLOW for the frozen design snapshot (SHA-256 db350715a9abb2d0b79d249bac310d8f576c39e3e717c32fd7a27fa3fef53563). BMP-0020 cut protocol revision 11ca2d8c9252a1fa377504d18c7eb718a8307efc. The seam permits optional upgradeSafety fields and freezes the endpoint state/report contracts, but Wave 71 lands no endpoint detector, producer, reader implementation, notification UX, release, activation, process interaction, or live deferral proof for this task. Existing v2 production emits no upgradeSafety member after the cut. Consumer repin evidence is compilation/conformance only, not proof that the endpoint reads or enforces the seam.

Implementation resume boundary: coordinate with BMC-0095 so every target reader is capability-gated before any producer emits upgradeSafety, or cut a later revision that safely coordinates rollout. Then implement detection/deferral and reporting against 11ca2d8c9252a1fa377504d18c7eb718a8307efc (or that successor), preserve the existing containment and privilege boundaries, release to a lab endpoint, and prove defer, notification, deadline and convergence behavior live.

Wave 78 source boundary — 2026-08-29

Darwin blocking-process detection and the bounded deferral/deadline evaluator landed in e233946. UpgradeSafetyDeferralTests exercised eight defer, detection-unavailable, retry, quiet-hours and post-deadline transitions; exact-head CI 33223437610 passed and later exact-head runs remained green. The slice adds no process-kill API or privilege path.

This is not end-to-end integration or live proof. No mutating package-operation caller invokes the evaluator, no durable deferral report reaches the control plane, and no companion notification surface consumes it. The sole authorised test-package dispatch was consumed by the repository-gate failure before signing, so no Wave 78 package carried this source to a lab endpoint. AC1-AC3 remain open and AC4 remains unchecked pending the integrated authority review. Resume by coordinating BMC-0095 reader capability gating, wiring the evaluator into the existing mutation path plus report/companion surfaces, then build an authorised test package and exercise defer, retry, notification and forced-deadline convergence live.

PIN-COUNT WARNING (root thread, 2026-08-29). The two full 40-character protocol revisions in this task at lines 63 and 65 are HISTORICAL CITATIONS, not pins. A repin must NOT update them and they must NOT be counted as pins.

They currently make the repo-wide count for the pinned revision 44 where the true pin count is 42, and they mean the standard repin acceptance test - a --hidden -i search for the OLD revision returns nothing - can never pass. The next protocol cut will either hunt two pins that do not exist or rewrite a historical record. See doc-0002 for the corrected acceptance.

They cannot be shortened to a prefix here without hand-editing task markdown, which is forbidden because the section boundaries are HTML-comment markers and there is no repair command. So the offset is recorded rather than removed.

Wave 85 read-only fallback — 2026-09-02, control-plane HEAD 8c856a5 and macos-agent HEAD 55a0d40. BMC-0095's reader-capability gate remains unsatisfied. The current effective-policy v3 capability is VersionLockAssignment's version-locking-visibility/v1 only; policy.Effective still receives only the device session and reuses bundles by device/baseline/signing epoch. There is no authenticated upgrade-safety reader-capability advertisement, immutable installed-build-to-capability mapping, or capability-sensitive projection/cache invalidation. MountUpgradeSafetyRoutes and upgradesafety.NewService have no production composition reference, and the route's own contract says it neither selects readers nor emits upgradeSafety.\n\nThe agent still has no mutating containment caller of UpgradeSafetyDeferralEvaluator. Its Darwin detector is observation-only and has no PID, termination, launch, or privilege capability, but that source fact does not satisfy AC4 because the Wave 78 note deliberately left the integrated authority review unchecked. Therefore no BMA-0059 AC closes source-only: AC1 and AC3 require an authorised lab mutation plus durable report and live convergence; AC2 requires the companion surface; AC4 requires the outstanding integrated authority review. No source, protocol, release, installed-host, or BMA-0072/BMA-0074 changes were made; no tests were run.\n\nResume only after an authenticated reader-capability advertisement or immutable server-authoritative installed-build-to-capability mapping is frozen and bound to per-device effective-policy selection/cache invalidation. Then coordinate the evaluator's mutation/report/companion integration and prove the lab sequence. Do not infer reader readiness from agentVersion, compiled revision, tolerant decoding, or version-lock v3 capability.

Wave 85 corrected formatting — read-only fallback, 2026-09-02, control-plane HEAD 8c856a5 and macos-agent HEAD 55a0d40. BMC-0095 reader-capability gate remains unsatisfied. The current effective-policy v3 capability is VersionLockAssignment's version-locking-visibility/v1 only; policy.Effective still receives only the device session and reuses bundles by device/baseline/signing epoch. There is no authenticated upgrade-safety reader-capability advertisement, immutable installed-build-to-capability mapping, or capability-sensitive projection/cache invalidation. MountUpgradeSafetyRoutes and upgradesafety.NewService have no production composition reference, and the route's own contract says it neither selects readers nor emits upgradeSafety.

The agent still has no mutating containment caller of UpgradeSafetyDeferralEvaluator. Its Darwin detector is observation-only and has no PID, termination, launch, or privilege capability, but that source fact does not satisfy AC4 because the Wave 78 note deliberately left the integrated authority review unchecked. Therefore no BMA-0059 AC closes source-only: AC1 and AC3 require an authorised lab mutation plus durable report and live convergence; AC2 requires the companion surface; AC4 requires the outstanding integrated authority review. No source, protocol, release, installed-host, or BMA-0072/BMA-0074 changes were made; no tests were run.

Resume only after an authenticated reader-capability advertisement or immutable server-authoritative installed-build-to-capability mapping is frozen and bound to per-device effective-policy selection/cache invalidation. Then coordinate the evaluator's mutation/report/companion integration and prove the lab sequence. Do not infer reader readiness from agentVersion, compiled revision, tolerant decoding, or version-lock v3 capability.

Wave 86 fresh source boundary at macos-agent 89bbeb4 and control-plane 9874b7c. The control-plane effective-policy selector accepts only the authenticated session token; baseline selection has no reader-capability input, and reusable effective bundles are keyed only by device, baseline revision and signing epoch. V3 decoding knows only the separate version-lock visibility capability. Upgrade-safety status ingestion is not production-mounted, does not select readers or emit upgradeSafety, and the macOS evaluator/detector still has no mutating caller. No authenticated reader-capability advertisement, immutable installed-build-to-capability mapping, capability-sensitive cache invalidation, production route composition, mutation integration, durable report, companion notification or live convergence exists. No AC closes. Resume only after freezing an authenticated reader-capability advertisement or server-authoritative immutable build mapping and binding it to per-device effective-policy selection plus cache invalidation. Do not infer support from agentVersion, compiled revision, tolerant decoding, route existence or the version-lock capability. This lane was read-only: no source, build, host, API, release or external state changed.

D1 DECIDED BY THE ROOT THREAD 2026-09-03: AUTHENTICATED READER-CAPABILITY ADVERTISEMENT. Not the immutable server-authoritative installed-build-to-capability mapping. Frozen; do not re-open.

The reason is precedent, not preference. requiredConsumerCapability is ALREADY a first-class shipped mechanism in this protocol, not a new idea:
- schema/effective-policy.v3.schema.json line 240 lists it in the REQUIRED array.
- go/protocol/effective_policy_v3.go line 19 declares it and line 165 validates it against VisibilityCapabilityV1.
- The valid vectors already carry sibling capability strings https-system-pki-same-origin/v1 and system-keychain-root-helper/v1, so the namespace is established.
- BMC-0141 already shipped its fail-closed semantics: an older or unsupported agent fails closed rather than applying an unversioned presence-only subset.

Choosing the build-mapping option would create a SECOND, divergent capability mechanism alongside one already in the schema, and would require a build-to-capability table maintained in perpetuity on every agent release. A forgotten mapping entry there fails silently — a capability the agent genuinely has is simply never selected — which is a worse failure mode than an agent advertising honestly over an authenticated session.

This does NOT weaken the standing prohibition, which stays in force: do not infer reader readiness from agentVersion, compiled revision, tolerant decoding, route existence, or the version-lock v3 capability. An explicit advertised upgrade-safety reader capability is required, carried on the authenticated session, and bound to per-device effective-policy selection AND cache invalidation. Reusable bundles are currently keyed only by device, baseline revision and signing epoch, so the capability must enter that key or a capability-sensitive projection will be served from a stale bundle.

Resume: freeze the capability string and its schema position, bind it to selection and cache invalidation, mount the upgrade-safety route in production composition, then coordinate the evaluator's mutation/report/companion integration and prove the lab sequence.

Wave 87 Lane A partial protocol boundary. BMP-0025 AC1 and AC3 landed in the contract-bearing protocol revision 179ca164bf0d349014999d57ebfd9fa7d10f0d98: the exact upgrade-safety-reader/v1 value, canonical missing-as-empty encoding, strict closed Go/Swift/TypeScript candidate decoders, shared vectors and a domain-separated capability-set cache-coordinate digest. Protocol just release-prepare and just check passed, CodeRabbit completed with zero findings, independent SECURITY ALLOW covered only AC1/AC3 at staged diff SHA-256 53f849a76cc46b82cfe04f394d14e955e56f89f061d816137a8de5d704f916b5, and exact-head source CI 33765191421 passed. This agent was not repinned and does not advertise the capability. AC2/AC4 of BMP-0025 remain open because no candidate-byte bodyDigest to pending-challenge to proof to immutable-session chain or mismatch refusal exists, and no owner-selected immutable agent-core version was published after pinning that protocol revision. No release dispatch was authorised or attempted. The existing evaluator still has no real mutating package-operation caller, durable report path, companion consumer or lab convergence proof; BMA-0059 AC1-AC4 remain open. Resume only after the authenticated ceremony lands, then have the owner select and publish the immutable agent-core version carrying protocol 179ca164bf0d349014999d57ebfd9fa7d10f0d98, repin this product, advertise only through the authenticated session, coordinate the mutation/report/companion integration with BMC-0095, obtain the outstanding integrated authority review and prove defer, notification, deadline and convergence on an authorised lab package. Do not infer readiness from version, compiled revision, tolerant decoding, route existence or the separate version-lock capability.

Wave 89 installed-reader proof, 2026-09-04. Release run 33815528509 at source f35666aa5052c8db5fb3497d4fab827ce603a623 was already successful and was not redispatched. The signed/notarised 0.3.50-wave88.f35666a-test package was installed on macos26 first and verified before macos27. Both receipts and fresh daemon/root-helper processes were proven, and direct stage database reads proved each fresh authenticated session stored exactly upgrade-safety-reader/v1 where the prior sessions stored the empty set. This clears the installed advertisement prerequisite but closes no AC: no mutating operation, blocking process, deferral, companion notification, deadline or forced convergence was exercised. The apparent acknowledgement rejection was corrected: no request reached the server, every local journal record is delivered, and stage revision 1 deduplicates against earlier-database-incarnation records before HTTP. That is the known BMA-0028 post-reset setup condition, not a BMA-0010 regression. Exact resume: deliver a capability-selected upgradeSafety policy to these authenticated sessions, run a real mutating package operation with a named running blocker, and require durable deferral/server/companion/deadline evidence plus later convergence before checking AC1-AC4.
<!-- SECTION:NOTES:END -->
