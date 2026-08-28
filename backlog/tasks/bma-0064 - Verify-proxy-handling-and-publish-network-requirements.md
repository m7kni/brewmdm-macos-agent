---
id: BMA-0064
title: Verify proxy handling and publish network requirements
status: Parked
assignee:
  - '@codex'
created_date: '2026-08-24 18:48'
updated_date: '2026-08-28 20:01'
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
- [x] #3 A published page names every destination and the allowlisting guidance
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Wave 71 Lane Q read-only phase: prove or refute daemon-context proxy and PAC behavior for the three transport paths; no uncommissioned proxy fixture or host mutation.

Wave 77 fallback verification: re-run the already-landed transport/documentation regressions and re-check current host proxy/PAC prerequisites read-only. No proxy fixture, endpoint mutation, release, browser, or deploy is authorised; park AC1/AC2 at the exact empirical-harness boundary if prerequisites remain absent.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
PREMISE CONFIRMED, verified 2026-08-25: genuinely unverified today, no proxy configuration override exists. All three HTTP transports construct URLSessionConfiguration.ephemeral with no connectionProxyDictionary handling - Sources/BrewMDMReportingTransport/URLSessionAgentHTTPTransport.swift:708 and Sources/BrewMDMEnrollmentTransport/URLSessionEnrollmentHTTPTransport.swift:96. An ephemeral configuration honours the system proxy dictionary and PAC by default only when running somewhere that has one to read, and this daemon runs as the non-root brewmdm service account outside a login session, which is exactly the case the description flags. Source neither proves nor disproves the behaviour.

NO PROTOCOL CHANGE. Homebrew's own traffic goes through brew's networking via the containment executor and is outside this repo's direct control - verification there is observational.

Release needed: YES for the verification half. AC1 requires evidence in a daemon context, which means the actual launchd-managed daemon behind a real or simulated proxy or PAC. A unit test can exercise configuration construction but cannot prove what a non-login-session daemon resolves for system proxy settings on real macOS. Any code fix is unit-testable once the real behaviour is known.

Wave 67 published the network-destination and allowlisting guide and added transport configuration regressions at af6f0488e1ce1fc12a60978db5675d2aca449526; exact-head CI 32835240003 succeeded. Parked because PAC and proxy resolution were not exercised from the non-login launchd daemon context and therefore no evidence exists yet to decide whether a configuration fix is required. Resume on a released lab endpoint behind controlled direct proxy and PAC fixtures, covering enrollment, agent API and Homebrew traffic.

Wave 70 park: no controlled direct-proxy or PAC fixture was commissioned, so daemon-context proxy behavior could not be exercised even after both endpoints were released. Resume only with an authorized bounded proxy/PAC harness and exclusive endpoint window covering enrollment, agent API, update downloads and Homebrew traffic; current documentation evidence stands.

Wave 71 read-only source/host evidence: all three agent HTTP transports construct URLSessionConfiguration.ephemeral and none assigns connectionProxyDictionary; both hosts currently have no HTTP/HTTPS proxy or PAC configured, so this cannot prove daemon behavior under a configured proxy. No proxy harness or mutation was authorized or attempted. Resume with a separately authorized bounded direct-proxy/PAC harness for control-plane, enrollment/update, and Homebrew traffic in the launchd daemon context.

Wave 71 read-only evidence: all three endpoint HTTP transports use URLSessionConfiguration.ephemeral with no explicit connectionProxyDictionary. Neither macos26 nor macos27 currently has a direct proxy or PAC configured, so daemon-context proxy/PAC behavior could not be observed and no fix can be selected truthfully. No proxy, PAC, profile or host mutation occurred. Resume with a separately authorized controlled direct-proxy and PAC harness covering enrollment, agent API/update downloads and Homebrew traffic under launchd context.

Wave 76 §9.3 disposition: no controlled direct-proxy or PAC fixture is authorised or present, so daemon-context proxy behaviour cannot be exercised truthfully. macos26 is half-uninstalled at BMA-0056 service-account-removal readbackFailed and macos27 remains untouched. Existing published network requirements and source regressions stand. Exact resume requires a separately authorised bounded direct-proxy/PAC harness and an exclusive released-endpoint window covering enrollment, agent API/update downloads and Homebrew traffic.

Wave 77 read-only follow-through, 2026-08-28. Source and documentation remain intact: enrollment and agent transports use ephemeral URLSession configuration without an explicit proxy dictionary, endpoint-update downloads reuse the authenticated agent transport, and docs/network-requirements.md states destinations and proxy/PAC limitations. No additional tests were credited. AC1/AC2 remain parked at the separately authorised direct-proxy and PAC harness boundary under launchd daemon context; no browser, host mutation or proxy fixture was used.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Wave 67: Parked after documentation, source checks and CI. Resume with daemon-context direct-proxy and PAC evidence on a released lab endpoint.

Wave 71: Parked because neither host has proxy/PAC configuration and no harness was authorized; AC1/AC2 remain unproven.
<!-- SECTION:FINAL_SUMMARY:END -->
