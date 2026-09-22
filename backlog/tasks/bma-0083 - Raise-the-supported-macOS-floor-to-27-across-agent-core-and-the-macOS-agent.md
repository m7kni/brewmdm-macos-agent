---
id: BMA-0083
title: Raise the supported macOS floor to 27 across agent-core and the macOS agent
status: Done
assignee:
  - '@codex'
created_date: '2026-09-21 16:15'
updated_date: '2026-09-22 11:34'
labels:
  - platform
dependencies: []
priority: high
ordinal: 90000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
macOS 27 is the BrewMDM product floor. The shared Swift core and macOS agent still declare macOS 26, so the immutable protocol to agent-core to product pin chain needs a dedicated follow-up rather than an in-wave manifest edit.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 Both Package.swift files declare .macOS("27.0") through the frozen pin order, with agent-core tagged first.
- [x] #2 Availability checks and fallbacks for macOS 26 are removed and each removal is listed.
- [x] #3 The installer and package refuse macOS earlier than 27 with a clear message.
- [x] #4 CI and the release workflow build and test on macOS 27 only.
- [x] #5 The control plane refuses or flags enrolment from macOS earlier than 27, with the chosen behaviour recorded on BMC-0118.
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [x] #1 just check
- [x] #2 just --fmt --check
<!-- DOD:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Decision MM (Rob, 2026-09-21): macOS 27 is the product floor. This pin-chain task is not commissioned for implementation in wave134.

Wave137 launch, Rob decisions YY-HHH, 2026-09-22: commissioned under goal revision 1, SHA-256 63062bb39548edacfc9b054ac739c3ad3f9d0f8d292505dbc18e33b0268a7f16. Relevant frozen decisions, lane route, attempt cap, test release slot and no-production boundary apply exactly as goal section 1.

Wave137 completion, 2026-09-22: the frozen pin order landed agent-core eef5ace62a0368fc5972451cffca79aa38cd6c63 first, exact-head CI 35673618521 green, then immutable v0.1.10 (peeled commit eef5ace6), followed by macos-agent 4e92d737deec012afc7ce8dbd3d09d613472e888, exact-head CI 35692070081 green. Both manifests now declare macOS 27 and the product pins core v0.1.10. The one source fallback removed was MacOSHostSupport accepting the closed 26...27 range; it now accepts 27 or later, with its tests updated. Installer preinstall rejects earlier hosts with the clear message BrewMDM requires macOS 27 or later; CI and release-package jobs assert the floor. Control-plane 0d1f3416 plus fixture correction d16096bb flags enrolled devices below 27; exact-head CI 35694974639 is green. R2 run 35696178858 produced notarised/stapled test package 0.3.57-wave137.4e92d73-test, SHA-256 197b7e022622e4bdbb59979c00b2517249f76de861592cad18e6b874f0590453. Live macos26 26.6.2 install refused with the expected message and left its receipt/application/doctor unchanged; macos27 27.0 installed successfully and reports the new receipt/application version. just --fmt --check, just check, release validation and exact-head CI passed.

Wave138 correction required by decision LLL, 2026-09-22: R2 installed on macos27 but broke its previously working enrolment. It did not preserve the live state. BMA-0083 remains Done because the macOS 27 floor behavior itself is proven; resolution of the upgrade regression is tracked on BMA-0065.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Wave137: raised the agent-core and macOS-agent product floor to macOS 27 through the frozen pin chain, enforced the floor in source, installer, CI, release workflow and control-plane enrolment projection, and proved the exact notarised package refuses macOS 26 while installing on macOS 27.
<!-- SECTION:FINAL_SUMMARY:END -->
