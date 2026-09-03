---
id: BMA-0076
title: >-
  The macOS signing pool is shared with backlog.md-iOS, and its simulator CI is
  a plausible cause of BMA-0074
status: To Do
assignee: []
created_date: '2026-09-03 23:04'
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
