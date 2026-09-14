---
id: BMA-0082
title: Skip macOS CI runners for documentation-only pushes
status: Done
assignee:
  - '@codex'
created_date: '2026-09-14 12:56'
updated_date: '2026-09-14 13:35'
labels: []
dependencies: []
type: chore
ordinal: 89000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Tracker and documentation sync pushes currently allocate the macOS CI pool despite changing no executable input. Wave 115 D5 commissions a push-only path filter while preserving pull-request check behavior.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 Pushes changing only backlog or docs paths are excluded; pull_request trigger is unchanged
- [x] #2 Actionlint and the repository CI policy script pass
- [x] #3 The landing workflow-change commit has successful exact-head CI with the ordinary jobs executed
<!-- AC:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Wave 115: source commit 3fcd70cf3b9c51f80c41a216abfe8bda29cf0c2c changes only push paths-ignore for backlog and docs. Pull-request trigger unchanged. Actionlint, policy and full local just check passed. Independent REVIEW ACCEPT. CodeRabbit skipped for declarative CI YAML change. Exact-head CI34847339680 succeeded with every job successful, none skipped.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Documentation-only pushes now skip the macOS-agent CI workflow. The workflow-changing landing commit ran the full job set successfully at 3fcd70cf3b9c51f80c41a216abfe8bda29cf0c2c.
<!-- SECTION:FINAL_SUMMARY:END -->
