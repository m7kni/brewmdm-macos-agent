---
id: BMA-0037
title: Wire SwiftLint into CI and tighten its thresholds
status: To Do
assignee: []
created_date: '2026-08-18 22:04'
labels: []
dependencies: []
priority: high
ordinal: 39000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
A .swiftlint.yml now exists at the repo root, added so CodeRabbit's SwiftLint analyser has something to apply — before it, this repo's 239 Swift files carried no Swift linting in review and CI ran only actionlint. The config is deliberately loose: thresholds sit above the current p99 so it does not flag several hundred existing files, and layout rules are disabled because there is no Swift formatter. Nothing enforces it yet. Against the tree at the time of writing it yields 213 violations, 54 of them errors.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 ci.yml runs SwiftLint against Sources and Tests using the repo-root .swiftlint.yml
- [ ] #2 The violation count is held at or below its current level, so the job fails on a regression rather than on the existing backlog
- [ ] #3 force_try and force_cast violations in Sources (not Tests) are triaged: each is either fixed or given an explicit swiftlint:disable with a reason
- [ ] #4 A decision is recorded on whether to adopt a Swift formatter; if yes, the disabled layout rules are re-enabled in the same change
- [ ] #5 type_body_length, file_length and line_length thresholds are stepped down as the outliers named in the config header are split up
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->
