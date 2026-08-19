---
id: BMA-0040
title: >-
  Decide whether the immutable enrolment binding needs a keyed integrity tag
  rather than an unkeyed SHA-256
status: Done
assignee:
  - '@codex'
created_date: '2026-08-19 14:01'
updated_date: '2026-08-19 18:37'
labels:
  - security
dependencies: []
priority: medium
ordinal: 42000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
`BrewMDMEnrollmentBindingStore.encode` appends a bare `SHA256.hash(data: body)` over the record body, and `decode` accepts any file whose trailing 32 bytes match that recomputation. The digest is integrity-against-corruption only; it authenticates nothing.

Consequence, proven live on macos27 on 2026-08-19 while closing BMA-0038's live half: a forged `enrollment-binding.v3` carrying a different platform/prefix pair and a recomputed digest decodes as a valid binding. The daemon then correctly refuses it with `cause=binding-conflict` and fails closed, so the immutability contract holds -- but it holds because of the comparison against the machine's own authority, NOT because the file resists substitution.

This is deliberately filed as a question, not a defect. The file is mode 0600 owned by `brewmdm` in a root-owned directory, so the attacker who can rewrite it is already local root, and local root can equally replace the daemon binary. The judgement to make is whether the immutable binding is meant to be defence-in-depth against exactly that, in which case an unkeyed checksum is the wrong primitive and the tag should be keyed by material the root helper holds.

Do not treat the live forgery as an exploit report. It was a deliberate test of BMA-0038 AC #4/#6 run with the original restored byte-exactly afterwards, and it is the reason the negative proof exists at all.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 A written decision records whether the binding's integrity tag stays unkeyed or becomes keyed, and states which threat model that choice answers
- [x] #2 If keyed: the key is held by the root helper within its existing signing-only boundary, no new mach service or privilege path is added, and a test proves a binding forged with a recomputed unkeyed digest is refused at decode rather than at the platform/prefix comparison
- [ ] #3 If unkeyed is kept: the reasoning is recorded in the store's own source so the next reader does not re-open it, and BMA-0038's live finding is cited
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [x] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Wave 48 decision plan:
1. Threat-model replacement of enrollment-binding.v3 by local root against the existing machine-authority comparison and root-helper signing-only boundary.
2. Decide keyed versus unkeyed, recording the exact attacker capability the choice addresses.
3. If unkeyed, document the deliberate corruption-only checksum in BrewMDMEnrollmentBindingStore.swift; if keyed would be required, record why implementation is not undertaken in this judgement lane and the real-endpoint migration ceremony it would require.

Wave 49 implementation plan: add fail-first refusal tests for the v3 recomputed-unkeyed-SHA substitution, wrong key, malformed signature, replay and domain separation; implement a domain-separated v4 signed frame verified before field decode and machine-authority comparison using only the existing root-helper signing service and purpose; prove genuine v2-to-v4 and v3-to-v4 migration; run focused tests and leave the signed-package/two-endpoint ceremony parked as assistant-owned live work outside this wave.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Wave 48 security decision — KEYED.

"Only local root can rewrite the binding" was WRONG; the verified truth is that `/private/var/db/brewmdm` is mode 0700 and owned by the non-root `brewmdm` service UID, and `enrollment-binding.v3` is mode 0600 under that same UID. Arbitrary execution as `brewmdm` can substitute the record without modifying the root-controlled signed daemon/helper or satisfying the helper's designated code-signing requirement.

Threat model answered: defend against unauthorised same-UID state substitution where the attacker cannot modify signed binaries, inject into an authorised signed process, use the root-helper signing service, compromise its System Keychain key/signing identity/enrolment authority, or act as local root. Denial of service by deleting state remains out of scope.

Decision: replace the unkeyed v3 corruption checksum with a domain-separated v4 signature verified before field decode and before the machine-authority comparison. Keep private-key custody in the existing root helper and reuse only the existing signing-only Mach service/purpose; add no Mach service, privilege path, signing purpose or Secure Enclave path.

Not implemented in this judgement lane because the real change necessarily spans `Sources/BrewMDMDaemon/BrewMDMEnrollmentBindingStore.swift`, custodian/signing integration and tests beyond the lane's one-file ownership, plus a signed package, genuine v2/v3 migration proof and deliberate re-enrolment of both lab endpoints. Resume boundary: implement and test the v4 frame, including refusal of BMA-0038's recomputed-SHA forgery at decode, wrong-key/malformed-signature/replay/domain-separation cases and genuine v2/v3 migration; then package and perform the authorised live ceremony in a later run.

Wave 49 implementation, 2026-08-19 — v4 keyed binding landed locally. The binding store now writes a domain-separated P-256 signed v4 frame and verifies the signature before field decode and before machine-authority comparison. Private-key custody remains in the existing root helper through the existing signing-only Mach service and deviceEnrollmentCommitmentV1 purpose; no new service, purpose, Keychain path, privilege path or Secure Enclave branch was added. Witnessed RED: the recomputed-unkeyed-SHA v3 substitution decoded before the change. GREEN after implementation and review repair: 91/91 tests across BrewMDMEnrollmentBindingStoreTests, BrewMDMEnrollmentCustodianTests, BrewMDMDaemonDeviceIdentityKeyProviderTests, DurableReadFIFOTests and HomebrewRemoteOperationCompositionTests. Refusals cover wrong key, malformed signature, replay over a changed body and domain mismatch; genuine v2-to-v4 and v3-to-v4 re-enrolment are proven in the production-shaped custodian tests. CodeRabbit used the m7kni plan and raised one major abstraction-boundary finding; the custodian now obtains the signing message through BrewMDMEnrollmentBindingStoring and reuses one derived public key, after which the same 91/91 suite passed. The signed-package and two-endpoint live ceremony remains deliberately unrun and is the assistant-owned resume boundary; no endpoint or production mutation occurred.

Exact-commit local gate: Scripts/check.sh ran from a clean detached worktree at 37ec67c with a real temporary protocol checkout at pinned revision 1b8999df67e7f45f3a2b829b042a6509a9a9949d; complete repository gate passed with EXIT=0. The first two invocations exposed dependency-shape preconditions only (no cached protocol checkout, then an archive without git identity); neither was claimed as a product pass.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Wave 48 decision: KEYED for the same-UID substitution threat. The prior local-root-only premise was WRONG: the immediate service home and binding are owned by brewmdm, so same-UID code can replace the record without controlling signed binaries or the root helper. AC #1 is complete. AC #2 remains open because a v4 domain-separated signed frame, custodian/signing integration, refusal tests, genuine v2/v3 migration, protected packaging and deliberate two-endpoint re-enrolment were intentionally not implemented in this judgement lane. Resume from the detailed implementation note; add no Mach service, privilege path, signing purpose or Secure Enclave path.

Wave 49 supersedes the Wave 48 implementation boundary: v4 is implemented and AC #2 is now complete. Source proof: domain-separated P-256 verification precedes field decode and all production consumers use the existing root-helper-held public key; no new Mach service, signing purpose, privilege path, Keychain path or Secure Enclave branch exists. Test proof: witnessed recomputed-SHA RED, then 91/91 focused GREEN including wrong-key, malformed-signature, replay, domain and v2/v3 migration cases. Gate proof: clean exact-commit Scripts/check.sh passed at 37ec67c433a261b234ff6bcdb3afb28f40252e1c with EXIT=0. CI proof: run 32287085635 completed successfully at that exact SHA. Live proof remains intentionally absent: no package was installed and neither endpoint was re-enrolled; resume with the separately authorised signed-package/two-endpoint ceremony.
<!-- SECTION:FINAL_SUMMARY:END -->
