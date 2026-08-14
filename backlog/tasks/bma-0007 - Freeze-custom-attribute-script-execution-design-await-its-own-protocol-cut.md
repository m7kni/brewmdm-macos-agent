---
id: BMA-0007
title: Freeze custom-attribute script execution design; await its own protocol cut
status: Parked
assignee: []
created_date: '2026-08-14 15:44'
labels:
  - design
  - script-execution
dependencies: []
references:
  - docs/history/issues/0056.md
ordinal: 7000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
## What this is — a DESIGN issue: approved in direction, explicitly NOT scheduled for implementation

Design (not implementation) of endpoint script execution for custom attributes, kept separate from the Wave 17 definition/value channel — that protocol channel carries data only, nothing in it is executable. Script content is authority-bearing (unlike the unsigned diagnostics document) and must therefore be signed. Execution stays in the daemon's existing **non-root** context; it must never reach the root helper (which stays signing-only, repo-wide hard constraint) or any other privileged path. Attribute values remain inert data and must never become identifiers, paths, commands, or inputs to trust/policy/admission/authorization decisions.

## The design is frozen and accepted

`docs/custom-attribute-script-execution-design.md` (Wave 31, `2bdb94b`) freezes: execution as a non-root child of the daemon with no root helper, no XPC, no new service; **structural** network denial that refuses to run at all if the sandbox gate can't be created and verified (not a convention in script prose); no inherited credential/session/policy/enrolment/device-key material; acceptance only when signature, purpose, device binding, temporal validity, revision, content digest **and** revocation state all hold; durable once-only execution/result state; bounded runtime/output with truncation; and result provenance/failure reporting.

**Decision (Rob, 2026-08-14): the design's non-negotiable properties are accepted as written — but this does NOT ship in the next protocol revision.** The next cut is the observability batch (macos-agent#43, macos-agent#42, control-plane#57, macos-agent#55's diagnostics directive). Script authority takes its **own, later, subsequent cut.**

Why, recorded so it isn't re-litigated: this is signed remote script execution on managed endpoints — by a wide margin the largest and highest-risk contract surface in the queue (signer lineage, key epoch, revocation semantics, replay/conflict rules, and a full limits file — six frozen items). Bundling it with the observability batch would make one protocol revision carry three separate risk profiles, and would hold the comparatively low-risk endpoint-log-streaming work behind a script-execution security review it doesn't need.

## What's blocking, and the resume boundary

**No implementation before a protocol revision scoped specifically for script authority is cut and both consumers (`brewmdm/protocol`, `brewmdm/macos-agent`) are repinned.** That revision is not yet scheduled — it comes after the current observability batch (macos-agent#43 + #55, already cut at protocol `f4fe5cdc34e95776251a5255013d8d83cedc80ba`). **Resume when:** a script-authority-specific protocol revision is scoped, cut and both consumers repin it. **First action then:** implement per the frozen design doc, with Rob's explicit sign-off on the signature/replay/revocation model recorded against this task's approval item before any code lands.

Migrated from GitHub issue #56; full original at docs/history/issues/0056.md.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 Signed authority and replay/revocation model approved by Rob.
- [ ] #2 Protocol value-channel semantics remain unchanged.
- [ ] #3 Approved resume boundary recorded before implementation starts.
<!-- AC:END -->
