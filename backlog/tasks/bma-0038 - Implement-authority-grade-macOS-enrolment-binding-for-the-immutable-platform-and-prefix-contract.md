---
id: BMA-0038
title: >-
  Implement authority-grade macOS enrolment binding for the immutable platform
  and prefix contract
status: Done
assignee:
  - '@codex'
created_date: '2026-08-18 23:03'
updated_date: '2026-08-19 01:52'
labels:
  - v2
  - security
milestone: m-0
dependencies: []
priority: high
type: feature
ordinal: 40000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
The macOS consumer half of BMP-0009. The protocol contract landed in wave 46 (batched revision 1b8999d) and the fields are carried in the signed enrolment record; the endpoint implementation that makes them AUTHORITY-GRADE does not exist.

## Why this task exists

BMP-0009's acceptance criteria #4, #5 and #6 cannot be satisfied inside the protocol repository - they describe endpoint behaviour. Until 2026-08-19 that work was described only in prose inside BMP-0009's and BMA-0029's implementation notes and had NO owning task. Three separate parked items (BMP-0007 #6, BMP-0009 #4/#5/#6, BMP-0011 #5/#6), plus BMA-0032 and both consumer repins, are all blocked behind work that nothing tracked. This task is that owner.

## What exists now, and why it is not enough

An uncommitted 17-line change in the macos-agent working tree adds platform and homebrewPrefix to the capability envelope and echoes them back. It hardcodes `platform == "macos"` and `homebrewPrefix == "/opt/homebrew"` as literal equality checks. The wave 46 adversarial security review verdict was BLOCK C0/H2/M1/L0:

- the request still binds literal `{}` rather than canonical strict proposal bytes;
- there is no descriptor-relative, no-follow topology validation of the prefix, and no recheck after validation;
- the committed pair is not persisted in immutable local binding state, so nothing refuses a later substitution.

An echo-back of a value the server already sent is not attestation. A literal string comparison is not path validation.

## Boundaries

The root helper does signing only - no command execution, no Homebrew mutation, no new privilege path, no new mach service. Carrying two new fields inside the EXISTING signed enrolment record is not a new signing purpose and is in scope; adding a purpose is not. Never Secure Enclave, no fallback and no OS-version branch.

`/opt/homebrew` remains the only pathname passed to `open` on macOS, with everything below it descriptor-relative. The pinned-at-enrolment prefix must preserve that property per device rather than replacing it with a string compare.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 Enrolment request binds canonical strict proposal bytes, not a literal empty object, and a test proves a request whose proposal digest does not match the canonical encoding is refused
- [x] #2 The Homebrew prefix is validated as an absolute non-symlink path using descriptor-relative no-follow topology validation, with an immediate recheck after validation, and tests prove a relative path, a symlinked path and a path substituted between validation and use are each rejected
- [x] #3 Challenge, body digest and the platform/prefix pair are compared for exact equality against the signed record, exercising the real decoder rather than a permissive double
- [x] #4 The accepted platform/prefix pair is persisted in immutable local binding state, and a test proves a later enrolment or session presenting a different value is refused rather than silently rebinding
- [x] #5 Replay of a previously accepted binding is refused, proven by a test against the real store
- [x] #6 Platform and prefix are read from the signed enrolment record rather than compared against hardcoded literals, and no test double is more permissive than its production counterpart - each double states which production rule it does not enforce
- [x] #7 Scripts/check.sh passes and a fresh adversarial security review returns PASS with no Critical or High findings
- [x] #8 The counted macos-agent protocol repin lands with this change and exact-head CI is green, and the report states which contracts are proven read versus only proven compiled
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [x] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Wave 47 execution plan (2026-08-19):
1. Map the real enrollment proposal, signed-record decoder, prefix topology APIs, and immutable binding-store interfaces; enumerate all production-vs-double rules.
2. Use red-green slices for canonical proposal-digest refusal, descriptor-relative no-follow prefix validation and substitution recheck, exact real-decoder equality, immutable pair persistence, and replay refusal.
3. Run focused Swift tests through the repository package interfaces, then the integrated Scripts/check.sh gate with BREWMDM_PROTOCOL_ROOT.
4. Obtain a fresh adversarial security review of the accumulated Tier 1 implementation; correct and re-review if required.
5. Only after PASS, integrate the counted protocol repin and BMA-0032, verify Package.resolved identity by eye and against HEAD, push, dispatch both normal and manual CI, and record read-versus-compiled proof.
<!-- SECTION:PLAN:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Wave 47 landed authority-grade macOS enrolment binding in eb5ef50a91ab8a1df9b99de4c576aa202fad6614. Fresh adversarial SECURITY review on the final bytes passed C0/H0/M0/L0, covering canonical proposal/digest binding, descriptor-relative no-follow topology validation and repeated rechecks, exact signed pair equality through the real decoder, immutable v3 storage, authenticated v2-to-v3 migration, replay refusal, production-double parity, and the unchanged privilege boundary. An isolated final Scripts/check.sh pass succeeded against protocol 1b8999df67e7f45f3a2b829b042a6509a9a9949d. Exact-head CI run 32206136059 completed success. The macOS consumer demonstrably reads and enforces proposal digest, challenge, platform, Homebrew prefix, completion receipt, immutable binding, and replay contracts; adjacent protocol fields outside these paths are only proven compiled. Counted repin: 37 occurrences across 14 files, zero outgoing-SHA matches, Package.resolved identity exactly protocol.
<!-- SECTION:FINAL_SUMMARY:END -->
