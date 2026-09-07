---
id: BMA-0077
title: >-
  Correct generated Swift configuration-profile null encoding at the next
  protocol cut
status: Done
assignee:
  - '@codex'
created_date: '2026-09-06 13:53'
updated_date: '2026-09-07 19:33'
labels: []
dependencies: []
references:
  - Sources/BrewMDMReportingTransport/DeviceFactsReportClient.swift
priority: medium
type: bug
ordinal: 84000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Wave94 found that the pinned Swift Codable encoder omits nil profile metadata while the strict device-facts decoder requires all six configuration profile keys. The macos-agent DeviceFactsWireEncoder currently materializes null for the three nullable fields and validates the resulting bounded payload. Correct the generator in brewmdm-protocol during the next authorized protocol cut, publish agent-core and repin products in the documented order, then remove the agent workaround only when equivalent wire regression evidence passes. Wave94 explicitly authorizes no protocol cut or repin.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 Generated Swift encoding emits explicit JSON null for nullable configuration profile fields while preserving absent versus empty configurationProfiles.
- [x] #2 The next authorized protocol and core releases carry the correction and both products pass their pin contracts.
- [x] #3 The agent workaround is removed only after a regression proves strict device-facts round-trip compatibility.
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [x] #1 just check
- [x] #2 just --fmt --check
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Wave 97 lane E: shipping-path Swift wire regression with nil members and strict Go decoder proof, retain discriminating red/green, then remove redundant null rematerialization.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Main thread 2026-09-07 cut the protocol correction Rob authorised, and widened its scope with a reason.

Protocol 0cd98ba changes scripts/generate-device-inventory.mjs so the generated Swift emits an explicit encode(to:) rather than relying on the synthesised encoder, which omits a nil optional instead of writing null. AC1 and AC2 are closed: the generated encoding emits null for the required-and-nullable members, absent versus empty configurationProfiles is preserved by encodeIfPresent, and agent-core v0.1.7 (7cf7ecb) plus this repo's repin (6b1b0b7) both pass their pin contracts.

Scope was widened deliberately. This task names configuration profiles because that is where wave 94 saw the rejection, but go/protocol/device_inventory.go uses exactObject for hardware, runtime and security too, so every required-and-nullable member in those structures had the identical latent defect. Shipping a fix that left three sibling structures broken, in a cut that repins four repositories, was not defensible. The correction now covers ConfigurationProfileV1, DeviceHardwareV1, DeviceRuntimeV1, DeviceSecurityV1 and HomebrewFormulaIdentityV1. DeviceFactsV1.configurationProfiles and DeviceSecurityV1.daemonPrivacyGrants are genuinely optional and keep being omitted, so absent and null stay distinct; the generator uses encodeIfPresent for exactly those two.

Red before green, captured with the generated encode forced back to encodeIfPresent for one member:
  XCTAssertTrue failed - configurationProfiles.displayName
  XCTAssertEqual failed: threw error "invalidRecord"
The second line is the wave 94 rejection reproduced from a fixture.

AC3 stays unchecked and is this repo's work. Sources/BrewMDMReportingTransport/DeviceFactsReportClient.swift still re-materialises the three profile members by hand through JSONSerialization in DeviceFactsWireEncoder. Removing it needs a wire regression that encodes a real DeviceFactsV1 with nil members through the shipping path and proves the control plane's strict decoder accepts it. Until that exists the workaround is harmless duplication, and removing it on the strength of the protocol test alone would be exactly the false pass the operating model warns about: the protocol test exercises the protocol package, not this product's transport.

Wave97 AC3 is proved through the actual DeviceFactsReportClient transport. With the pre-cut generated Swift contract in isolated retained worktrees, the nil-member regression fails with invalidFacts before send. The current protocol/core pins emit a 770-byte payload, SHA256 5e0177b8fd3afe2d0a15b60d6a3450aa77118e6c7e92ce6eba7e7931ede3928a, accepted by the pinned control-plane strict Go decoder. DeviceFactsWireEncoder now uses JSONEncoder directly with the existing size bound and decode-before-send check. This is shipping-path source and cross-language byte proof, not a live device or deployed-agent proof. Canonical pins are unchanged. Evidence: control-plane codex/wave97-lane-e-evidence.md and wave97-root-swift-wire-go-decoder.log. Root complete just check exited0, including formatting, tests, release build, variant and packaging checks; CodeRabbit completed with zero findings. An unchanged shutdown timing test failed once, passed unchanged in isolation, then passed in this full rerun; no unrelated test was changed. Exact-head CI follows this source commit.

Wave 98 live proof supplements existing AC3 without adding a criterion. Existing test release 0.3.53-wave98.a6fe293-test, run 34143775973, floor 400, package digest ec36e246dcc7a8a472bd5e6b9105268aefae886b08a97241aa4a3045f5483057 verified from its own sidecar, was installed on macos26 then macos27. Baselines before either restart: macos26 03498fc7-9503-4842-9b7e-0ce61d286d1b; macos27 18b9c494-dc79-4ebd-a32a-c95386f73352. Both daemons were explicitly restarted after installer reload. Stage strict decoder accepted fresh macos26 facts 9f32ea16-096f-42a0-877f-b4a52cc297a0 at 19:16:41.150154Z, collected 19:16:38Z, with organization null inside the enrolment profile and FDA granted. Fresh macos27 facts 0acb0d45-b69c-46d4-a205-aafe6893a6ed accepted 19:17:18.229493Z, collected 19:17:14Z, contain configurationProfiles null and FDA undetermined. macos26 proves a live nullable profile member; macos27 proves fresh report acceptance only. Evidence: control-plane codex/wave98-package-baseline-observations.json, wave98-both-package-facts.json and both package-install logs. No new release was dispatched.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Wave97 AC3 is proved through the actual DeviceFactsReportClient transport. With the pre-cut generated Swift contract in isolated retained worktrees, the nil-member regression fails with invalidFacts before send. The current protocol/core pins emit a 770-byte payload, SHA256 5e0177b8fd3afe2d0a15b60d6a3450aa77118e6c7e92ce6eba7e7931ede3928a, accepted by the pinned control-plane strict Go decoder. DeviceFactsWireEncoder now uses JSONEncoder directly with the existing size bound and decode-before-send check. This is shipping-path source and cross-language byte proof, not a live device or deployed-agent proof. Canonical pins are unchanged. Evidence: control-plane codex/wave97-lane-e-evidence.md and wave97-root-swift-wire-go-decoder.log. Root complete just check exited0, including formatting, tests, release build, variant and packaging checks; CodeRabbit completed with zero findings. An unchanged shutdown timing test failed once, passed unchanged in isolation, then passed in this full rerun; no unrelated test was changed. Exact-head CI follows this source commit.
<!-- SECTION:FINAL_SUMMARY:END -->
