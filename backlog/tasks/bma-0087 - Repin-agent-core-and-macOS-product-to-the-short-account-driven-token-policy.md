---
id: BMA-0087
title: Repin agent-core and macOS product to the short account-driven token policy
status: Done
assignee:
  - '@codex'
created_date: '2026-10-18 18:43'
updated_date: '2026-10-18 21:36'
labels: []
dependencies: []
priority: medium
type: chore
ordinal: 94000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Complete the immutable protocol to agent-core to macOS dependency order for the account-driven short bearer prerequisite of BMC-0230 (account-driven enrolment). No account-driven runtime activation, signing change, Apple operation or lab UI action. The older agent pins also cross the commissioned device-facts future-skew contract; distinguish actual readers from compile-only qualification.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 Core full gate and exact CI pass for the exact new protocol coordinate; published immutable core embeds that coordinate.
- [x] #2 macOS direct protocol pin equals embedded core protocol, all actual pin sites and policies agree, canonical resolved identities remain intact.
- [x] #3 macOS full gate and exact CI pass, with explicit account-driven and future-skew reader dispositions and no runtime enforcement claim from compilation alone.
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [x] #1 just check
- [x] #2 just --fmt --check
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Count exact existing pins; qualify the two-file core repin and immutable patch release; repin macOS direct protocol and core coordinates together with policy fixtures and full gate/exact CI; preserve canonical package identities. No release-package signing dispatch.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Loop187: core27685 immutable v0.1.11 and exact CI39163714878 all5 SUCCESS. macOS12-path candidate203d5992 independently guarded PASS; corrected full just check exit0 and just --fmt --check exit0. Protocol42/core29 actual references agree, canonical identities retained, stale-tag negative refusal preserved. No account-driven/future-skew reader in core/macOS; compile-only, no runtime enforcement or signing dispatch. Source landing now; AC3 exact product CI still pending.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Immutable protocol/core/macOS lockstep published in e15c343; core27685 v0.1.11 exactCI39163714878 all5 success, macOS fulljustcheck0/fmt0/guardedpeerPASS, exact productCI39167765558 at e15c343 all8jobs success including production/test Swift, Linux-neutral, packaging, installers and policy. Account-driven/future-skew core/macOS readers absent: compile proof only, no runtime enforcement/signing dispatch/lab claim.
<!-- SECTION:FINAL_SUMMARY:END -->
