---
id: BMA-0029
title: Design immutable per-device prefix provenance and a shared ownership core
status: Parked
assignee: []
created_date: '2026-08-17 09:15'
updated_date: '2026-09-09 17:32'
labels:
  - v2
  - bug
milestone: m-2
dependencies:
  - BMA-0038
type: bug
ordinal: 29000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
The original Wave 41 premise is disproven. The shipped exit-70 ownership-restore and reinstall wedge was fixed and live-proven under BMA-0020 at 9366d704a0ae2addf4158dd49f503641d624dbd2, with bounded OpenDirectory read-back hardening at d5f0ae0bef789a2e680447173fa8c0945337adfd. Current real-script and lifecycle tests cover the repaired ordering and resumable reinstall path; this task must not duplicate that repair.

The remaining work is the cross-platform authority boundary required by BMC-0044 D7 and AC #5: pin one exact Homebrew prefix per device, preserve immutable local provenance for that prefix, and move ownership planning into a shared core without allowing a network request, command argument, environment variable, or mutable pathname to select a privileged traversal target.

This wave commissions design and adversarial review only. Implementation depends on the separately authorised platform/prefix enrollment contract and, after source exists, a signed notarised exact-SHA package for populated-endpoint uninstall/reinstall proof. Package-dependent ACs remain Parked until that build exists.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 The uninstaller completes with exit 0 on an endpoint that has run, proven on a real lab endpoint rather than a fresh one
- [ ] #2 Ownership restore and state clearing are ordered so that a failure in either leaves the endpoint reinstallable rather than silently wedged
- [ ] #3 A reinstall immediately after an uninstall succeeds and enrols, rather than being a silent no-op
- [ ] #4 The failure path is covered by a test that exercises the real uninstaller script, not a reimplementation of its logic
- [ ] #5 The restore path does not assume a hardcoded prefix, so it remains correct once the prefix is pinned per device
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Wave 41: implement the resumable uninstall and real transformed-script failure matrix only after BMA-0003 releases the shared installer/package wiring paths.

Wave 45: replace the stale defect premise with the immutable prefix-provenance/shared-core design; obtain a fresh adversarial design review; do not implement the protocol-dependent or package-dependent stages.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Wave 41 mapping found direct overlap with the still-staged BMA-0003 change in Installer/brewmdm-uninstall, Package.swift, and Packaging/test-package-skeleton.sh. The lifecycle ordering defect is real, but mixing it into the security-blocked endpoint-log index would destroy lane ownership. Concrete resume boundary: after BMA-0003 is either landed or removed from the index, add test-first post-ownership-restore failures for account removal, identity-key removal and state removal; preserve exact-prefix/read-back safety; prove immediate uninstall retry and reinstall with the actual transformed script, then run the serial Swift gate and live endpoint acceptance.

Wave 44 reconciled this task against current source and durable task history before editing. The stated live defect is stale: BMA-0020 records the exact shipped exit-70 wedge fixed and live-proven at 9366d704a0ae2addf4158dd49f503641d624dbd2, with the later bounded OpenDirectory read-back repair at d5f0ae0bef789a2e680447173fa8c0945337adfd. Current BrewMDMInstallLifecycleTests.reinstallRepairsInterruptedUninstall proves that a reinstall after interrupted account removal recreates the service identity and remigrates ownership rather than silently no-oping. Current Installer/test-brewmdm-uninstall.sh transforms and executes the real production script, preserves lifecycle failure before removal, and rejects a deliberately fail-open lifecycle mutant. The full repository gate has repeatedly exercised that harness. Re-implementing ACs #2 and #4 would duplicate an already-landed repair and create a second contract.

The genuine remaining gap is AC #5: ownership core still deliberately binds to /opt/homebrew in DarwinHomebrewOwnershipMigrationSystem and HomebrewOwnershipMigration, while the future Linux contract requires a prefix pinned per device at enrollment. That is not a three-file uninstaller patch. It needs a design that persists an immutable exact prefix in install/enrollment provenance, validates and descriptor-opens it without symlink or traversal ambiguity, threads it through install, restore, uninstall, package generation and reinstall recovery, and defines the shared-core boundary before Linux extraction. Unattended decision: PARK rather than guess this cross-platform authority contract or claim package proof for source that does not exist. Concrete resume boundary: commission and approve the pinned-prefix provenance/shared-core design with exhaustive file ownership; then implement it test-first, dispatch a signed notarised test package from the resulting exact SHA, and prove AC #1 and #3 by real uninstall/reinstall on a populated lab endpoint. The Wave 44 package predates any such code and is not evidence for it.

## Wave 45 immutable prefix-provenance and shared-core design

### Authority and pinning

