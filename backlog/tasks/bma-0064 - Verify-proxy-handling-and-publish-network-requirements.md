---
id: BMA-0064
title: Verify proxy handling and publish network requirements
status: To Do
assignee: []
created_date: '2026-08-24 18:48'
labels:
  - network
  - docs
milestone: m-3
dependencies: []
priority: medium
type: task
ordinal: 66000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Corporate fleets sit behind proxies and egress allowlists, and neither the agent's behaviour nor the required destinations are stated anywhere. Whether the daemon's HTTP transports honour macOS system proxy settings (PAC included) is unverified - and daemons run outside a login session where proxy resolution differs. Verify proxy behaviour empirically for every network path the endpoint uses (control-plane API, endpoint-update downloads, Homebrew's own traffic under agent-invoked operations), fix or add configuration where system settings are not honoured, and publish the network-requirements documentation: every hostname the agent and Homebrew contact, why, and the guidance that cask downloads reach arbitrary vendor hosts so FQDN allowlisting beats IP allowlisting.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 Proxy behaviour is verified per network path with evidence, including PAC, in a daemon context
- [ ] #2 Paths that ignore system proxy settings are fixed or gain documented configuration
- [ ] #3 A published page names every destination and the allowlisting guidance
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->
