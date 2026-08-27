---
id: BMA-0066
title: >-
  Release job wastes a full gate when it lands on a signing slot that cannot
  reach OpenBao
status: To Do
assignee: []
created_date: '2026-08-27 21:15'
labels:
  - ci
  - release
dependencies: []
priority: high
type: bug
ordinal: 73000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Wave 72 burned BOTH authorised Release A dispatches this way. Each run passed the complete repository gate, then failed at 'Read protected signing material from OpenBao' with curl (7) to openbao.saga-turtle.ts.net:443, roughly 8 and 15 minutes in. Root cause was macmini's Tailscale network extension being dead (exit -9) while its GitHub runner registration stayed ONLINE, because the runner needs only public internet. Cleared by hand 2026-08-27 - see BMA-0056's note - but nothing prevents a recurrence.

Two independent gaps, both cheap to close:

1. NO PREFLIGHT. The OpenBao read happens after the gate, so an unreachable slot costs a full gate to discover. A first step in the signing job that proves reachability would fail in seconds and leave the dispatch budget almost intact.

2. NO SELF-EXCLUSION. A signing slot that has lost the tailnet keeps advertising brewmdm-signing and keeps accepting jobs it cannot finish. Three slots carry the label (mbp14-1, mbp14-2, macmini-1), so every dispatch is a coin flip that can land on a broken one.

Do NOT fix this by removing macmini's brewmdm-signing label or by pinning runs-on back to a host label. BMA-0008 records Rob's deliberate decision that the mac minis SHOULD sign, macmini is at verified parity, and it signed successfully in run 32658684424 on 2026-08-23. Host labels as signing labels were explicitly rejected there because they drift silently.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 The signing job's FIRST step proves it can reach OpenBao and fails immediately with a named cause when it cannot, so a mis-scheduled dispatch costs seconds rather than a full gate
- [ ] #2 The failure message names the runner and the unreachable host so the next reader does not re-derive it from raw curl exit codes
- [ ] #3 Either the supervisor stops advertising brewmdm-signing while the tailnet is down, or the preflight failure is proven to make a re-dispatch land elsewhere; whichever is chosen is recorded with its reasoning
- [ ] #4 A deliberate negative proof: with one slot's tailnet down, a dispatch either avoids that slot or fails within a minute
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->
