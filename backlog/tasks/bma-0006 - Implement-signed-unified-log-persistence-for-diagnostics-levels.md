---
id: BMA-0006
title: Implement signed unified-log persistence for diagnostics levels
status: To Do
assignee: []
created_date: '2026-08-14 15:44'
labels:
  - design-approved
  - diagnostics
dependencies: []
references:
  - docs/history/issues/0055.md
ordinal: 6000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
## What this is — a DESIGN issue, now design-approved; implementation is next

This issue owns the design (not yet the implementation) of how a selected diagnostics level causes macOS unified logging to actually **retain** matching records, without widening the daemon's privilege boundary. It follows #42 (source-complete/closed — authenticated diagnostics-level delivery and expiry), which supplies the level but not persistence.

**Every acceptance box on this issue is the *design approval* checklist, and all five are now ticked** (Wave 31 design doc, Wave 33 protocol cut). The issue stays open because ticking the design boxes only unblocks **implementation**, which hasn't started and has no checkboxes of its own yet — that's what this task now tracks.

## The approved design

`docs/unified-log-persistence-design.md` (Wave 31, `2bdb94b`) freezes: idempotent apply/reset, expiry and crash/reboot recovery back to default, uninstall cleanup, a closed-vocabulary failure/observability contract (no free text, no new authority channel), and an on-device proof plan that explicitly distinguishes "forwarded to `Logger.debug`/`Logger.info`" from "persisted and retrievable" — the actual bar this has to clear.

**Decision (Rob, 2026-08-14): approved — a new, bounded, fixed-purpose root LaunchDaemon.** Its only host mutation is a compiler-fixed `log config` invocation over the three existing categories (`daemon`, `containment`, `root-helper`). No `MachServices`, no listener, no network client, no device-key access, no caller-supplied path or argument, no general command execution. It acts only on a signed effective-policy directive it validates independently, and treats invalid/stale/unavailable/replayed/endpoint-mismatched authority as no directive at all.

Why this owner and not a lesser one, so it isn't re-litigated: `log config` requires root and the daemon itself runs as the non-root `brewmdm` account, so there's no unprivileged route. The **root helper stays signing-only** and does not take this (repo-wide hard constraint). `uk.brewmdm.apply` is the endpoint-update apply boundary — combining log configuration with package installation would widen an already-privileged operation. The installer alone can set/remove a default state but can't honour a changing expiry or repair a crash mid-grant, which only a running daemon-adjacent component can.

**Two conditions attached to the approval:**
1. **The launchd identifier must be variant-derived, not literal** — the design's `uk.brewmdm` subsystem and the proposed `uk.brewmdm.unified-log-persistence` label must both derive from the build-variant constant, because production uses `app.brewmdm`. A hard-coded literal becomes a per-endpoint migration later.
2. **The protocol cut had to come first**, and now has: protocol `f4fe5cdc34e95776251a5255013d8d83cedc80ba` (Wave 33) carries the separate signed diagnostics-persistence directive — policy identity, endpoint identity, effective revision, signing-key epoch, absolute expiry, three closed component levels, canonical digest/length, signatures — with stateful conformance vectors proving it refuses stale/expired/revoked/replayed/endpoint-mismatched authority. Both consumers repinned: control-plane `c86d14c2ed99282768250c787dc68a68d8749ca1` (CI `31807240723`, 13/13), macos-agent `a7adf4c2e4848499e0b89c07674cb36d671eb853` (CI `31807240569`, 7/7). This proves generated bindings and compilation only — **neither consumer reads the directive yet.** The existing unsigned diagnostics document remains explicitly unusable as authority for this privileged path.

## Correction to the issue body

The body originally gated this on "#42's resume-boundary handoff". That's now known to be stale — #42 was already completed in Wave 20, and was never actually a blocker for this issue's design work; the body's language has been corrected to name the real prerequisite (the signed directive above), which is now met.

## What's left

No root LaunchDaemon, no host mutation, no package/signing work, and no on-device persistence proof has been attempted. This is genuinely the implementation phase now: build the LaunchDaemon per the frozen design, wire it to validate and act on the signed directive, and prove on a disposable signed endpoint that records are persisted and retrievable — not merely forwarded to the unified-log APIs.

Migrated from GitHub issue #55; full original at docs/history/issues/0055.md.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 Fixed-purpose root LaunchDaemon built and wired per docs/unified-log-persistence-design.md, with launchd label/subsystem derived from the build-variant constant (never a uk.brewmdm literal).
- [ ] #2 The daemon applies and removes unified-log persistence only on a validated signed diagnostics-persistence directive (protocol f4fe5cdc34e95776251a5255013d8d83cedc80ba), treating invalid/stale/unavailable/replayed/endpoint-mismatched authority as no directive.
- [ ] #3 Mutation is idempotent, expiry-bound, and restores default state after crash or reboot, per the frozen design.
- [ ] #4 Failure and current-effective-mode are observable through the closed-vocabulary contract, with no free-text logging and no new authority channel.
- [ ] #5 On-device proof shows records are actually persisted and retrievable in the unified log, not merely forwarded to Logger.debug/Logger.info.
<!-- AC:END -->
