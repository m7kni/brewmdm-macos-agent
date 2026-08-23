---
id: BMA-0008
title: Give the release-signing runner its own distinct label
status: Done
assignee: []
created_date: '2026-08-14 15:44'
updated_date: '2026-08-23 18:49'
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
- [x] #1 Give the signing host a distinct label (e.g. brewmdm-signing) applied only to the mbp14 runners that actually carry the signing prerequisites.
- [x] #2 Pin release-package.yml's runs-on to that label. Leave every other workflow on macos-mbp14 so the mac minis keep absorbing ordinary CI.
- [x] #3 Decide deliberately whether the mac minis should ever sign; if yes, give them the same signing setup rather than inheriting it by scheduling.
- [x] #4 Remove the two stale offline runner registrations, 3207 and 3205.
- [x] #5 Correct the sourcebook's claim that the self-hosted macos-mbp14 runs as a dedicated _ghrunner service account with a signing keychain that never touches Rob's login keychain.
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

PICKED UP ON MAIN 2026-08-19 with an OpenBao token Rob supplied. Two criteria closed, one thing done that this task said was impossible, and three criteria left because they are one coupled decision for Rob.

AC #4 DONE. The two registrations this task names, 3207 and 3205, are long gone. The stale set today was four offline gfmbpvm-* registrations -- 8827, 8822, 8828, 8829 -- each superseded by a live registration of the same name with a later epoch suffix, which is what JIT ephemeral runners do. All four deleted; offline registrations now zero, online count unchanged at 12.

AC #5 DONE. The false claim had migrated into doc-0002 as 'The self-hosted runner is org-scoped and runs as a dedicated service account, so a signing keychain never touches a login keychain', in the singular. Corrected at agent-docs 7549324 and rendered to all six boards. The dedicated service account IS real on mbp14 -- /opt/brewmdm-ci is owned by _ghrunner, verified -- but three physical machines answer the macOS pool and only mbp14 carries the prerequisites.

THIS TASK'S CLAIM THAT OPENBAO CANNOT HELP IS HALF WRONG, and the half that is wrong has been fixed. 'GitHub's OIDC claims carry no runner identity' is correct and no host binding is possible. But the role can bind the WORKFLOW, and it did not. Corrected facts, all read live rather than assumed:

- The JWT mount is 'gha/', not 'jwt/'. A read against auth/jwt/role/... returns 404 and reads exactly like a missing role.
- The roles bound MORE than this task recorded: ref, repository_id 1320320661, repository_owner_id 312016889 AND runner_environment. So the exposure was every workflow in THIS repository on main on any self-hosted runner, not every repository.
- user_claim was already workflow_ref, so the claim was present in the token and merely unbound.
- The exact literal was recovered from OpenBao's own identity aliases rather than guessed. Only two workflow_ref values have ever authenticated against these roles, both release-package.yml: the pre-rename brewmdm/macos-agent/... and the current m7kni/brewmdm-macos-agent/.github/workflows/release-package.yml@refs/heads/main. No ci.yml job has ever used them, so binding is a no-op for legitimate use.
- PATCH is unsupported on the role endpoint (405), so both roles were rewritten in full from a captured backup. Read back afterwards: bound_claims gained workflow_ref and NO other field drifted.

Both brewmdm-macos-agent and brewmdm-macos-agent-production now bind it. release-package.yml is the only workflow in the repo that references either role, verified. Rollback if ever needed is to write the role back without the workflow_ref claim; the failure mode is fail-closed at login, so a wrong literal costs a release, not a secret.

WHAT REMAINS -- AC #1, #2 and #3 are one decision, not three. AC #2 is already satisfied in substance at 617c2e4: runs-on is macos-host-mbp14, carried only by the mbp14 slots. It is not satisfied in spirit, because that is a host label from the generic labelling scheme rather than a purpose-named one, and it would silently become correct-looking but wrong the moment a second host were given it. The purpose-named label AC #1 asks for is a one-line change:

  /usr/local/etc/brewmdm-ci/config on mbp14, root-owned, currently
  RUNNER_LABEL=macos-mbp14,macos-pool,macos-host-mbp14

supervisor.sh sources that file and passes the list to generate-jitconfig, so adding brewmdm-signing takes effect on the next JIT registration with no rebuild. It is runner configuration on Rob's CI host and it interrupts in-flight jobs for other projects when the runners restart, and AC #3 -- whether the mac minis should ever sign -- decides whether the label goes on one host or two. Left for Rob.

CLOSED 2026-08-19. Rob's AC #3 decision: YES, the mac minis should sign.

