---
id: BMA-0026
title: >-
  Add the endpoint-log-batch-v1 device signing purpose as a reviewed
  prerequisite
status: Done
assignee:
  - '@codex'
created_date: '2026-08-16 17:45'
updated_date: '2026-08-16 18:33'
labels:
  - security
  - signing
  - protocol-adjacent
milestone: wave38
dependencies: []
ordinal: 26000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
## What this is

The prerequisite BMA-0003 stopped on in wave 37. It is deliberately its own task so the signing-boundary change gets reviewed on its own terms instead of riding along inside a large feature implementation where it attracts less scrutiny.

## Authorised by Rob, 2026-08-16

**Rob explicitly authorised this change, with a security review gate.** BMA-0003 implementation does not resume until the adversarial review on this task returns clean.

## Why this is a bounded addition and not a new privilege path

- `endpoint-log-batch-v1` has been in the **pinned protocol since the wave 33 cut** — `vectors/valid/endpoint-log-batch-v1.json`, `vectors/invalid/endpoint-log-batch-v1.json`, and generated bindings in Go, Swift and TypeScript. It was always part of the design that was approved; wave 37 did not discover new scope.
- Both allowlists are a **closed enum of exactly three cases** today: `device-authentication-v2`, `device-lifecycle-v1`, `device-enrollment-commitment-v1`, at `Sources/BrewMDMDeviceIdentity/DeviceIdentityKeyProvider.swift:24-26` and `Sources/BrewMDMXPC/RootHelperXPC.swift:263-265`. This adds a fourth.
- **The root helper is already signing-only** — a repo-wide hard constraint. Adding a signing purpose is within its existing remit, not a widening of it. No new mach service, no new XPC surface, no general signing authority.

## Scope boundary

Sites named by the wave 37 resume boundary: `DeviceIdentityKeyProvider.swift`, `BrewMDMDaemonDeviceIdentityKeyProvider.swift` (the daemon exhaustive purpose adapter), `RootHelperXPC.swift` and the root-helper purpose allowlist, plus the `Package.swift` daemon source and composition wiring the endpoint-stream target needs.

**Nothing else.** In particular this task does NOT touch the effective-policy signing path: `effectivePolicySignedFrames` stays 10 and no policy signing or verification code changes. That path is protected and separate.

Do not grant the new purpose any authority the existing three do not have, and do not refactor the purpose mechanism while adding to it — a mechanism change and a boundary change reviewed together are much harder to reason about.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 endpoint-log-batch-v1 is added to the DeviceIdentity purpose enum, the daemon exhaustive adapter and the root-helper allowlist, with no other purpose gaining or losing authority
- [x] #2 The new purpose carries exactly the authority the existing three carry, with no general signing capability and no new XPC or mach surface
- [x] #3 Package.swift daemon source and composition wiring is added for the endpoint-stream target
- [x] #4 effectivePolicySignedFrames remains 10 and no effective-policy signing or verification code is modified
- [x] #5 An adversarial security review of this change alone returns clean before BMA-0003 implementation resumes
- [x] #6 swift test --no-parallel passes and exact-SHA CI is green
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [x] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Wave 38: make only the four-case device-identity purpose addition and the daemon endpoint-stream Package.swift composition wiring named by the task; run focused validation; obtain a security review of this isolated diff; then run the serialized repository gate, commit, push, and verify exact-SHA CI only after a clean verdict.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Wave 38 security review verdict: PASS. The isolated four-insertion product diff keeps both purpose vocabularies closed, uses an exhaustive daemon adapter, changes no XPC method or Mach service, grants the new purpose exactly the existing signing authority, leaves root-helper custody signing-only, and leaves effectivePolicySignedFrames at 10. Non-blocking gap: existing raw-value, XPC round-trip, and private adapter tests do not directly exercise endpointLogBatchV1; root will add focused coverage before the serialized gate.

Wave 38 implementation complete locally. Added endpoint-log-batch-v1 to the two closed signing-purpose enums and the exhaustive daemon adapter, plus direct raw-value, signing delegation, daemon adapter and XPC secure-coding round-trip coverage for the new case. The mandatory security review returned PASS with no blocking finding. effectivePolicySignedFrames remains 10 and no effective-policy, XPC method, Mach service, key custody or protocol pin changed. Focused purpose tests passed; the serialized full swift test --no-parallel and Scripts/check.sh gate both passed with BREWMDM_PROTOCOL_ROOT resolved by Scripts/resolve-protocol-root.sh. Observable-source correction: the task/goal expected a Package.swift edit, but BrewMDMDaemonDeviceIdentityKeyProvider.swift was already included in daemon composition and the endpoint-stream target belongs to BMA-0003; no Package.swift change was necessary or honest.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Landed the fourth closed device-identity signing purpose at ae330f0793a691d343405f10d36b3b21f8588f59. Mandatory security review PASS; focused purpose coverage, swift test --no-parallel, Scripts/check.sh, and exact-SHA CI run 31964223026 all passed. effectivePolicySignedFrames remains 10; no effective-policy, XPC method, Mach service, key-custody, protocol-pin, or Package.swift change was required.
<!-- SECTION:FINAL_SUMMARY:END -->
