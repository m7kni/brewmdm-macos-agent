---
id: BMA-0048
title: Restore CI policy validation for the Swift 6.3 image update
status: Done
assignee: []
created_date: '2026-08-24 09:15'
updated_date: '2026-08-24 13:34'
labels: []
dependencies: []
references:
  - 'https://github.com/m7kni/brewmdm-macos-agent/pull/71'
priority: medium
type: bug
ordinal: 50000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
The Swift 6.3 container update is blocked by a private-dependency CI policy failure. Identify the policy mismatch and preserve the immutable dependency checks while allowing a valid update.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 The private-dependency CI policy passes for pull request 71 or its successor
- [x] #2 The policy still rejects an intentionally invalid private dependency revision
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [x] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Wave 64 landed Swift 6.3 CI image and the matching private-dependency policy update at a6494840ddf9593ffdc2777b0537dbef8d1a1689. The policy mutation suite still rejects an invalid private dependency revision. Complete Scripts/check.sh passed with WAVE64_MACOS_CHECK_RETRY_EXIT=0; Package.resolved retained canonical protocol identity and frozen revisions.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Done in wave 64 at a6494840ddf9593ffdc2777b0537dbef8d1a1689; exact-head CI run 32731568162 succeeded.
<!-- SECTION:FINAL_SUMMARY:END -->