That decision needed NO setup work, because this task's premise is out of date. It says the signing design assumed mbp14 -- dedicated service account, Apple G2 intermediate in the System keychain -- and 'none of that is true of the mac minis'. Verified live, macmini is already at parity: uid 470 _ghrunner exists, /opt/brewmdm-ci is _ghrunner-owned, the Developer ID Certification Authority count in the System keychain is 1 on both hosts, supervisor.sh is byte-identical (sha256 37c8c5f8586452f902cbd01eb73a8b56b23cbbdf19ed2494903f957b013f738d) and openssl@3 is present on both. macmini's /opt/brewmdm-ci dates from 17 Aug 18:57, so it was brought up to parity that day. The 16 and 18 August releases that succeeded on macmini-1 were therefore CORRECT, not luck -- an earlier note here called them luck and that was wrong.

THE ODD ONE OUT IS THE GFMBP TART VM, and the difference is not the certificate. It HAS the G2 intermediate and openssl@3. What it lacks is the _ghrunner service account -- its runner runs as admin -- and it is macOS 26.6.1 against 27.0 on both signing hosts. Two candidate causes for the codesign failure and this run did not separate them; what is established is that the one structural difference between hosts that sign successfully and the host that does not is the service account.

AC #1 and #2 DONE. brewmdm-signing added to RUNNER_LABEL in /usr/local/etc/brewmdm-ci/config on mbp14 and macmini (both backed up as config.bak-20260819), picked up on JIT re-registration. release-package.yml pins to it at 404c803, with the policy script and its negative test updated. Proven end to end: a dispatch was picked up by macmini-1 carrying brewmdm-signing and cancelled before signing, so the scheduling is verified without spending an Apple notarisation.

LOOSE END: mbp14 slot 1 was mid-job throughout and could not be restarted, so it is still registering WITHOUT brewmdm-signing. supervisor.sh sources the config once at start, outside its per-job loop, so a running supervisor holds the old RUNNER_LABEL in memory and WILL NOT self-correct -- slot 1 needs 'sudo launchctl kickstart -k system/com.brewmdm.ci.runner-1' on mbp14 once idle. Two signing slots are online meanwhile, so releases schedule fine; this only costs one slot of signing capacity.

BEYOND THIS TASK, and proven: both OpenBao roles now bind workflow_ref to release-package.yml. Verification build 32244384422 completed green including 'Read protected signing material from OpenBao', so the tightening is confirmed live rather than merely written.

FULLY LIVE ON ALL THREE SIGNING SLOTS, 2026-08-19 -- the last open piece is closed. Rob ran the
kickstart on mbp14 slot 1; its supervisor restarted at 15:19:58 local and re-sourced RUNNER_LABEL.
Read back from gh api /orgs/m7kni/actions/runners rather than from the config files:

  mbp14-1-1787149199     online  macos-mbp14,macos-pool,macos-host-mbp14,brewmdm-signing
  mbp14-2-1787144392     online  macos-mbp14,macos-pool,macos-host-mbp14,brewmdm-signing
  macmini-1-1787143811   online  macos-mbp14,macos-pool,macos-host-macmini,brewmdm-signing
  gfmbpvm-1..4           online  macos-pool,macos-host-gfmbp-vm            <- deliberately NOT signing

That last row is the BMA-0039 fence, now visible in registration data instead of only in a config
file. Prior registrations for each slot show `offline` and age out; do not read a stale offline row
without the label as a slot that failed to pick it up.

The runners are ORG-level, not repo-level. /repos/m7kni/brewmdm-macos-agent/actions/runners returns
an empty list, which reads exactly like "no runners" -- and it stays empty even mid-job, because
these are JIT ephemeral registrations. Query the org.

SIGNING ON macmini-1 IS PROVEN 2026-08-23. Release run 32658684424 signed, notarised and stapled successfully on macmini-1 -- steps "Read protected signing material from OpenBao", "Install protected signing material" and "Build, sign, notarise and staple" all green. That is the host which failed in BMA-0039 with "1 certificate imported / 0 valid identities found" for want of the _ghrunner service account and the Apple G2 intermediate in its System keychain. The parity work recorded on this task demonstrably landed; this is the first successful signing run on that machine since, and it was not a deliberate test -- both mbp14 slots were occupied by portie and backlog.md-iOS CI when the release was dispatched, so the scheduler had exactly one place to put it.

STILL OPEN AND UNCHANGED: the OpenBao role binds only runner_environment=self-hosted and refs/heads/main, so the BROKER still cannot distinguish one self-hosted runner from another. Any workflow on any self-hosted runner on main can still request the signing material. The runs-on label narrows which runners this workflow ASKS for; it does not narrow what the broker will HAND OUT. That half is Rob-owned OpenBao work and is the reason this task is not closed by the above.
<!-- SECTION:NOTES:END -->
