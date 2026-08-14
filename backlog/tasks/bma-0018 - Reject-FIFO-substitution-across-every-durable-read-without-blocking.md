---
id: BMA-0018
title: Reject FIFO substitution across every durable read without blocking
status: Done
assignee: []
created_date: '2026-08-14 15:50'
labels:
  - historical
dependencies: []
ordinal: 18000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
## What was built and why

Nineteen read-only validation `open`/`openat` calls across the daemon, the root-apply job, the
endpoint-update/policy/receipt stores, enrollment/install-state stores, and the Homebrew
ownership-migration system were hardened against FIFO substitution: `O_NONBLOCK` was added to
each. Without it, an attacker (or a raced filesystem state) that substitutes a FIFO at a
validated path before `fstat`/`fstatat` runs causes the open to block indefinitely, because a FIFO
open blocks waiting for a peer writer — in the worst case (the root-apply job) this could hold the
entire privileged apply lock indefinitely, denying availability without touching any authority
boundary.

## Decision: fix is deliberately minimal

Only `O_NONBLOCK` was added to the read-only validation opens; no change was made to the
descriptor/type/custody validation that follows. This is availability hardening only — every fixed
boundary still returns its existing typed rejection once `O_NONBLOCK` is added, not a new error
type or failure taxonomy.

## The trap / vulnerability class (recurring defect class)

Any read-only validation `open`/`openat` that omits `O_NONBLOCK` will **block indefinitely** if a
FIFO is substituted at that path before `fstat` runs. This was found and fixed at four call sites
in the root-apply system (#34), then swept across eight daemon/update-store read-only opens (#35),
then across seven more regular-file validation reads found by a complete `O_RDONLY` call-site sweep
(#36): `BrewMDMEnrollmentBindingStore.read()`, `BrewMDMInstallStateStore.read()`,
`BrewMDMEnrollmentConfiguration.read()`, `DarwinAtomicPolicyTrustStore.readRecord()`,
`HomebrewRemoteOperationJournal.readFileIfPresent()`, `HomebrewContainmentReportLatch.readRecord(...)`
and its temp-record cleanup. #37 then found a TOCTOU variant of the same class in
`DarwinHomebrewOwnershipMigrationSystem.update(...)`: the code validated a snapshot regular-file
leaf with descriptor-relative `fstatat`, but the subsequent `openat` for `.regularFile` flags
omitted `O_NONBLOCK`, so a FIFO swapped in during that interval could block the privileged
migration indefinitely — a race, not a missing-flag-on-a-static-path bug like #34–#36.

**Negative result, explicit sweep boundary (do not re-sweep these):** the #36 sweep deliberately
excluded directory descriptors, write descriptors, `/dev/null`, symlink-descriptor inspection,
locks, and the endpoint-update reads already closed by #34/#35 — those are not vulnerable to this
class or are already covered.

## Test technique (keep this — it proves the block without wedging the suite)

Run the real read boundary on a detached task under a short bounded race; if it times out (proving
the block), release it with a **nonblocking** cleanup writer only on timeout, so a RED test can
never wedge the suite. Two traps were found refining this technique:
- The RED test's own cleanup `open` (used to unblock a timed-out boundary) could itself block under
  a scheduler race — corrected to `O_NONBLOCK` with a monotonic one-second retry bound (#35). Any
  future FIFO-availability regression test written against this pattern should make its cleanup
  writer nonblocking with a bounded retry from the start, not assume a plain blocking `open` is safe
  just because it is "only used for cleanup."
- For the TOCTOU variant (#37), two further traps: (1) the test must wait until the FIFO
  replacement has **actually occurred** before starting its bounded timeout, or the race is not
  proven; (2) on RED timeout the cleanup peer must be opened `O_RDWR | O_NONBLOCK` and **kept open
  until the operation completes** (not closed immediately) — closing it early can strand a reader
  that unblocks slightly late.

After #36, the combined FIFO-regression suite across #34–#36 stood at 15 tests, all passing under
`swift test --no-parallel --filter FIFO`.

## Standing constraint preserved (#37)

The test-only arbitrary-prefix/account/interposition initializer used to prove the TOCTOU race is
module-internal, reachable only via `@testable`, and is never exposed to other production package
targets. The public production initializer still fixes `/opt/homebrew` and the service account —
this issue did not create a general-purpose test seam that could be misused as a production API.

## Traps unrelated to FIFOs, worth keeping

A concurrent read-only `swift test list` command wedged SwiftPM during an earlier gate attempt in
#37 (discarded, no source change lost) — confirms the existing project rule that SwiftPM builds are
a resource mutex, one at a time, including read-only invocations.

## Disagreement in the record (not reconciled)

The #35 landing comment quotes the completing commit SHA as `0d4461da9ee73e5e88885710258a9b8374377ee9`
while the CI-receipt comment on the same issue quotes it as `0d4461d69cc3e66271e0760b3220070986b1df66`.
Both forms are as written on the issue; neither is reconciled here.

Condensed from GitHub issues #34, #35, #36, #37; originals at docs/history/issues/0034.md,
docs/history/issues/0035.md, docs/history/issues/0036.md, docs/history/issues/0037.md.
<!-- SECTION:DESCRIPTION:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Hardened 19 read-only validation opens across the root-apply job, daemon/update-store reads, enrollment/policy/install-state stores, and Homebrew ownership migration against FIFO-substitution availability attacks by adding O_NONBLOCK, and established a bounded-race test technique (reused across the set) that proves the block without ever wedging the suite. Issues #34, #35, #36, #37.
<!-- SECTION:FINAL_SUMMARY:END -->
