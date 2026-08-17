---
id: BMA-0036
title: 'macos-agent CI is red on five of seven jobs, and has been for four commits'
status: To Do
assignee: []
created_date: '2026-08-17 23:43'
labels: []
dependencies: []
ordinal: 36000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Discovered 2026-08-18 while confirming the protocol repin. NOT caused by the repin: CI failed identically on 6ee619b, 5f451a9 and f6352f7, all of which predate it. Run 32077462611 on 29197cb.

Job outcomes: Policy checks PASS, Installer uninstall check PASS, and five failures - Swift tests (production), Swift tests (test), Packaging checks, Installer service-bootstrap check, Workflow lint.

The whole of Scripts/check.sh passes on a physical Mac ("complete repository gate passed"), so the gate is NOT wrong - the CI environment differs materially from a developer machine. Swift tests landed on runner gfmbpvm2-1-1787003992, machine gfmbp-runner-2, in runner group macos-mbp14. That is a VM. That is the likely common cause for the macOS-side failures and it means a local green gate is not evidence about CI for this repo.

Two root causes identified:

1. Workflow lint - actionlint rejects the macos-pool runner label as unknown, at ci.yml:72, ci.yml:110, ci.yml:146 and release-package.yml:72. The label was introduced by the runner-label migration; actionlint needs it declared in an actionlint.yaml config file. Purely a config gap, unrelated to macOS.

2. Swift tests - exactly ONE test fails, in both variants: "live device facts collector reads the macOS host", DeviceFactsCollectorTests.swift:42:2, "Caught error: .unavailable". It deliberately reads real host facts, which a VM runner cannot supply. Everything else passes - 269 tests in 16 suites among them.

Packaging checks and Installer service-bootstrap check both exit 1 having printed NOTHING. That is the exact silent-failure mode Scripts/resolve-protocol-root.sh warns about in its own header comment, which says the same silence cost a notarisation dispatch on 2026-08-09. The protocol mirror is resolving correctly at the new pin - the checkout path .private-dependencies/protocol-1c1ee4d44d0310f941119ea3204452fd891f4b91 appears in the logs and the rev-parse assertion passes - so the repin is not implicated.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 Workflow lint passes: macos-pool is declared in an actionlint.yaml so actionlint stops rejecting it, without suppressing genuine unknown-label errors
- [ ] #2 The live-device-facts test either runs on a host that can supply real facts, or skips explicitly and visibly when facts are unavailable rather than failing - a test that cannot run in CI must say so, not fail
- [ ] #3 Packaging checks and Installer service-bootstrap check print WHY they failed before exiting; a gate that exits 1 silently has already cost a notarisation dispatch once
- [ ] #4 Whether Swift tests should run on a VM at all is settled and written down - if not, the label routes to a physical Mac; if so, every test that needs real hardware is guarded
- [ ] #5 CI is green on macos-agent main, or every remaining failure is recorded here with the reason it is accepted
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->
