---
id: BMA-0083
title: Raise the supported macOS floor to 27 across agent-core and the macOS agent
status: In Progress
assignee:
  - '@codex'
created_date: '2026-09-21 16:15'
updated_date: '2026-09-22 00:20'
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
- [ ] #1 Both Package.swift files declare .macOS("27.0") through the frozen pin order, with agent-core tagged first.
- [ ] #2 Availability checks and fallbacks for macOS 26 are removed and each removal is listed.
- [ ] #3 The installer and package refuse macOS earlier than 27 with a clear message.
- [ ] #4 CI and the release workflow build and test on macOS 27 only.
- [ ] #5 The control plane refuses or flags enrolment from macOS earlier than 27, with the chosen behaviour recorded on BMC-0118.
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 just check
- [ ] #2 just --fmt --check
<!-- DOD:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Decision MM (Rob, 2026-09-21): macOS 27 is the product floor. This pin-chain task is not commissioned for implementation in wave134.

Wave137 launch, Rob decisions YY-HHH, 2026-09-22: commissioned under goal revision 1, SHA-256 63062bb39548edacfc9b054ac739c3ad3f9d0f8d292505dbc18e33b0268a7f16. Relevant frozen decisions, lane route, attempt cap, test release slot and no-production boundary apply exactly as goal section 1.
<!-- SECTION:NOTES:END -->