The privileged traversal target is local device authority, never caller input. A thin platform adapter discovers one candidate through a closed platform policy, opens the candidate root with no-follow directory semantics, and validates the relative `bin/brew` leaf as a regular file beneath that descriptor. It rejects empty or non-absolute UTF-8, NUL, repeated separators, dot components, trailing separators, symlink roots or leaves, mount crossings, and any candidate outside the platform policy. It never accepts a prefix from an API body, command argument, environment variable, policy document, or generic brew executable lookup.

macOS keeps one closed production candidate, `/opt/homebrew`. The future Linux adapter may support a different closed discovery policy, but discovery produces the same opaque validated authority. Shared code never embeds either platform pathname.

The first privileged installation writes a staged prefix provenance record before ownership mutation. Enrollment sends the staged platform and exact prefix as device facts; the server commits them only on first enrollment and thereafter returns only an exact equality decision. Local provenance becomes committed when that enrollment succeeds. Neither side exposes an update operation. A mismatch, replacement, missing server pin, or attempt to enroll the same device identity with another prefix fails before ownership mutation. Changing prefix requires the explicit destructive unenroll/uninstall lifecycle and a new device identity; it is not reconciliation.

### Durable provenance

Use a dedicated root-owned `HomebrewPrefixProvenanceV1` record beside, but not folded into, install-state. The record is bounded and versioned and contains: platform discriminator; exact canonical prefix bytes; the prefix root stable identity (device and inode); the validated relative brew leaf; provenance state `staged` or `committed`; the enrollment/device identity that committed it; and a SHA-256 over the canonical record fields. It contains no credential, owner-supplied path, command, argv, or network authority.

The store has create-if-absent, read, commit-by-exact-match, and remove-after-uninstall operations only. It has no replace operation. Publication uses the existing owner-only directory, exclusive operation lock, temporary regular file, fsync, atomic rename, directory fsync, strict mode/owner/read-back, and explicit ambiguous-publication reconciliation. A staged record can be replayed only byte-for-byte. A committed record can only be read or removed by the terminal uninstall path.

Install-state advances to a new version that stores the provenance digest and stable root identity alongside the ownership snapshot. A legacy macOS v1 record may be upgraded only after independently opening the fixed macOS candidate and proving every stored path and stable identity belongs to that exact root. There is no generic legacy inference and no Linux legacy upgrade.

### Shared-core boundary

The shared ownership core is a pure package with no Darwin, Glibc, filesystem, account-database, package-manager, enrollment, or process APIs. Its authority value is a validated `HomebrewPrefixIdentity` containing platform, opaque provenance digest, stable root identity, and canonical relative components; construction is internal to platform adapters.

Snapshots and restoration plans use relative component arrays rather than absolute path strings. The core validates one root, one regular `bin/brew` leaf, unique entries, bounded depth/cardinality, no empty/dot/slash components, one filesystem identity, stable root identity, and exact provenance-digest equality. It computes migration convergence, stable-topology equality, rollback and post-install restoration ownership. It never opens a path or selects an account.

Thin Darwin and Linux adapters own descriptor-relative traversal and ownership mutation. They open the already validated root once, operate only through `openat`/`fstatat`-style no-follow calls beneath that descriptor, reject mount/device changes and identity substitution, resolve the fixed service account through platform APIs, and independently read back every change. The composition root supplies the opaque validated authority; no public initializer accepts a string path. The root helper remains signing-only and the companion remains read-only: this design adds no signing purpose, root-helper capability, IPC service, or Secure Enclave dependency.

### Lifecycle and failure ordering

Install order is: exclusive installer lock; read or create exact staged provenance; verify its live descriptor identity; commit exact enrollment equality when available; ensure the service account; capture the original relative ownership snapshot; durably write install-state with the same provenance digest; migrate; independently read back. Any mismatch fails before mutation. A failed migration restores through the same still-open authority and retains both provenance and state needed for retry.

Reinstall reads provenance before install-state. It accepts only exact digest, platform, prefix, and stable-root agreement; it never rediscovers and silently replaces authority. Interrupted install and account-removal recovery preserve the current resumable behavior.

Uninstall order is: exclusive lock; read committed provenance and install-state; prove exact digest/root agreement against the live descriptor; stop services; form the restoration plan from relative snapshots; restore and independently read back; remove the service account if installer-created; remove device identity and mutable product state; remove install-state; remove committed prefix provenance last. Failure before the last step preserves the authority needed for an exact retry. Root replacement or prefix disappearance parks cleanup as an explicit fail-closed recovery condition rather than traversing a newly discovered target.

### Acceptance proof for implementation

