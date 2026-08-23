---
id: BMA-0007
title: Freeze custom-attribute script execution design; await its own protocol cut
status: Parked
assignee: []
created_date: '2026-08-14 15:44'
updated_date: '2026-08-23 22:16'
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

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
## Decision 2026-08-14 (Rob): SCHEDULE its own reviewed cut. Confirmed, not reversed.

Offered three ways: `schedule` its own later protocol revision after independent review, `park` indefinitely, or `fold it into the next revision now`. **Rob chose schedule**, which confirms the exclusion rather than reversing it.

This matters because of what happened immediately before. Asked to put "all pending protocol changes that need a cut" into the 2026-08-14 revision, the assistant **deliberately excluded this one and flagged the exclusion** rather than acting on the literal wording — on the grounds that Rob's own recorded decision that same day kept script authority in its own cut, and that acceptance criterion #1 requires his explicit sign-off before any code lands. Rob then confirmed the exclusion when it was put to him directly. **A future session should read the broad instruction and this confirmation together: 'all pending cuts' did not include this one.**

What the cut still waits on, unchanged: an independent review of the **authority, replay and revocation model**, then Rob's explicit sign-off recorded against acceptance criterion #1. The design itself is frozen at `docs/custom-attribute-script-execution-design.md` (wave 31, `2bdb94b`) and is not the blocker.

**Never fold this into a convenience repin.** It is signed remote script execution on managed endpoints — signer lineage, key epoch, revocation semantics, replay and conflict rules, and a full limits file, six frozen items. That is the reason it is separate, and it has now survived being questioned twice.

Wave 62 premise and tracker-hygiene validation: the script-authority-specific protocol cut still does not exist, `docs/custom-attribute-script-execution-design.md` remains present, and no endpoint script execution source was found. The actionable repository names are now `m7kni/brewmdm-protocol` and `m7kni/brewmdm-macos-agent`; older `brewmdm/...` strings in the task record describe the pre-rename historical decision and are not current coordinates. The existing resume boundary remains correct.
<!-- SECTION:NOTES:END -->
