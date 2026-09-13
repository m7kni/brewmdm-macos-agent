---
id: BMA-0076
title: >-
  The macOS signing pool is shared with backlog.md-iOS, and its simulator CI is
  a plausible cause of BMA-0074
status: Done
assignee:
  - '@codex'
created_date: '2026-09-03 23:04'
updated_date: '2026-09-13 21:05'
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
- [x] #1 Host load on both signing Macs is captured immediately before and during any BMA-0074 diagnostic run, and recorded with the result, so a non-reproduction can be told apart from a quiet host
- [x] #2 BMA-0074 is re-run on a signing Mac proven uncontended - no other repository job in flight and load below the core count - and the outcome is stated as reproduced or not reproduced under that stated condition
- [x] #3 Whether the macOS runner pool stays shared with backlog.md-iOS is decided and recorded with its reason; if it stays shared, the mechanism preventing concurrent scheduling of an iOS simulator job and a BrewMDM signing or Swift-test job is named
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [x] #1 just check
- [x] #2 just --fmt --check
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Wave 111: measure mbp14 read-only with uptime, core count, ps comm only and runner worktrees; derive macmini and pool activity only through GitHub API; rerun the existing failed Swift tests job at the same SHA only if load and runner inventory prove an uncontended window; otherwise park with timestamped measurements.

Wave 113: measure the two authorised command-only host surfaces on mbp14 and macmini before, during and after one same-SHA rerun of job 103747951381; interpret completion against the two historical 30-minute timeouts.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Second measurement, 30 minutes later, and it is worse and on BOTH hosts. mbp14 reached load 435 on 10 cores.

mbp14 is running the SAME iOS simulator workload as macmini, not a different one: a booted iOS 27 runtime under _ghrunner with MobileCal at 110%, KaleidoscopePoster at 100%, NewsTodayIntents at 91%, an in-simulator diagnosticd at 62%, and the app under test is Backpocket.app out of /opt/brewmdm-ci/Library/Developer/CoreSimulator. So at least two other m7kni repositories - backlog.md-iOS and a Backpocket fixture - schedule iOS simulator CI onto the same two physical Macs that BrewMDM signs on, and they can occupy both at once. There is no third host to fall back to.

Consequence observed directly: a test-variant release dispatched at 22:58 was still queued 30 minutes later with no runner available. This is not a theory about future contention.

Two Virtualization.framework guests owned by rob have been up 8 days 10 hours on mbp14, one at 96% CPU. Those are long-lived and deliberate, not wave leakage, and nothing here should touch them - but they are a permanent baseline load on a signing host and belong in any capacity decision.

Benign and explicitly not the problem, so nobody re-investigates them: mediaanalysisd (3 days, macOS media indexing) and a recurring root `log show` security scrape (49s old when measured) are ordinary host activity.

AC3 is the load-bearing criterion. Two repositories being able to saturate both signing Macs simultaneously, with no scheduling exclusion, is the condition that makes every BMA-0074 result ambiguous and every release dispatch a gamble.

Wave 89 live corroboration, 2026-09-04. Before any BMA-0074 work, mbp14 measured 292.26/356.13/221.77 on 10 CPUs and macmini measured 114.14/158.39/126.01 on 8 CPUs. Both carried active unrelated iOS simulator/xcodebuild or Swift-compilation workload; mbp14 also retained the deliberate long-lived VMs. The diagnostic was correctly not started. This measurement strengthens the contention confounder but closes no AC: load was captured only before a deliberately skipped run, no proven-uncontended rerun occurred, and the runner-pool scheduling policy remains an owner decision. Resume AC1/AC2 on a host with no other repository workload and 1-minute load below core count; AC3 still requires the explicit shared-pool decision and named exclusion mechanism.

Main-thread measurement 2026-09-04T08:25Z, and it sharpens AC2 rather than closing it.

Load alone finally looked right. mbp14 read 4.65/7.58/24.95 on 10 CPUs and macmini 1.82/4.51/36.71 on 8, both an order of magnitude below the wave 89 peaks and comfortably under core count. That is the first time this window has been open.

AC2 was still not satisfiable, and the reason is the finding. Both hosts had a live backlog.md-iOS job at that moment: mbp14's runner-2 Runner.Worker was 7 seconds old, and macmini was running xcodebuildmcp at 129%. Both /opt/brewmdm-ci/runner-*/_work trees on both machines hold a backlog.md-iOS checkout. So low load and an uncontended host are not the same condition, and a load average taken alone would have wrongly certified this window. AC1 exists to capture load; AC2 also needs the runner inventory, and any future attempt must record both.

