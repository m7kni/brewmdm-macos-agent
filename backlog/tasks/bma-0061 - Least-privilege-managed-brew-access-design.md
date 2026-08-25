---
id: BMA-0061
title: Least-privilege managed brew access design
status: Done
assignee: []
created_date: '2026-08-24 18:48'
updated_date: '2026-08-25 08:05'
labels:
  - security
  - product
milestone: m-3
dependencies: []
priority: high
type: spike
ordinal: 63000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
The category-defining pitch for Homebrew fleet management is not package management - it is letting developers keep brew while the organisation removes local admin. BrewMDM has no answer today: whether a standard (non-admin) user can use brew on a managed Mac is undesigned. Scope the least-privilege story: how standard users get brew CLI access (group-based access control; detecting real human accounts - UID, hidden flags and SecureToken possession are the workable heuristic - versus service accounts); how that interacts with the agent's existing service-account ownership of the prefix and the containment model; what happens on Macs where users remain admins; revocation semantics (the known trap: disabling such a feature must actually revoke granted access). Constraints to design against explicitly: the DDM services-configuration-files surface now manages /etc/sudoers and the shell profiles on managed Macs - anything we write there must detect and defer, not fight; and Homebrew 6 ships as-console-user for MDM-invoked flows - evaluate where it applies. Deliverable: a reviewed design plus sized implementation tasks. No implementation under this spike.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 A reviewed design covers standard-user access mechanics, human-account detection, revocation, and interaction with the existing prefix-ownership and containment model
- [x] #2 The design states its posture toward the DDM-managed sudoers/profile surfaces and toward as-console-user
- [x] #3 Implementation tasks are created and sized from the design
<!-- AC:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
1. Replace the conflicting stash draft with a bounded root-helper action primitive whose only initial action reconciles the fixed access group.
2. Freeze provenance, refusal, replay, rate, blast-radius, human-account, DDM, broker, protocol, and future-MDM attachment contracts in the design.
3. Create four dependency-ordered implementation tasks through Backlog CLI.
4. Validate source premises and internal consistency, then hand the accumulated packet to a fresh independent SECURITY reviewer; do not self-approve.

5. Apply the first independent SECURITY review findings: freeze the linearizable admission/revocation domain, passive-only external-DDM evidence, caller/intent matrix, refusal-layer accounting, complete generated-bound symbols with boot-epoch reset, and enforceable signing/action module isolation; then revalidate and request a new verdict.

6. Apply the second independent SECURITY BLOCK findings: split privileged action admission into two exact intent-specific listeners sharing one serial action domain/store, bound live accepted connections and time to first request before dispatch, make audit-reservation failure explicitly non-durable with conservative recovery, add an independent canonical package-identity byte bound, then revalidate and request another fresh verdict.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Wave 66 independent SECURITY design review: BLOCK H1. The draft assigns creation and ongoing membership/revocation of a real OpenDirectory brewmdm-access group to the non-root daemon, but current OpenDirectory mutation is root-guarded through the install lifecycle. The signing-only root helper and no-new-root-path invariants leave no principal capable of applying policy or account-drift changes, so the proposed revocation contract cannot execute. No acceptance criterion is checked and no design or follow-on task is landed.

WIP preserved unstaged in stash SHA 185c99e857d68cae46fa125d85cab8a45fbe81c2. It has hidden third parent fbf2ebcbcaa9fba2c6ab6a3156d9d3af4f7bf4ea containing exactly the untracked design document and BMA-0061.01 through BMA-0061.04 task files; the ordinary tracked diff contains only this task draft state. Resume by applying, never popping, that SHA after architecture authority chooses one boundary: either explicitly commission a bounded privileged principal for the fixed access-group lifecycle, or reject a real local group and freeze a peer-authenticated logical access cohort that needs no root mutation. Revise the document and task split around that decision, then obtain a fresh independent SECURITY verdict because any correction invalidates the BLOCK review.

ROB DECISION 2026-08-25: BOUNDED PRIVILEGED RECONCILER AUTHORISED, and the scope is deliberately wider than this task's access-group need. Rob's reasoning: future generic MDM capabilities (custom scripts and similar imperative actions) will require privileged execution, so the controlled foundation should be built once, now, rather than bolted on per-feature.

