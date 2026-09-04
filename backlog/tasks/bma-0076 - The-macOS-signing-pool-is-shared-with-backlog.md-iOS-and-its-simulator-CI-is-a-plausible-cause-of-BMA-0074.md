---
id: BMA-0076
title: >-
  The macOS signing pool is shared with backlog.md-iOS, and its simulator CI is
  a plausible cause of BMA-0074
status: To Do
assignee: []
created_date: '2026-09-03 23:04'
updated_date: '2026-09-04 06:59'
labels: []
dependencies: []
priority: high
ordinal: 83000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Found by the root thread on 2026-09-04 while a dispatched test-variant release sat queued.

Measured, not inferred. mbp14 has 10 cores and a load average of 273/324/184; macmini has 8 cores and 284/205/111. Both are BrewMDM signing hosts. On macmini the top consumers under the _ghrunner account are an entire booted iOS 27 simulator runtime - MercuryPosterExtension at three separate 40-70% instances, healthappd, MobileCal, MobileSafari, launchd_sim under /opt/brewmdm-ci/Library/Developer/CoreSimulator - plus diskimagesiod at 197%. BrewMDM has no iOS surface, so none of that is ours. It is m7kni/backlog.md-iOS CI. Its launchd_sim was 2m47s old when measured, so this is an active run and NOT a leaked simulator to clean up. A second backlog.md-iOS run, 33815243789, was queued behind it at the same time.

On mbp14 the largest single consumer is a Virtualization.framework guest at 148%, alongside a live swift-test job, mediaanalysisd at 75%, otelcol at 41% and a log show at 33%.

Why this matters beyond throughput. BMA-0074 is "Swift tests (production) hangs indefinitely in EndpointUpdateProductionRootVerifierTests and burns the full CI timeout". It has been attempted three times. Wave 87 ran four fully qualified rollback tests on physical mbp14 and each passed in 0.001s - a clean non-reproduction. Wave 88 ran no named test at all and its own resume boundary asks for "uncontended mbp14". A timing-sensitive test on a host at load 285 does not hang because the code is wrong; it hangs because nothing schedules it. That is a complete alternative explanation for a defect that has resisted three investigations, and it predicts exactly the observed pattern: reproduces sometimes, on one physical host, never in a quiet window.

Precedent already recorded in the wave operating model: wave 61 lost a 90-minute release run to its repository gate timing out, and the cause was concurrent macOS builds on one physical Mac.

This does NOT prove BMA-0074 is not a code defect. It proves the existing evidence cannot distinguish the two, which is a different and more useful statement than "did not reproduce".
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 Host load on both signing Macs is captured immediately before and during any BMA-0074 diagnostic run, and recorded with the result, so a non-reproduction can be told apart from a quiet host
- [ ] #2 BMA-0074 is re-run on a signing Mac proven uncontended - no other repository job in flight and load below the core count - and the outcome is stated as reproduced or not reproduced under that stated condition
- [ ] #3 Whether the macOS runner pool stays shared with backlog.md-iOS is decided and recorded with its reason; if it stays shared, the mechanism preventing concurrent scheduling of an iOS simulator job and a BrewMDM signing or Swift-test job is named
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 just check
- [ ] #2 just --fmt --check
<!-- DOD:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Second measurement, 30 minutes later, and it is worse and on BOTH hosts. mbp14 reached load 435 on 10 cores.

mbp14 is running the SAME iOS simulator workload as macmini, not a different one: a booted iOS 27 runtime under _ghrunner with MobileCal at 110%, KaleidoscopePoster at 100%, NewsTodayIntents at 91%, an in-simulator diagnosticd at 62%, and the app under test is Backpocket.app out of /opt/brewmdm-ci/Library/Developer/CoreSimulator. So at least two other m7kni repositories - backlog.md-iOS and a Backpocket fixture - schedule iOS simulator CI onto the same two physical Macs that BrewMDM signs on, and they can occupy both at once. There is no third host to fall back to.

Consequence observed directly: a test-variant release dispatched at 22:58 was still queued 30 minutes later with no runner available. This is not a theory about future contention.

Two Virtualization.framework guests owned by rob have been up 8 days 10 hours on mbp14, one at 96% CPU. Those are long-lived and deliberate, not wave leakage, and nothing here should touch them - but they are a permanent baseline load on a signing host and belong in any capacity decision.

Benign and explicitly not the problem, so nobody re-investigates them: mediaanalysisd (3 days, macOS media indexing) and a recurring root `log show` security scrape (49s old when measured) are ordinary host activity.

AC3 is the load-bearing criterion. Two repositories being able to saturate both signing Macs simultaneously, with no scheduling exclusion, is the condition that makes every BMA-0074 result ambiguous and every release dispatch a gamble.

Wave 89 live corroboration, 2026-09-04. Before any BMA-0074 work, mbp14 measured 292.26/356.13/221.77 on 10 CPUs and macmini measured 114.14/158.39/126.01 on 8 CPUs. Both carried active unrelated iOS simulator/xcodebuild or Swift-compilation workload; mbp14 also retained the deliberate long-lived VMs. The diagnostic was correctly not started. This measurement strengthens the contention confounder but closes no AC: load was captured only before a deliberately skipped run, no proven-uncontended rerun occurred, and the runner-pool scheduling policy remains an owner decision. Resume AC1/AC2 on a host with no other repository workload and 1-minute load below core count; AC3 still requires the explicit shared-pool decision and named exclusion mechanism.
<!-- SECTION:NOTES:END -->
