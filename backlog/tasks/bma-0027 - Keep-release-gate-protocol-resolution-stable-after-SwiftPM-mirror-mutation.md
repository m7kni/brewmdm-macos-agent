---
id: BMA-0027
title: Keep release gate protocol resolution stable after SwiftPM mirror mutation
status: Done
assignee: []
created_date: '2026-08-16 19:07'
updated_date: '2026-08-16 19:56'
labels: []
milestone: wave38
dependencies: []
modified_files:
  - Packaging/test-package-skeleton.sh
  - Packaging/test-package-skeleton-protocol-root.test.sh
  - Scripts/check.sh
  - Scripts/check-ci-policy.sh
priority: high
type: bug
ordinal: 27000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
The manual test-variant release run 31965877843 failed before credential access because the complete repository gate re-resolved the protocol checkout after SwiftPM rewrote the mirrored dependency identity in Package.resolved. Scripts/check.sh had already exported the exact pinned protocol root, but Packaging/test-package-skeleton.sh discarded it and exited silently. Preserve the already-resolved root so test and production release dispatches reach the packaging checks.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 The packaging skeleton uses the validated BREWMDM_PROTOCOL_ROOT when the caller already supplied it
- [x] #2 A regression test reproduces the post-SwiftPM mutated-lockfile condition and proves the packaging skeleton does not re-resolve it
- [x] #3 The complete repository gate passes for both production and test build variants
- [x] #4 An exact-head test-only release dispatch passes the repository gate and reaches the credential boundary
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [x] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
1. Add a focused regression harness that supplies a valid protocol root while making a second resolver call fail. 2. Make the packaging skeleton honor the supplied root with the existing resolver as fallback. 3. Run the focused red/green check and serialized repository gates, then commit, push, and retry one controlled test-only release dispatch.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Run 31965877843 failed before credential access immediately after the test-variant artifact policy. Exact local reproduction showed SwiftPM changed Package.resolved identity from protocol to protocol-a7e05730ce22121150627131c719d79f885b381d; the packaging skeleton then ignored the already-exported BREWMDM_PROTOCOL_ROOT and its second resolver invocation exited 1.

TDD evidence: the new focused protocol-root selection test exited 1 against the original resolver line, then passed after the environment-first fallback. In a fresh detached worktree at 047a2fe with only this patch, Packaging/test-package-skeleton.sh passed under BREWMDM_BUILD_VARIANT=test, and complete Scripts/check.sh gates passed for both production and test variants.

Wave 38 closure evidence:

- Repair landed at `a93f125028fbea0da40d664eb0fa4d3d555584d1`.
- Exact-SHA CI run `31967634426` passed all 7 jobs.
- Controlled test-only release dispatch `31967818739` had `headSha=a93f125028fbea0da40d664eb0fa4d3d555584d1` and passed end to end in 6m54s.
- The release gate passed before credential access; test-only OpenBao custody, Developer ID signing, notarisation, staple, artifact upload and cleanup then passed. The production endpoint-update key step was skipped.
- Artifact `brewmdm-macos-agent-test-a93f125028fbea0da40d664eb0fa4d3d555584d1` was version `0.3.28-wave38.a93f125-test`; its published SHA-256 matched and its provenance bound the exact head and test variant.

This satisfies the exact-head release-dispatch criterion without touching production authority.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Done at a93f125028fbea0da40d664eb0fa4d3d555584d1. The packaging skeleton now preserves the validated caller-supplied protocol root, the mutated-lockfile regression is pinned, both variant gates passed locally, exact-SHA CI run 31967634426 was green, and test-only release run 31967818739 reached and passed the credential/signing/notarisation/upload/cleanup path while production key access stayed skipped.
<!-- SECTION:FINAL_SUMMARY:END -->
