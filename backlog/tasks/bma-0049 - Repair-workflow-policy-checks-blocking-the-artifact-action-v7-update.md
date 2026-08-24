---
id: BMA-0049
title: Repair workflow policy checks blocking the artifact action v7 update
status: Done
assignee: []
created_date: '2026-08-24 09:15'
updated_date: '2026-08-24 13:34'
labels: []
dependencies: []
references:
  - 'https://github.com/m7kni/brewmdm-macos-agent/pull/69'
priority: medium
type: bug
ordinal: 51000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
The artifact action v7 update is blocked by actionlint rejecting the custom macOS runner label and by the restricted release workflow policy. Restore the intended workflow validation without loosening runner or release constraints.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 Workflow lint accepts the configured macOS runner label
- [x] #2 Restricted release workflow policy passes for pull request 69 or its successor
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [x] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Wave 64 landed the upload-artifact v7 pin and matching workflow-policy/mutation coverage at a6494840ddf9593ffdc2777b0537dbef8d1a1689. Workflow lint and restricted release policy passed. Complete Scripts/check.sh passed with WAVE64_MACOS_CHECK_RETRY_EXIT=0.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Done in wave 64 at a6494840ddf9593ffdc2777b0537dbef8d1a1689; exact-head CI run 32731568162 succeeded.
<!-- SECTION:FINAL_SUMMARY:END -->