Test-first implementation must prove: a non-`/opt/homebrew` prefix passes the pure shared core without weakening macOS policy; malformed, symlinked, replaced, cross-device and mount-crossing roots fail before chown; a changed prefix cannot replace staged or committed provenance; publication failure before and after rename reconciles without two authorities; install-state/provenance digest mismatch fails before mutation; reinstall after each lifecycle interruption resumes the same prefix; uninstall restoration includes entries created after migration and removes provenance only after exact read-back; and legacy v1 upgrade is macOS-only and exact-root-bound.

The real transformed uninstaller harness must remain part of the gate. Final package acceptance requires a signed notarised package from the exact implementation SHA and populated macOS 26 and 27 endpoints: record the pinned prefix and root identity, run the endpoint, uninstall with exit 0, prove exact ownership read-back and provenance removal, immediately reinstall and enroll, and prove the prefix is re-pinned without a silent no-op. Linux proof waits for the authorised Linux product and is not substituted by a macOS fixture.

### Dependencies and stopping boundary

The platform discriminator and immutable prefix enrollment equality are protocol/control-plane work in BMC-0044 Phase 2 and are not authorised in Wave 45. The shared-core and local store can be implemented only after that contract is commissioned with exhaustive file ownership. The package-dependent ACs cannot be checked until implementation has an exact signed build. Resume at protocol-authority freeze plus implementation lane ownership, then obtain another security review before package dispatch.

## Wave 45 adversarial design review — BLOCK

Fresh read-only review of the Wave 45 design against the current ownership core, install-state store, lifecycle composition, real installer/uninstaller scripts and BMC-0044 D7 returned BLOCK: Critical 0, High 0, Medium 5, Low 0.

1. Device facts are observational post-enrollment reports and cannot carry authority-grade platform/prefix input. The immutable platform, exact prefix and root-provenance digest must be part of the signed enrollment commitment/receipt transaction.
2. The proposed install/enrollment ordering deadlocks or mutates before equality: root lifecycle currently runs before the daemon can enroll, the service daemon cannot finalize a root-only record, and the signing-only helper signs bounded daemon-selected bytes without validating provenance. A two-phase root prepare, signed enrollment, root finalize/migrate design needs an explicitly authorized principal; making the store service-writable is unsafe.
3. Staged provenance has no exact abort path for uninstall/cancel before enrollment. Every preparation phase needs conditional restoration, account/key cleanup and removal of the staged record last, with interruption tests.
4. Removing install-state before separate provenance destroys the ownership snapshot needed for retry, and the real shell performs fallible cleanup after lifecycle success. A durable teardown-ready terminal journal must span both stores and every shell cleanup boundary before provenance can be removed.
5. A missing or replaced root deadlocks recovery because uninstall cannot traverse it and create-if-absent provenance cannot be repinned. A privileged quarantine/abandon transition must retire the old digest without traversing a replacement, destroy the old device identity and permit new provenance only for a new identity.

False-pass warnings from the review: an authenticated device-facts route is not enrollment authority; a device signature is not root provenance when the helper signs daemon-selected bytes; pure-core alternative-prefix tests do not prove the privileged principal handoff; per-store rename tests do not prove cross-store/full-script teardown; and the current transformed uninstaller harness has no post-lifecycle cleanup-failure case.

Unattended decisions: reject device facts as authority; do not make the provenance store service-writable; do not add a signing purpose or widen the root helper, because Wave 45 expressly prohibits that capability change. A repair/re-review loop cannot resolve the first two findings inside this lane: the signed enrollment fields are separately uncommissioned protocol/control-plane work, and no compliant post-enrollment root finalizer presently exists. The other three state-machine repairs should be frozen in the same revision once that principal exists, not designed around an authority channel that may change.

Concrete resume boundary: commission the signed immutable platform/prefix enrollment contract, then select a root transition principal that preserves the signing-only root-helper invariant (or explicitly amend that invariant in its own authorized security design). Revise the design with exact root-prepare/enrollment/finalize states, staged abort, a teardown journal spanning the lifecycle and real shell, and non-traversing quarantine/abandon under a new device identity; obtain a fresh adversarial PASS before source implementation. Only after implementation has an exact signed notarised build may AC #1 and #3 be proven on populated macOS 26 and 27 endpoints.

Wave 46 landed the BMP-0009 protocol contract at 1b8999d but did not satisfy this task's root-transition prerequisite. The macOS consumer security review BLOCKED C0/H2/M1/L0: enrollment still digests literal {}, performs no descriptor-relative no-follow prefix validation/recheck, and discards platform/prefix instead of persisting immutable local binding state. Unattended decision 3(b) was taken: preserve the signing-only root-helper invariant; do not widen the helper or make the provenance store service-writable. No BMA-0029 source or live endpoint work started. Concrete resume boundary: first land a reviewed macOS enrollment implementation with canonical proposal bytes, stable root identity/recheck and immutable replay equality; then revise the root prepare/finalize, abort, teardown-journal and quarantine design around a compliant principal, obtain a fresh adversarial PASS, and only then implement/package/live-prove populated uninstall/reinstall.