This INVALIDATES the wave 66 BLOCK H1 and it also RE-SCOPES the spike. The deliverable is no longer 'a design for group-based brew access'. It is:
  (a) a design for a BOUNDED PRIVILEGED ACTION PRIMITIVE - a narrow privileged principal with an explicit, enumerated, non-extensible action set, provenance on every invocation, rate and blast-radius limits, and an auditable refusal path; and
  (b) the fixed access-group lifecycle as that primitive's FIRST and only initially-enumerated consumer.

Binding constraints on the redesign:
- The signing-only root helper invariant is being opened DELIBERATELY and under bounds. State precisely what the new privileged surface may do and, more importantly, enumerate what it may never do.
- Secure Enclave remains categorically out of scope. That prohibition is separate and is NOT relaxed by this decision.
- The action set must be enumerated and closed, never a generic 'run this' escape hatch. A future MDM custom-script capability must arrive as a NEW reviewed enumerated action, not by widening this one.
- Design against the DDM services-configuration-files surface as the task description already requires: detect and defer, never fight.
- Cross-repo protocol sizing, provenance and broker resource bounds were all called incomplete by the wave 66 review and must be complete this time.

A fresh independent SECURITY verdict is REQUIRED because the correction invalidates the prior review. Apply, never pop, stash 185c99e857d68cae46fa125d85cab8a45fbe81c2 as the starting draft, then revise around the primitive framing.

Wave 67 redesign prepared from the conflicting stash as specification only; the stash was not applied, popped, dropped or branched. docs/least-privilege-managed-brew-access.md now opens the root helper under one closed initial action, managedAccessGroupReconcileV1, with exact callers, may-do/may-never-do bounds, durable provenance/refusal/replay/rate state, deny-first revocation, bounded broker and protocol sizing, DDM detect-and-defer, an explicit as-console-user rejection, categorical Secure Enclave exclusion, and a separately reviewed future-MDM enum attachment rule. BMA-0061.01 through BMA-0061.04 were created through Backlog CLI as L/L/L/M dependency-ordered slices. Local validation: git diff --check passed; Backlog JSON readback returned four children with expected dependencies, documentation link and 5/6/6/7 acceptance criteria; source premises were checked against root-helper peer admission, the root-guarded OpenDirectory install lifecycle, the install/uninstall-only local containment parser, and current Apple/Homebrew documentation. CodeRabbit and tests were skipped because this lane changed only documentation/tracker records. AC1 remains unproven pending a fresh independent SECURITY verdict; no AC is checked because the artifacts are not yet landed on main.

POST-BLOCK CORRECTION PASS 2026-08-25:
1. One ManagedBrewAdmissionDomain now owns deny-first generation advancement, final live recheck, permit consumption, fixed-operation spawn admission, and mutation-boundary recording under one actor/lock/CAS interval; deterministic revoke-after-check-before-spawn proof is required.
2. Unattended external-DDM evidence is passive BrewMDM-owned asset readback only. No BrewMDM process or conformance harness launches a login shell or executes profile content; effective shell resolution is allowed only as explicitly user-initiated evidence from an already-running user shell.
3. The application caller/intent matrix is closed: the exact daemon at resolved brewmdm UID/GID may request present with a bounded non-empty or empty set; the exact root install-lifecycle peer may request absent only with uninstall trigger and no members; every other combination refuses.
4. OS pre-connection code-signature rejection is distinct from application refusal and creates no action invocation, audit disposition, or rate event. After connection, wrong UID/GID and wrong caller/intent are durably dispositioned and consume rate budget.
5. ManagedBrewAccessRuntimeLimitsV1 now enumerates request/reply, classifier/account, OpenDirectory, SecureToken adapter, bounded GID search, action/broker rate, queue/output, uninstall drain, boot epoch, endpoint status, refusal, and history symbols. Missing, malformed, or changed boot epochs reset persisted monotonic buckets exhausted, never fresh.
6. SwiftPM target isolation is explicit: BrewMDMPrivilegedActionXPC and BrewMDMPrivilegedAction cannot depend on signing custody; only executable composition may depend on both, with separate listeners, interfaces, stores, domains, and test doubles.

VALIDATION 2026-08-25: git diff --check passed. Targeted contradiction searches found no stale BrewMDM-run login-shell probing, ambiguous teardown authority, generic signature-refusal accounting, split final-recheck/spawn domain, fresh boot-epoch allowance, or signing/action dependency path. Backlog JSON readback confirmed BMA-0061.01 through .04 remain To Do under BMA-0061, link docs/least-privilege-managed-brew-access.md, preserve dependencies none / .01 / .02 plus BMA-0046 / .03, sizes L/L/L/M, and unchecked AC counts 6/9/8/10. Stash 185c99e857d68cae46fa125d85cab8a45fbe81c2 remains intact at stash@{0}. CodeRabbit and tests remain skipped because this lane changes documentation/tracker records only. No AC is checked. Fresh independent SECURITY re-review remains required before landing or implementation.