Supporting evidence for the contention hypothesis, from CI rather than from ps. Swift tests (production) durations on the five most recent green runs: 33812118499 4m15s at 22:14Z, 33808196006 11m15s, 33816219918 9m41s, 33839504813 14m08s at 05:10Z, 33850077660 6m53s at 07:57Z. The 14m08s run sits in the wave 89 measured load peak and the 4m15s run in a trough, a spread of over 3x on a suite whose stated normal is 5 to 11 minutes. Duration tracking host load is what the contention explanation predicts.

That also means BMA-0074 has now not reproduced across five consecutive green production runs. Five non-reproductions plus a duration that tracks load is not proof the hang was contention, and must not be written up as one, but it is why AC2 needs a genuinely exclusive host rather than another opportunistic rerun.

AC3 DECIDED, Rob 2026-09-04: **the macOS runner pool stays shared with backlog.md-iOS and the Backpocket fixture, and there is no scheduling exclusion.** This is an explicit accept-the-risk decision, not an oversight, and it is recorded so nobody re-opens it as a finding.

What is being accepted, stated plainly so the cost is not rediscovered later:
- BMA-0074 keeps an evidence problem, not just an open question. Any non-reproduction on a contended host is uninformative, and there is no host that can be guaranteed uncontended, so AC2 there can only ever be satisfied by a measured window that happens to be quiet in both load AND runner inventory.
- Release dispatches stay a gamble on availability. The wave 88 test-variant release sat queued over 30 minutes behind simulator load.
- Peak load stays unbounded: mbp14 reached 435 on 10 cores on 2026-09-03.

No mechanism prevents concurrent scheduling of an iOS simulator job and a BrewMDM signing or Swift-test job. That is the answer to the second half of this criterion: there is none, by decision.

The mitigation that remains, and it is a discipline rather than a mechanism: every BMA-0074 attempt records the 1-minute load average AND the runner inventory on both Macs before it starts, per AC1 and the 08:25Z note above. A quiet load average alone has already been shown to certify the wrong window.

Runner JIT credential exposure, 2026-09-08, accepted by Rob 2026-09-09 - recorded so it is not re-raised. Wave 101 ran a read-only signing-pool inventory with ps -o args= after the org runners API returned 403 for missing admin:org scope. All three Runner.Listener processes on mbp14 run with --jitconfig, and that blob is a live registration credential carrying the runner RSA key, not an opaque handle - verified 2026-09-09 by counting the flag without printing its value. The listeners were still up on the same configs a day later, so the credential was live, and .credentials, .credentials_rsaparams and .runner exist on disk because the runner materialises the JIT blob itself. Exposure reached the Codex transcript and its tailnet-only Forgejo backup and nothing public; the durable artifact wave101-d-runner-inventory.json was redacted to [arguments masked] before it landed. Rob accepted the residual risk rather than re-registering the runners. STANDING INSTRUCTION: inventory the pool with ps -o comm= and never -o args=, and prefer gh api over a host probe. The probe also reached macmini and /opt/portie-ci, neither of which is BrewMDM and macmini is not in the operating model host fence.

Wave 111 measured mbp14 read-only at 2026-09-13T12:13:44Z, 12:16:04Z and 12:17:15Z: 10 cores with one-minute loads 19.25, 11.96 and 11.48. GitHub run 34756377978 at e5fbb13e6767b134218efabea97e906a62acc3d2 still had Swift tests production job 103721329092 in progress at the third observation. The bounded three-measurement budget found no window satisfying both load below core count and no other pool job. No rerun was dispatched; AC1 and AC2 remain open. REVIEW passed with two minor evidence-presentation observations that do not change ineligibility. Resume only on a changed pool state: prove both conditions immediately before and during exactly one same-SHA rerun of run 33327104953 failed jobs, preserving run identity and outcome. Evidence: control-plane codex/wave111-lane-c-measurements.md.

Wave 111 review, 2026-09-13: the three contended measurements were partly this project's own doing. Run 34756377978 was wave 111's own macos-agent tracker activation commit e5fbb13, and its Swift tests (production) job held runner mbp14-1-1789299651 from 12:10:44Z to 12:17:01Z. The lane's readings at 12:13:44Z, 12:16:04Z and 12:17:15Z all fall inside that window. macos-agent, agent-core and protocol all run jobs on macos-pool; control-plane does not. Any future attempt at AC1/AC2 measures BEFORE the wave pushes anything to those three repositories, and waits out any job its own wave started. The rerun target run 33327104953 was created 2026-08-30T18:06:17Z, so GitHub's 30-day rerun window closes 2026-09-29T18:06:17Z.