## Wave 47 widened-root design and fresh adversarial review — BLOCK

Wave 47 explicitly authorised widening the existing root helper for this lane only under four conditions: documented, no cross-boundary leak, functionally secure under a fresh review, and narrowest sufficient. A real design document was drafted at docs/immutable-prefix-provenance-root-transitions.md. It reuses the existing named helper and an anonymous daemon-exact one-use listener; keeps containment unable to connect; keeps prefix, network routes and lifecycle transitions root-owned and closed; persists exact completion bytes and idempotency identity before dispatch; and keeps teardown/abandon out of XPC. Secure Enclave was not used, the companion stayed read-only, and no general command, path, filesystem or network surface was added.

The third fresh adversarial review explicitly included the widened privilege boundary and returned BLOCK C0/H2/M2/L0. High: the durable completion replay omits the one-use claim credential required by the current Authorization contract, so daemon-plus-helper restart after ambiguous dispatch cannot replay. High: staged publication does not durably distinguish never-dispatched from may-have-dispatched, so abort can diverge from a server commit. Medium: unused anonymous listeners are not bounded by count/replacement/lifetime. Medium: conclusively expired abort is not defined across restart or clock rollback. Review condition result: documented NOT MET, no cross-boundary leak MET, functionally secure NOT MET, narrowest sufficient MET. Root-only teardown/abandon, no general execution surface and lost-XPC-reply replay without persisting a session bearer were separately verified.

Narrowest reversible decision: do not implement or land the widened helper. The Wave 47 privilege licence expires at run end. Preserve the reviewed design as uncommitted WIP and return the standing signing-only rule for the next wave. Concrete resume boundary: obtain renewed authority; decide whether bounded root-only persistence of the one-use claim credential until terminal completion is acceptable; add a monotonic dispatchMayHaveOccurred fence before network handoff; bound anonymous listener count/replacement/lifetime; define authenticated or reboot-safe expiry proof with fail-closed abort; then obtain a fresh security PASS explicitly covering the privilege change before source implementation.

DESIGN DOCUMENT RELOCATED TO A BRANCH, 2026-08-20 — nothing was landed and nothing was lost. `docs/immutable-prefix-provenance-root-transitions.md`, the 291-line frozen design fenced by waves 50-52, is now committed on the pushed branch `wip/bma-0029-prefix-provenance-design` and `main` is clean. Restore it with `git checkout wip/bma-0029-prefix-provenance-design -- docs/immutable-prefix-provenance-root-transitions.md`.

It moved because it existed only as an untracked file with no backup anywhere. The park is unchanged: the document itself states that implementation requires its own owned lane, tests, a fresh security review and exact-package evidence.

Wave 103 accepted doc-0003 G4 obligation: before implementation, redesign explicit enrollment prepare, dispatch, commit, replay, and abort transitions, naming the principal that owns each durable record. Preserve server-authoritative refusal, immutable provenance, restart-safe ambiguous dispatch, and uninstall or reinstall recovery. No implementation is commissioned in this wave.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Parked in Wave 44 at a corrected design boundary. The exit-70/reinstall wedge and real-script failure harness were already fixed under BMA-0020, so no duplicate source change was made. Resume only after the per-device pinned-prefix provenance and shared ownership-core contract is commissioned; then require a signed exact-SHA package and populated-endpoint uninstall/reinstall proof before checking the remaining ACs.

Wave 45 corrected the task body, wrote the immutable prefix-provenance/shared-core design, and obtained a fresh adversarial review. The review BLOCKED with 5 Medium findings around enrollment authority, the missing root transition principal, staged abort, cross-store/full-script teardown recovery, and vanished-root quarantine. No source or package change landed. Resume at the signed enrollment/root-principal authority freeze and the exact recovery state machines recorded in the notes; package proof remains Parked until reviewed implementation exists.

Wave 47 reached a reviewed root-helper widening design but did not pass its mandatory security gate. Fresh verdict: BLOCK C0/H2/M2/L0; only the no-cross-boundary-leak and narrowest-sufficient conditions were met, while documentation completeness and functional security were not. No source implementation, package, live endpoint mutation or acceptance criterion was attempted. The temporary Wave 47 privilege licence expired without landing. Resume only at the four bounded repairs and a fresh privilege-scoped PASS recorded in the notes.
<!-- SECTION:FINAL_SUMMARY:END -->
