---
id: BMA-0039
title: >-
  Release signing fails with codesign 'no identity found' on the persistent
  runner
status: To Do
assignee: []
created_date: '2026-08-19 08:17'
updated_date: '2026-08-19 08:18'
labels:
  - bug
dependencies: []
priority: high
ordinal: 41000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
The restricted release build cannot produce a signed package. Run 32230650008 (2026-08-19, build_variant=test, head d7347136ada95f93a401ffdae48e5a5fde1f6919) failed in 'Build, sign, notarise and staple' with:

    6CFC85F26110798A6C6F16AABA6D1797C4B90D2D: no identity found

That is BREWMDM_APPLICATION_SIGNING_IDENTITY, 'Developer ID Application: M7KNI Ltd (YU65KTP3N8)'.

WHAT THE EVIDENCE RULES OUT. This is not a stale or rotated certificate and not a repository regression:

- 'Install protected signing material' SUCCEEDED and logged '1 certificate imported' followed by '1) 6CFC85F26110798A6C6F16AABA6D1797C4B90D2D "Developer ID Application: M7KNI Ltd (YU65KTP3N8)"  1 valid identities found'. The identity was present and valid at 08:10:31.
- The step re-asserts the keychain search list, unlocks, and greps find-identity for that exact hash immediately before invoking Packaging/build-package.sh. That gate passed; the failure is codesign one second later at 08:10:59.
- build-package.sh passes --keychain "$BREWMDM_SIGNING_KEYCHAIN" explicitly to every codesign, pkgbuild and productbuild call, so this is not search-list resolution.
- release-package.yml is byte-identical in its signing path to the last SUCCESSFUL build (181d09e, 2026-08-18T13:01Z). The only diff between them is the ten protocol pin values. Diffed, not assumed.
- The partition list 'security set-key-partition-list -S apple-tool:,apple:' omits 'codesign:', which is the textbook cause of this exact message -- and it is NOT the cause here. That line is unchanged since the workflow was created (18c8337) and was byte-identical at every previous successful release. A fix that adds 'codesign:' is plausible hardening, not a diagnosis.
- The repository gate and the full build both passed. 'Build complete! (24.03 sec)'.
- No Apple notarisation was consumed: the run died before submission and 'Upload protected package artifacts' never ran.

SO THE REMAINING CAUSE IS THE PERSISTENT RUNNER'S SECURITY SESSION OR KEYCHAIN ACCESS STATE, which is operator-owned (runner configuration). The workflow already carries two mitigations for exactly this class of failure, with comments saying each step is a new security session and that a locked keychain surfaces as 'no identity found' rather than as a lock error. Both mitigations ran and were insufficient, so the mitigations are treating a symptom whose cause has moved.

WHY IT MATTERS BEYOND THE RELEASE. Both lab guests run 0.3.31-wave44.181d09e-test, which predates the authority-grade enrolment binding, so no signed package means no live-endpoint proof of it and no re-enrolment of the stage fleet. This blocks the live half of BMA-0038 and every task downstream of an enrolled endpoint.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 The cause is identified from evidence rather than by adding partition-list entries speculatively; if 'codesign:' is added it is because a run proves it was the cause
- [ ] #2 A test-variant dispatch of release-package.yml completes and uploads a signed, notarised, stapled package, queried by full 40-character run SHA
- [ ] #3 Whatever made this transient is written down: if it is runner state, the workflow either asserts the precondition or fails before spending a build, so the next occurrence is diagnosed in the log rather than re-derived
- [ ] #4 The mitigations already in the step are reviewed against the real cause and either justified or replaced, not merely added to
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Blocks the live-endpoint half of BMA-0038 and any task needing an enrolled endpoint. BMA-0038 itself stays Done -- its acceptance criteria were met by tests and the served contract, and the wave 47 security review PASSed it -- so the dependency is deliberately NOT recorded as BMA-0038 depending on this task. A Done task carrying an open dependency reads as a false state and would be the first thing a later wave tried to reconcile.
<!-- SECTION:NOTES:END -->
