---
id: BMA-0062
title: 'In-place cask upgrades: TCC attribution and the FDA profile'
status: To Do
assignee: []
created_date: '2026-08-24 18:48'
updated_date: '2026-08-25 07:04'
labels:
  - containment
  - docs
milestone: m-3
dependencies: []
priority: high
type: feature
ordinal: 64000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
macOS attributes an elevated file write to the elevation chain rather than to the requesting agent, so App Management permission does not carry across privilege boundaries; without Full Disk Access, Homebrew falls back to delete-and-reinstall for cask upgrades - which macOS treats as an uninstall, destroying the user's Dock position, notification settings and login items. Silent settings loss on every cask upgrade is a trust-destroying defect class. Investigate how our containment executor's cask upgrades behave under TCC on a real installed Mac (the executor runs unprivileged as the service account - the attribution question needs proving, not assuming), then: ship the PPPC configuration profile fleet operators deploy through their device management tooling (granting the necessary AllFiles/AppBundles permissions to the exact signed binary), document the requirement and its why as a public doc page, and surface the grant state as a device fact so the console can flag devices where cask upgrades will degrade.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 Cask-upgrade behaviour under TCC is proven on a real installed Mac and recorded, not inferred
- [ ] #2 A PPPC profile scoped to our signed binaries ships with deployment documentation
- [ ] #3 The permission state is collected as a device fact and visible in the console
- [ ] #4 An in-place cask upgrade preserving app settings is proven live on a lab endpoint with the profile installed
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
SCOPE SPLIT REQUIRED, verified 2026-08-25. AC3 needs a protocol revision and is therefore EXCLUDED from any wave under a no-protocol constraint. DeviceFactsV1.security carries exactly six fields - systemIntegrityProtectionEnabled, fileVaultEnabled, gatekeeperEnabled, firewallEnabled, secureBoot, xprotectVersion (brewmdm-protocol/schema/device-facts.v1.schema.json, mirrored at Sources/BrewMDMInventoryCollector/MacOSDeviceFactsCollector.swift:134-138). None represents FDA or TCC grant state, and the schema's exactObject/inventoryExact validation enumerates the field set explicitly in every generated codec, so a new fact cannot be added without a schema plus codegen change across Go, TypeScript and Swift.

AC1, AC2 and AC4 need no protocol and can proceed: the live-Mac TCC investigation, the PPPC profile artifact and the documentation. Note the console-rendering half of AC3 lives in brewmdm-control-plane regardless; this repo only produces the fact once the protocol carries it.

Also verified: there is NO existing TCC, PPPC or FDA handling anywhere in Sources/ - a repo-wide search for TCC, PPPC, FDA and kTCCService returns only unrelated Keychain matches, and the containment executor's install/uninstall mapping has no TCC-aware branch. This is the most under-built of the current macOS queue and needs a real lab endpoint: TCC attribution across a privilege-elevation boundary is precisely what a mock cannot satisfy.

BMA-0063's TCC/FDA doctor self-check has a hard dependency on this task shipping the detection function first.
<!-- SECTION:NOTES:END -->
