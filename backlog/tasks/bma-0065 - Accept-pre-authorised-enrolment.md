---
id: BMA-0065
title: Accept pre-authorised enrolment
status: To Do
assignee: []
created_date: '2026-08-24 18:49'
labels:
  - enrollment
  - security
milestone: m-3
dependencies: []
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
- [ ] #1 A device with a valid pre-authorisation enrols with no human interaction, proven on a lab endpoint
- [ ] #2 Refused authorisations fall back to the interactive flow with a clear user-visible explanation
- [ ] #3 Authorisation material is gone from the endpoint after use and absent from all logs, verified
- [ ] #4 The companion app states the device enrolled under an organisational authorisation
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->
