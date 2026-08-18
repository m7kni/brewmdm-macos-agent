---
id: BMA-0036
title: 'macos-agent CI is red on five of seven jobs, and has been for four commits'
status: Done
assignee: []
created_date: '2026-08-17 23:43'
updated_date: '2026-08-18 08:00'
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

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
## Resolution (2026-08-18, commit 1d22a0b)

Four of the five causes closed:

- **Workflow lint**: `.github/actionlint.yaml` declared `macos-mbp14`, which no workflow uses as a
  `runs-on` value. The real labels are `macos-pool` and `arc-arm64`. Declared `macos-pool` rather than
  disabling the `runner-label` rule, so a genuine typo still fails. CONFIRMED green on 1d22a0b.
- **Swift tests (production) and (test)**: the live device-facts test reads real host hardware and the
  CI VM cannot answer, so `collect()` throws `.unavailable`. Now runs under `withKnownIssue` matched to
  `.unavailable` ONLY, `isIntermittent: true`. Real facts are still asserted and any other error still
  fails. (test) CONFIRMED green on 1d22a0b.
- **Installer service-bootstrap check**: `Package.resolved` carried identity
  `protocol-1c1ee4d44d0310f941119ea3204452fd891f4b91` where `Scripts/check-package-policy.sh` demands
  `protocol`. CONFIRMED green on 1d22a0b.

**Root cause, and it corrects an earlier finding.** The `29197cb` repin WAS implicated, having been
recorded as not implicated. SwiftPM derives package identity from the **mirror** URL's last path
component, and `29197cb` was resolved against a mirror named for the revision, so the revision-shaped
identity was committed. Exactly one job saw it because the `installer` job checks out plain - no
protocol checkout, no mirror, no resolve - so it validates the committed bytes literally, while
`packaging` and `swift-test` configure their own mirrors and never run the checker. The `rev-parse`
assertion passing in every job is what made the repin look innocent: it proves the *revision* was
right and says nothing about the *identity*.

**STILL OPEN: `Packaging checks`.** It exited 1 printing nothing and the cause was never found; it
passes locally in full. Not fixed. Instead every script in that job, and the other silent-exit
scripts, now prints the failing command and line before the shell unwinds via an `ERR` trap. All are
macOS-only jobs, so there is no `dash` exposure from the bash-only trap. A repeat failure will name
its cause.

**Standing note.** `Scripts/check.sh` passes in full on a real Mac while those five CI jobs failed,
because the macOS jobs land on a VM. A green local gate is not evidence about CI for this repo.

## CORRECTION and closure (run 32084411112, all seven jobs success on 1d22a0b)

The note above says `Packaging checks` was still open with an unknown cause. That was WRONG. It had the
**same single root cause** as the installer job. `Scripts/resolve-protocol-root.sh` selects the pin with
`pin.get("identity") == "protocol"`; against the polluted identity that set came back empty, the
embedded Python raised `SystemExit(1)` - which prints nothing - and `set -e` unwound the script
silently. That is the entire "exits 1 printing nothing" signature. **One defect caused three of the five
red jobs**: Installer service-bootstrap, Packaging checks, and it is the same identity pollution
described above.

**Why a green local gate proved nothing, and this is the part worth keeping.** A local `swift build`
re-resolves against the `.build/checkouts/protocol` mirror and rewrites `Package.resolved`'s identity
back to `protocol` **on disk** before any checker reads it. The local gate was reading a file it had
silently repaired itself; CI's plain-checkout jobs read the committed bytes. So the defect was
structurally unobservable from a local run, however many times it was repeated.

All five causes are closed and observed green.

## CORRECTION (2026-08-18, wave 43 assessment): the identity pollution is SYSTEMIC, not one repin's mistake

The note above attributes the polluted \`Package.resolved\` identity to the 29197cb repin. That is too
narrow and it matters, because it reads as a one-off slip rather than a property of the procedure.

Two stale wave-38 worktrees left in /private/tmp both carry \`Package.resolved\` with
\`"identity" : "protocol-a7e05730ce22121150627131c719d79f885b381d"\` — the same pollution shape at a
**wave-32-era protocol revision**. So resolving against a revision-named mirror has been producing a
revision-shaped identity since at least wave 38, across multiple repins.

What was different this time is only that the polluted value got **committed**. Every earlier
occurrence stayed in a scratch worktree where nothing read it.

**How to apply:** treat the identity check as a required step of every repin, not as a post-mortem for
this one. The local gate cannot catch it — a local \`swift build\` rewrites the identity back to
\`protocol\` on disk before any checker reads it.
<!-- SECTION:NOTES:END -->
