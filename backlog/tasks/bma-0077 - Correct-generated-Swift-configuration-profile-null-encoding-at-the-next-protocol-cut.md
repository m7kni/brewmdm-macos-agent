---
id: BMA-0077
title: >-
  Correct generated Swift configuration-profile null encoding at the next
  protocol cut
status: To Do
assignee: []
created_date: '2026-09-06 13:53'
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
- [ ] #1 Generated Swift encoding emits explicit JSON null for nullable configuration profile fields while preserving absent versus empty configurationProfiles.
- [ ] #2 The next authorized protocol and core releases carry the correction and both products pass their pin contracts.
- [ ] #3 The agent workaround is removed only after a regression proves strict device-facts round-trip compatibility.
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 just check
- [ ] #2 just --fmt --check
<!-- DOD:END -->
