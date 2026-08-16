---
id: BMA-0026
title: >-
  Add the endpoint-log-batch-v1 device signing purpose as a reviewed
  prerequisite
status: To Do
assignee: []
created_date: '2026-08-16 17:45'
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
- [ ] #1 endpoint-log-batch-v1 is added to the DeviceIdentity purpose enum, the daemon exhaustive adapter and the root-helper allowlist, with no other purpose gaining or losing authority
- [ ] #2 The new purpose carries exactly the authority the existing three carry, with no general signing capability and no new XPC or mach surface
- [ ] #3 Package.swift daemon source and composition wiring is added for the endpoint-stream target
- [ ] #4 effectivePolicySignedFrames remains 10 and no effective-policy signing or verification code is modified
- [ ] #5 An adversarial security review of this change alone returns clean before BMA-0003 implementation resumes
- [ ] #6 swift test --no-parallel passes and exact-SHA CI is green
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->