Wave 112 measured the pool before any wave push to a macOS-pool repository. Main CI run 34765407854 completed first. At 2026-09-13T15:41:08Z mbp14 load was 2.75 on 10 cores, all three runner worktrees were empty, and an API sweep of all 33 m7kni repositories found no in-progress run. The one authorised failed-job rerun of run 33327104953 created attempt 3 at unchanged SHA 23db7b5, job 103747951381 on mbp14-1-1789313298; it completed success at 15:46:10Z. During the run, load rose from 3.40 to 11.34 while only the target job was evidenced. REVIEW therefore accepts AC2 under the frozen quiet-start-window contract: the historical cancellation did not reproduce under that condition, but contention is not proven causal. AC1 remains open because its text requires contemporaneous load on both signing Macs; macmini was API-only under the host fence, and the exactly-once rerun authority is spent. Evidence: control-plane codex/wave112-lane-c-evidence.md. Resume in a later authorised diagnostic with both-host load and runner inventory before and during one new run.

Main wave-112 review correction (2026-09-13). Two record corrections, neither unchecks AC2.

1. The mbp14 process inventory taken during the wave-112 measurement is not evidence. The goal specified 'ps -o comm=' with no -A/-ax, which lists only the calling ssh session: it returned eight zsh entries and two gitstatusd entries, and cannot contain the three Runner.Listener processes or the two long-lived Virtualization.framework guests this host permanently runs. Every future reading uses '/bin/ps -A -o comm=' and NEVER -o args= on a signing host. AC2 still stands on its other two evidences: three empty runner _work trees, and an API sweep of all 33 m7kni repositories finding no in-progress workflow at 15:41:08Z.

2. BMA-0074's historical failure is a 30-minute job timeout, not a concurrency cancellation and not runner loss. Job 99303541996 (attempt 2, runner mbp14-2-1788115079) ran its 'Run Swift tests' step 18:41:55Z to 19:11:56Z, exactly the timeout-minutes: 30 bound in ci.yml at that SHA, and the runner then executed its post steps and 'Complete job' normally. Attempt 1, job 99299084019, has the same shape. Because the historical attempts were timeouts rather than external kills, the 4m02s success at the identical SHA on attempt 3 is a genuine non-reproduction, which is what AC2 asked for. It still cannot separate a code defect from contention, because neither historical attempt was load-measured.

3. macmini is confirmed to serve the same macos-pool label for this repository: job 100051909049 ran on runner macmini-1-1788301553 with labels macos-pool, and attempt 2 of run 33327104953 put Packaging checks and the installer service-bootstrap check on macmini. No API route can close AC1: the repository runners endpoint returns total_count 0 because the runners are org-registered, the org endpoint needs admin:org, and neither exposes a load average.

Wave 113 final evidence, 2026-09-13. The one authorised rerun of run 33327104953 at unchanged SHA 23db7b543bd86565aeb0bb8564b127c98fe0f2d4 completed successfully as attempt 4, replacement job 103781058283, from 19:42:12Z to 19:46:31Z; the test step took 4m01s. Before, during and at completion, the authorised uptime and ps -A -o comm= readings were captured on both Macs. One-minute loads were mbp14 3.83, 4.81, 3.06 on 10 cores and macmini 2.20, 2.21, 1.93 on 8 cores. The two historical BMA-0074 failures were 30-minute job timeouts, so this is a genuine same-SHA non-reproduction under the measured quiet load; it does not prove contention caused them. Exact evidence: control-plane codex/wave113-lane-c-signing-pool.md, SHA-256 3f715dc3390d1a9b2cdfa2cd58439b4c304b7f170dac8e9213d80a9cc369080b. Final repository gate just check passed at main SHA 61526c13280bf529ec5ac4c43ae8802f56401e68; its first steps included just --fmt --check and git diff --check.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Wave 111 parked AC1 and AC2 after three read-only measurements found no uncontended window; no same-SHA rerun was authorized or dispatched.

Wave 112 partially advanced BMA-0076: AC2 is proved by one successful same-SHA rerun from a measured uncontended launch window; AC1 remains parked at the macmini contemporaneous-load boundary.

Wave 113 closed AC1 with contemporaneous before, running and completion load and command-name evidence from both signing Macs around one successful same-SHA rerun. Together with the accepted earlier AC2 and AC3 evidence, all criteria are complete; just check and just --fmt --check passed.
<!-- SECTION:FINAL_SUMMARY:END -->
