---
id: BMA-0008
title: Give the release-signing runner its own distinct label
status: Parked
assignee: []
created_date: '2026-08-14 15:44'
updated_date: '2026-08-19 10:30'
labels:
  - ci-infra
  - signing
dependencies: []
references:
  - docs/history/issues/0061.md
priority: high
ordinal: 8000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
## What this is

`release-package.yml` schedules on `runs-on: macos-mbp14`, and that label is no longer a machine name — it's a pool label answered by **five online self-hosted runners across two different physical Macs** (three `mbp14-*` JIT runners plus two `macmini-*` JIT runners), verified via `gh api orgs/brewmdm/actions/runners`. Which physical machine signs a release build is therefore whichever runner happens to be free — a coin flip.

## How this was found

Release build `31631237707` failed at *Install protected signing material* (`1 certificate imported / 0 valid identities found`) hours after an identical workflow succeeded (`31571805470`). Not a signing regression — the two builds ran on different hardware: the earlier success was on `mbp14-1-1786498764`, the failure on `macmini-1-1786556703`. The signing design assumed a single known machine — a dedicated `_ghrunner` service account on mbp14, with the Apple G2 intermediate installed once into that host's System keychain — and none of that is true of the mac minis, which is why `find-identity` found nothing there.

## Why this is more than a flaky build

**OpenBao cannot distinguish the two machines.** The signing role binds only `runner_environment: self-hosted` and `ref: refs/heads/main`, neither of which identifies a specific self-hosted host — so the broker handed over the signing material exactly as designed. That means step 7 (*Read protected signing material from OpenBao*) **succeeded** on the mac mini: the certificate bundle and password, the provisioning profile, the notary key, and the **test** endpoint-update release private key were all decrypted onto a machine that was never in this system's threat model.

Two things limited the actual impact, and both held on this occasion: the **production** endpoint-update release key was never fetched, because the build variant was `test` and the workflow's per-variant path split did what it was written to do; and the cleanup step (`Remove signing material`, `if: always()`) ran and succeeded — temporary keychain deleted, previous keychain search list restored, `$RUNNER_TEMP/brewmdm-signing` removed. No known residue. But the next dispatch is still a coin flip, and a **production**-variant build landing on the mac mini would put the production release key on an out-of-threat-model machine.

**GitHub's OIDC claims carry no runner identity**, so this cannot be fixed at the OpenBao end, and a runner *group* doesn't help either — every runner listed is already in the `macos-mbp14` group. **The only available control is the label.**

## Explicitly not done here

No runner label, workflow, OpenBao role or host has been changed. Signing configuration is Rob-owned, so this issue is written up rather than applied.

## Why this stays Parked

Assigning a distinct label to specific physical runners is GitHub Actions runner registration/configuration on Rob's own machines — the same class of host-owned action this repo treats as off-limits to agent lanes elsewhere (mbp14 host mutation is explicitly forbidden to agent lanes per macos-agent#44). **Resume boundary:** Rob decides deliberately whether the mac minis should ever sign (if yes, they need the same setup as mbp14 — dedicated service account, G2 intermediate in the System keychain, a decision to take rather than inherit by scheduling; if no, label separation alone is the whole fix), then assigns a distinct label (e.g. `brewmdm-signing`) only to the mbp14 runners that actually carry the signing prerequisites. **First action once that's done:** pin `release-package.yml`'s `runs-on` to that label in the same commit as removing the two stale offline runner registrations (`3207`, `3205`), and correct the sourcebook's now-false claim that "the self-hosted `macos-mbp14` runs as a dedicated `_ghrunner` service account, so a signing keychain never touches Rob's login keychain" — that's now true of only some runners answering that label.

Migrated from GitHub issue #61; full original at docs/history/issues/0061.md.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 Give the signing host a distinct label (e.g. brewmdm-signing) applied only to the mbp14 runners that actually carry the signing prerequisites.
- [ ] #2 Pin release-package.yml's runs-on to that label. Leave every other workflow on macos-mbp14 so the mac minis keep absorbing ordinary CI.
- [ ] #3 Decide deliberately whether the mac minis should ever sign; if yes, give them the same signing setup rather than inheriting it by scheduling.
- [ ] #4 Remove the two stale offline runner registrations, 3207 and 3205.
- [ ] #5 Correct the sourcebook's claim that the self-hosted macos-mbp14 runs as a dedicated _ghrunner service account with a signing keychain that never touches Rob's login keychain.
<!-- AC:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Cross-repository dependency reconciliation: environments BME-0004 owns the multi-machine runner-label topology that this signing-runner lane requires. Backlog cannot encode the cross-board edge; BME-0004 records the reciprocal note.

ESCALATION 2026-08-19: what this task predicted has now happened twice, on worse hardware, and the workflow moved the wrong way in between.

When this was written the release job was 'runs-on: macos-mbp14', a pool of five runners across two physical Macs. On 2026-08-17T19:35:48+01:00 commit b250d54 ('ci: move the macOS jobs onto the macos-pool label') moved it to macos-pool, which is BROADER, and on 17-18 August BME-0004 added four gfmbp Tart VM slots to that pool. On 2026-08-19 two release dispatches (32230650008 on gfmbpvm-1, 32231653070 on gfmbpvm-4) decrypted the Developer ID Application certificate and its private key from OpenBao onto a disposable CI VM before failing at codesign. See BMA-0039 for the full run table and evidence.

The two mitigations this task credits held again: build_variant was test so the per-variant split never fetched the production endpoint-update release key, and 'Remove signing material' ran and succeeded in both runs.

INTERIM FIX APPLIED at 617c2e4: runs-on is now macos-host-mbp14, carried only by the mbp14 slots. That closes the VM and macmini exposure for the release workflow specifically. IT DOES NOT CLOSE THIS TASK, and the reason is the part of this task that matters most: the OpenBao role still binds only runner_environment=self-hosted and refs/heads/main, so the BROKER still cannot distinguish one self-hosted runner from another. Any workflow on any self-hosted runner on main can still request the signing material; all that changed is which runners this one workflow asks for. The durable fix is still a purpose-named label plus a role that can identify the host, and the role half is Rob-owned OpenBao work.

Note also that macos-host-mbp14 is an accident of the host-labelling scheme rather than a signing label. It is correct today because it happens to name the right machine, and it would silently become wrong if a second signing-capable host were ever given that label. A purpose-named label cannot drift that way, which is this task's whole point.

Priority raised for the next wave: this is no longer a latent risk.

CORRECTION 2026-08-19, from Rob: the note above describes the gfmbp Tart VMs as 'a disposable CI VM'. THEY ARE NOT DISPOSABLE -- no macOS VM on these private repos is. They are persistent runner hosts, so signing residue on one is not bounded by a guest lifetime. Only the cleanup step and the test-variant split limited the two 2026-08-19 exposures.
<!-- SECTION:NOTES:END -->
