---
id: BMA-0072
title: >-
  The daemon leaves a stale observation socket file behind, and its presence is
  read as proof of a listener
status: In Progress
assignee:
  - '@codex'
created_date: '2026-08-28 21:31'
updated_date: '2026-08-28 22:45'
labels:
  - agent
  - daemon
  - diagnostics
dependencies: []
priority: medium
ordinal: 79000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
A unix socket pathname can survive the process that bound it. The daemon uses /private/var/db/brewmdm-runtime/command-observation.v1.sock, but pathname existence is never listener evidence; only a live descriptor read-back such as sudo lsof -U establishes that the daemon owns the socket.

Live on macos27, 2026-08-28: the pathname was dated 27 Aug 13:24, the running daemon started 04:07 on 28 Aug, and sudo lsof -U showed nothing bound to that path. The pathname was an orphan from an earlier run.

This is not cosmetic. Three consecutive waves treated pathname existence as listener proof and built a false causal chain. Bind recovery must replace only a proven stale socket, clean shutdown must unlink only the pathname bound by that socket instance, and live proof must use descriptor ownership rather than ls.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 A daemon shutdown leaves neither a listener row nor its owned socket pathname behind
- [ ] #2 A daemon start binds successfully when a stale socket pathname from a previous run is present, without unlinking another live listener
- [ ] #3 On a lab host, sudo lsof -U proves no listener after stop, the daemon PID owns the socket after start, and clean stop removes both the listener row and pathname
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Wave 78: write failing regressions for stale-path bind and shutdown cleanup, make bind replace stale socket state and clean shutdown unlink it, then run focused tests; root owns installed-host proof.
<!-- SECTION:PLAN:END -->