SECOND POST-CORRECTION SECURITY VERDICT 2026-08-25: BLOCK C0/H1/M3/L0.
1. H1 corrected by replacing the ambiguous single action listener with exactly two separately named endpoints: present-v1 has one exact daemon designated requirement and present-only intent; absent-v1 has one exact install-lifecycle designated requirement and absent/uninstall/no-members intent. No disjunctive requirement or PID re-resolution is allowed. Both listeners share one process-wide serial ManagedBrewPrivilegedActionAdmissionDomain and root-owned store.
2. M1 corrected with generated privilegedActionMaximumLiveConnections and privilegedActionHandshakeFirstRequestDeadlineSeconds. A combined listener slot is reserved before service export/dispatch; excess, incomplete-handshake, idle, partial, late and second requests fail closed and release capacity without action-domain construction.
3. M2 corrected by defining audit-unavailable as an exact non-durable reply with durableDisposition=false and no receipt digest. A volatile metric saturates at privilegedActionAuditUnavailableMetricMaximum; no mutation/ordinary dispatch occurs, and store recovery must durably enter deny-only exhausted state for a full action-rate window, including across restart.
4. M3 corrected with independent canonicalPackageIdentityUtf8Bytes enforcement after whole-request bounding and before normalization/copy/lookup/permit construction, plus exact-boundary, maximum-plus-one, multi-byte UTF-8 and canonical readback tests.

REVALIDATION 2026-08-25: tracked git diff --check and untracked-design no-index whitespace check passed. Targeted contradiction searches found no stale single/disjunctive action listener authority, PID identity fallback, old first-request symbol, blanket durable-disposition claim, split broker final-recheck/spawn domain, BrewMDM-run login-shell probing, fresh boot-epoch allowance, or contradictory identity-only-whole-request bound. Backlog JSON readback confirmed BMA-0061.01 through .04 remain To Do under BMA-0061, preserve dependencies none / .01 / .02 plus BMA-0046 / .03, link the design, retain sizes L/L/L/M, and have unchecked AC counts 7/12/9/11. Earlier six corrections remain present. Stash 185c99e857d68cae46fa125d85cab8a45fbe81c2 remains intact at stash@{0}. CodeRabbit and tests remain skipped because this lane changes documentation/tracker records only. No AC is checked. Another fresh independent SECURITY verdict is required before landing or implementation.

FRESH INDEPENDENT SECURITY VERDICT 2026-08-25: PASS C0/H0/M0/L0. The reviewer read the full corrected design and all four child tasks, checked load-bearing claims against the current XPC peer admission, signing identities, OpenDirectory mutation, containment parser and uninstall ordering, and found the bounded contract ready to land. The implementation watchpoint is already frozen in BMA-0061.02/.04: keep the absent-v1 action endpoint alive through uninstall drain and teardown before booting out the root helper.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Parked at SECURITY BLOCK H1 before landing. The design and four sized task drafts are preserved in stash 185c99e857d68cae46fa125d85cab8a45fbe81c2; its third parent exists and contains exactly the five untracked files. Resume only after selecting an executable authority model for access grant/revocation, then revise and re-review from scratch. No source, tests, endpoint, release, protocol, pin or generated artifact changed; CodeRabbit was skipped because the attempted work is documentation/tracker-only.

SUPERSEDED 2026-08-25: Rob authorised the bounded privileged reconciler, invalidating the H1 authority-model BLOCK and the old resume boundary above. Wave 67 rebuilt the design and four child task records from the stash as read-only specification. The current design is ready for a fresh independent SECURITY verdict; it is not yet approved or landed.

SUPERSEDED FINAL RESULT 2026-08-25: the Wave 67 redesign is complete and independently approved at PASS C0/H0/M0/L0. The reviewed design freezes the closed privileged action primitive, its fixed access-group first consumer, DDM/as-console-user posture, Secure Enclave exclusion, future-MDM attachment rule, and four dependency-ordered L/L/L/M implementation tasks. No implementation was performed in this spike; CodeRabbit and tests were skipped because the landed work is documentation and tracker records only.
<!-- SECTION:FINAL_SUMMARY:END -->
