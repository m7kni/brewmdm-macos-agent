---
id: BMA-0062
title: 'In-place cask upgrades: TCC attribution and the FDA profile'
status: To Do
assignee: []
created_date: '2026-08-24 18:48'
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
