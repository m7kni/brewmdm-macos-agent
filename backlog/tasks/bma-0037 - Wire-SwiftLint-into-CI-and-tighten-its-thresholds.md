---
id: BMA-0037
title: Wire SwiftLint into CI and tighten its thresholds
status: Done
assignee: []
created_date: '2026-08-18 22:04'
updated_date: '2026-08-19 07:26'
labels: []
dependencies:
  - BMA-0030
priority: high
ordinal: 39000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
A .swiftlint.yml now exists at the repo root, added so CodeRabbit's SwiftLint analyser has something to apply — before it, this repo's 239 Swift files carried no Swift linting in review and CI ran only actionlint. The config is deliberately loose: thresholds sit above the current p99 so it does not flag several hundred existing files, and layout rules are disabled because there is no Swift formatter. Nothing enforces it yet. Against the tree at the time of writing it yields 213 violations, 54 of them errors.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 ci.yml runs SwiftLint against Sources and Tests using the repo-root .swiftlint.yml
- [x] #2 The violation count is held at or below its current level, so the job fails on a regression rather than on the existing backlog
- [x] #3 force_try and force_cast violations in Sources (not Tests) are triaged: each is either fixed or given an explicit swiftlint:disable with a reason
- [x] #4 A decision is recorded on whether to adopt a Swift formatter; if yes, the disabled layout rules are re-enabled in the same change
- [x] #5 type_body_length, file_length and line_length thresholds are stepped down as the outliers named in the config header are split up
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [x] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
## Wave 47 implementation and proof

Landed with BMA-0030 at 6f963a78ffe7df5e50021a94d4bda95484bf307d. The installer CI job runs SwiftLint over Sources and Tests with .swiftlint.yml and enforces a measured ceiling of 234 violations. The current run is at that ceiling; future increases fail. The source force sites were individually inspected: the optional original entry force unwrap and the DaemonStatusXPC try! were replaced with explicit safe control flow, and no try! or as! remains in Sources.

A formatter was deliberately deferred: adopting one would create a broad unrelated rewrite, so the documented layout-rule exclusions remain. line_length, file_length, type_body_length, function_body_length and cyclomatic_complexity warning/error thresholds were stepped down while keeping named outliers visible in the config header. The isolated full Scripts/check.sh gate passed and exact-head CI run 32208341241 completed success, including the installer SwiftLint step. CodeRabbit completed on the combined Tier 2 source/workflow diff using the m7kni plan; its sole minor finding concerned an adjacent comment and was clarified.

Wave 47 dependency reconciliation encoded the same-board prerequisite already stated by this task: BMA-0030 Linux-neutral CI had to land and remain green before SwiftLint integration shared the workflow lane.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Wave 47 wired SwiftLint into required CI at a measured 234-violation ceiling, removed the remaining force_try/force-unwrapping sites in Sources, recorded the formatter deferral, tightened the named thresholds, and landed at 6f963a78ffe7df5e50021a94d4bda95484bf307d. Full local gate and exact-head CI 32208341241 passed.
<!-- SECTION:FINAL_SUMMARY:END -->
