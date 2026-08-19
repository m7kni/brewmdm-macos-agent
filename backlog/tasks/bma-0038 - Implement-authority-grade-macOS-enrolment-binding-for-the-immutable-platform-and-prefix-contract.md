---
id: BMA-0038
title: >-
  Implement authority-grade macOS enrolment binding for the immutable platform
  and prefix contract
status: Done
assignee:
  - '@codex'
created_date: '2026-08-18 23:03'
updated_date: '2026-08-19 11:50'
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

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Live-endpoint state, verified on both guests 2026-08-19 by the assistant main thread:

Both macos26 and macos27 run package uk.brewmdm.agent.test version 0.3.31-wave44.181d09e-test, which predates this task's implementation (landed eb5ef50a91ab8a1df9b99de4c576aa202fad6614). So every claim about this work is currently proven by tests and by the served contract, and NONE of it is proven on a live endpoint.

Neither guest holds enrollment-binding.v3 -- and that is not the same as a clean slate, which is how wave 47's report reads. Both actually hold a STALE enrollment-binding.v2, dated 18 Aug 05:01, from before the stage database was dropped. /var/db/brewmdm on both also holds .enrollment-binding.v3.lock and .policy-trust-state.v2.lock with no v2 trust-state data file, and uk.brewmdm.daemon is running on both (state = running, runs = 1, last exit code = never exited) against a database that no longer knows either endpoint.

BrewMDMEnrollmentBindingStore writes enrollment-binding.v3 and treats enrollment-binding.v2 and .v1 as legacy names, so ABSENCE OF V3 SAYS NOTHING ABOUT V2. A checker that looks only for the current name reports clean while a legacy binding sits there. The legacy-migration path is therefore also unproven against a real v2 file on a real endpoint, which is exactly the state both guests are in and exactly the case worth proving.

Blocked on BMA-0039: a test-variant release dispatch was attempted twice on 2026-08-19 (runs 32230650008 and 32231653070) and the signed package could not be produced, so the agent carrying this work cannot be installed. Resume boundary for the live half: once a signed package exists, install on both guests, remove the stale v2 binding and the trust-state locks, bootstrap, approve the newest claim by createdAt, activate the policy BEFORE expecting convergence, and prove the platform/prefix commitment is read from the signed record on a live endpoint rather than from a test double.

PACKAGE READY FOR THE LIVE PROOF, 2026-08-19. Do not rebuild it -- re-download it.

  gh run download 32242925176 -R m7kni/brewmdm-macos-agent

  artifact  brewmdm-macos-agent-test-dfe996d3a4db28e6158d7a50385c115130e59c41
  file      BrewMDM-0.3.32-wave47.dfe996d-test.pkg  (16 MB, identifier uk.brewmdm.agent.test)
  sha256    d59bd7d7ff925b0f9ca7e95c28bf0669e5e958620f9b6298f51543e63f0816f7
  built at  dfe996d3a4db28e6158d7a50385c115130e59c41, which CONTAINS this task's implementation
            (eb5ef50a91ab8a1df9b99de4c576aa202fad6614 is an ancestor)

Verified locally already: declared and actual sha256 match, 'xcrun stapler validate' passes, pkgutil reports 'signed by a developer certificate issued by Apple for distribution' and 'trusted by the Apple notary service' under Developer ID Installer: M7KNI Ltd (YU65KTP3N8). Re-verify the digest after download; do not re-verify by rebuilding, which costs an Apple notarisation.

The endpoints run 0.3.31-wave44.181d09e-test, so this is a genuine forward upgrade. Both still hold the stale enrollment-binding.v2 described above, and the daemon is running against a database that no longer knows them.

REMAINING SEQUENCE, per doc-0002's re-enrolment specifics:
1. Copy the .pkg to each guest and 'installer -pkg ... -target /' as root. Hand-install; do NOT try to exercise the endpoint-update path, which would need the manifest and a server-side release.
2. Bootout the daemon, remove enrollment-binding.v2 AND v3 AND v1 plus policy-trust-state.v2 and every .tmp/.lock sibling in /var/db/brewmdm, then bootstrap.
3. Approve the NEWEST claim by createdAt -- claims expire in 10 minutes and a restart mints a new one.
4. ACTIVATE THE POLICY BEFORE EXPECTING CONVERGENCE. Enrolling into a policy-less instance wedges both endpoints on policy-trust-unavailable until the daemon is restarted after a baseline exists. Policy activation requires the 'required' array or it returns a bare invalid-request.
5. Owner API header contracts, each returning a bare 400/401 with no explanation: double-submit X-CSRF-Token equal to the __Host-brewmdm-csrf cookie INCLUDING on GET; the enrolment claim LIST route rejects any Content-Type header at all; enrolment routes need Idempotency-Key of at least 16 characters while owner endpoint-update routes REJECT it.
6. The proof this task actually needs: that the platform and Homebrew-prefix commitment is read from the SIGNED RECORD on a live endpoint, not from literals and not from a test double. Record the endpoint ids -- a drop orphaned every earlier one, so any id in older notes is stale.

Stage is at control-plane 7ead1ca3a9792327a255cd535d125f71b5195587 and verifies clean; it already carries the control-plane half of this contract.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Wave 47 landed authority-grade macOS enrolment binding in eb5ef50a91ab8a1df9b99de4c576aa202fad6614. Fresh adversarial SECURITY review on the final bytes passed C0/H0/M0/L0, covering canonical proposal/digest binding, descriptor-relative no-follow topology validation and repeated rechecks, exact signed pair equality through the real decoder, immutable v3 storage, authenticated v2-to-v3 migration, replay refusal, production-double parity, and the unchanged privilege boundary. An isolated final Scripts/check.sh pass succeeded against protocol 1b8999df67e7f45f3a2b829b042a6509a9a9949d. Exact-head CI run 32206136059 completed success. The macOS consumer demonstrably reads and enforces proposal digest, challenge, platform, Homebrew prefix, completion receipt, immutable binding, and replay contracts; adjacent protocol fields outside these paths are only proven compiled. Counted repin: 37 occurrences across 14 files, zero outgoing-SHA matches, Package.resolved identity exactly protocol.
<!-- SECTION:FINAL_SUMMARY:END -->
