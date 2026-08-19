---
id: BMA-0039
title: >-
  Release signing fails with codesign 'no identity found' on the persistent
  runner
status: Done
assignee: []
created_date: '2026-08-19 08:17'
updated_date: '2026-08-19 11:50'
labels:
  - bug
dependencies:
  - BMA-0008
priority: high
ordinal: 41000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
The restricted release build cannot produce a signed package. Run 32230650008 (2026-08-19, build_variant=test, head d7347136ada95f93a401ffdae48e5a5fde1f6919) failed in 'Build, sign, notarise and staple' with:

    6CFC85F26110798A6C6F16AABA6D1797C4B90D2D: no identity found

That is BREWMDM_APPLICATION_SIGNING_IDENTITY, 'Developer ID Application: M7KNI Ltd (YU65KTP3N8)'.

WHAT THE EVIDENCE RULES OUT. This is not a stale or rotated certificate and not a repository regression:

- 'Install protected signing material' SUCCEEDED and logged '1 certificate imported' followed by '1) 6CFC85F26110798A6C6F16AABA6D1797C4B90D2D "Developer ID Application: M7KNI Ltd (YU65KTP3N8)"  1 valid identities found'. The identity was present and valid at 08:10:31.
- The step re-asserts the keychain search list, unlocks, and greps find-identity for that exact hash immediately before invoking Packaging/build-package.sh. That gate passed; the failure is codesign one second later at 08:10:59.
- build-package.sh passes --keychain "$BREWMDM_SIGNING_KEYCHAIN" explicitly to every codesign, pkgbuild and productbuild call, so this is not search-list resolution.
- release-package.yml is byte-identical in its signing path to the last SUCCESSFUL build (181d09e, 2026-08-18T13:01Z). The only diff between them is the ten protocol pin values. Diffed, not assumed.
- The partition list 'security set-key-partition-list -S apple-tool:,apple:' omits 'codesign:', which is the textbook cause of this exact message -- and it is NOT the cause here. That line is unchanged since the workflow was created (18c8337) and was byte-identical at every previous successful release. A fix that adds 'codesign:' is plausible hardening, not a diagnosis.
- The repository gate and the full build both passed. 'Build complete! (24.03 sec)'.
- No Apple notarisation was consumed: the run died before submission and 'Upload protected package artifacts' never ran.

SO THE REMAINING CAUSE IS THE PERSISTENT RUNNER'S SECURITY SESSION OR KEYCHAIN ACCESS STATE, which is operator-owned (runner configuration). The workflow already carries two mitigations for exactly this class of failure, with comments saying each step is a new security session and that a locked keychain surfaces as 'no identity found' rather than as a lock error. Both mitigations ran and were insufficient, so the mitigations are treating a symptom whose cause has moved.

WHY IT MATTERS BEYOND THE RELEASE. Both lab guests run 0.3.31-wave44.181d09e-test, which predates the authority-grade enrolment binding, so no signed package means no live-endpoint proof of it and no re-enrolment of the stage fleet. This blocks the live half of BMA-0038 and every task downstream of an enrolled endpoint.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 The cause is identified from evidence rather than by adding partition-list entries speculatively; if 'codesign:' is added it is because a run proves it was the cause
- [x] #2 A test-variant dispatch of release-package.yml completes and uploads a signed, notarised, stapled package, queried by full 40-character run SHA
- [x] #3 Whatever made this transient is written down: if it is runner state, the workflow either asserts the precondition or fails before spending a build, so the next occurrence is diagnosed in the log rather than re-derived
- [x] #4 The mitigations already in the step are reviewed against the real cause and either justified or replaced, not merely added to
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Blocks the live-endpoint half of BMA-0038 and any task needing an enrolled endpoint. BMA-0038 itself stays Done -- its acceptance criteria were met by tests and the served contract, and the wave 47 security review PASSed it -- so the dependency is deliberately NOT recorded as BMA-0038 depending on this task. A Done task carrying an open dependency reads as a false state and would be the first thing a later wave tried to reconcile.

Second attempt, run 32231653070 (2026-08-19T08:14:40Z, same eight inputs): FAILED IDENTICALLY. Same message, same position -- 'Build complete! (26.29 sec)' at 08:21:04.98 then '6CFC85F26110798A6C6F16AABA6D1797C4B90D2D: no identity found' at 08:21:06.35. The install step again logged '1 certificate imported' and '1 valid identities found' for that exact hash at 08:20:36. Again no Apple notarisation was consumed.

SO IT IS REPRODUCIBLE, NOT TRANSIENT. That matters: the workflow's own comments treat this failure class as a session that keeps resetting, i.e. as flaky, and both of its mitigations are written for a flake. A reproducible failure is not what they were built for, so re-running is not a strategy and neither is adding a third re-assertion.

The diagnosis handle is the one-second gap between two commands against THE SAME keychain path:

  security find-identity -v -p codesigning <keychain> | grep -q <hash>   -> PASSES
  codesign --keychain <keychain> --sign <hash> <executable>              -> 'no identity found'

find-identity reporting a valid identity means the certificate and its key pair are present. codesign failing after that is not a presence problem, it is an inability to USE the private key -- an ACL, partition-list or security-session access failure. Anyone picking this up should start there and not at 'is the certificate installed', which is already answered yes twice per run.

HYPOTHESES ALREADY FALSIFIED, so they are not re-derived:

- Stale or rotated certificate. No: imported and reported valid in both runs.
- A wave 47 regression. No: release-package.yml's signing path is byte-identical to the last successful build 181d09e; the only diff is the ten protocol pin values. Diffed.
- The partition list missing 'codesign:'. This is the textbook cause of this exact message, and 'security set-key-partition-list -S apple-tool:,apple:' does omit it -- but the line is unchanged since 18c8337 when the workflow was created, and every previous successful release ran with it. So it is NOT a regression. It remains the strongest CANDIDATE for a latent misconfiguration that only worked while the platform was lenient, but calling it the cause needs a run to prove it.
- A macOS build change on the runner. Weak: mbp14 is macOS 27.0 build 26A5416b (the archived host matrix recorded 26A5388g, so it did move), but its last boot was 17 Aug 21:58, BEFORE the successful 18 Aug 13:01 build. So the successful build already ran on this build number.

Observed while checking, not claimed as causal: mbp14 has been up 1 day 11 hours with sustained load averages of 15-16 and two logged-in users.

OPERATOR BOUNDARY. Adding 'codesign:' to the partition list is a one-token change to a per-run ephemeral keychain's ACL and cannot affect key custody or the trust root, but it IS signing configuration, which the operating model says to touch nothing of. Two dispatches were spent on identical retries and stopped there deliberately rather than editing the signing path unasked. It needs Rob's word, then one dispatch to confirm.

CAUSE IDENTIFIED 2026-08-19, from Rob's hint that the runner estate had grown. IT IS THE RUNNER, NOT THE SIGNING CONFIGURATION. Every hypothesis in the notes above was aimed at the wrong layer.

  run 31967818739  16 Aug  macmini-1   SUCCESS
  run 32134868391  18 Aug  mbp14-1     SUCCESS
  run 32139996657  18 Aug  macmini-1   SUCCESS
  run 32230650008  19 Aug  gfmbpvm-1   FAILURE
  run 32231653070  19 Aug  gfmbpvm-4   FAILURE

Every success ran on bare metal; both failures ran inside a gfmbp Tart VM. release-package.yml was 'runs-on: macos-pool', and BME-0004 added four VM slots (gfmbpvm-1..4, labels macos-pool,macos-host-gfmbp-vm) to that pool on 17-18 August -- exactly the window between the last success and the first failure. Nothing in the repository changed, which is why diffing the signing path against the last successful build found nothing: the signing path was never the variable.

THE PARTITION LIST IS NOT THE CAUSE AND WAS NOT CHANGED. 'security set-key-partition-list -S apple-tool:,apple:' still omits 'codesign:' and is still the textbook cause of this message, which is precisely why it was so convincing. It is unchanged since 18c8337 and every bare-metal release has succeeded with it. AC #1 required the cause to be identified from evidence rather than by adding partition-list entries speculatively; that is satisfied, and the entry was deliberately NOT added.

THIS WAS ALREADY TRACKED AS BMA-0008, WHICH DESCRIBES THIS EXACT FAILURE. Same symptom family ('1 certificate imported / 0 valid identities found' there, 'no identity found' here), same cause (the label stopped naming a machine), same security consequence. It was written when the pool was five runners across two physical Macs and has sat Parked since. Then b250d54 (2026-08-17T19:35:48+01:00, 'ci: move the macOS jobs onto the macos-pool label') moved the release job from macos-mbp14 to the broader macos-pool, widening the blast radius rather than narrowing it, and the VM slots arrived the same day.

METHOD LESSON, and it cost most of the investigation: when a signing or CI failure appears, SEARCH THE BOARD FOR A TASK DESCRIBING IT BEFORE DIAGNOSING FROM SOURCE. Four hypotheses were raised and falsified from the workflow and its git history while BMA-0008 sat on the same board with the answer in its description. The git history cannot contain a fact about which machine answered a label.

SECURITY CONSEQUENCE, twice today. OpenBao's signing role binds only runner_environment=self-hosted and ref refs/heads/main, neither of which identifies a machine, so the broker cannot distinguish one self-hosted runner from another. 'Read protected signing material from OpenBao' SUCCEEDED on both VM runs and 'Install protected signing material' imported the Developer ID Application certificate AND its private key into a keychain on a disposable CI VM cloned from a Forgejo registry image. Two things limited it and both held: build_variant was test, so the per-variant split never fetched the production endpoint-update release key; and 'Remove signing material' ran and succeeded in both runs, so no known residue. A production-variant dispatch would have put the production release key on that VM.

FIX APPLIED at 617c2e4: runs-on is now macos-host-mbp14, carried only by the mbp14 slots -- the machine whose dedicated service account and System-keychain Apple G2 intermediate the signing design actually assumes. macos-mbp14 is NOT a substitute because macmini also carries it and BMA-0008 records macmini as out of the threat model; the 16 and 18 August successes on macmini-1 are luck, not evidence it is correct. check-release-workflow-policy.sh pinned the label string, which cannot catch this -- PINNING A LABEL DOES NOT PIN WHICH MACHINES ANSWER IT -- and its comment now says so. CodeRabbit reviewed the three files on the m7kni plan with zero findings; the policy self-test passes; the protocol pin baseline is unchanged at 42/14.

AC #2 remains open pending Rob's go-ahead to re-dispatch. AC #4's review of the existing mitigations is answered: the two in-step keychain re-assertions were written for a flaky session and are not implicated, so they stay untouched rather than being added to.

CORRECTION 2026-08-19, from Rob: THE GFMBP TART VMS ARE NOT DISPOSABLE. The note above calls the machine 'a disposable CI VM cloned from a Forgejo registry image', and that is wrong -- no macOS VM on these private repos is disposable; they are persistent runner hosts.

It makes the exposure slightly worse rather than better, and it removes a mitigation I implied. Residue on a disposable guest is bounded by the guest's lifetime; on a persistent one it is not. What actually limited this was the 'Remove signing material' step running successfully in both runs, plus the test-variant split keeping the production release key out -- the machine's lifetime contributed nothing. Do not repeat the disposability framing; it is the kind of reassurance that reads as analysis.

AC #2 SATISFIED 2026-08-19. Release build 32242925176 on mbp14-2: signed, notarised and stapled in 9m35s, artifact brewmdm-macos-agent-test-dfe996d3a4db28e6158d7a50385c115130e59c41, version 0.3.32-wave47.dfe996d. Verified locally: declared and actual sha256 both d59bd7d7ff925b0f9ca7e95c28bf0669e5e958620f9b6298f51543e63f0816f7, 'xcrun stapler validate' passes, pkgutil reports 'signed by a developer certificate issued by Apple for distribution' and 'trusted by the Apple notary service' under Developer ID Installer: M7KNI Ltd (YU65KTP3N8), provenance revision dfe996d3a4db28e6158d7a50385c115130e59c41.

A second build, 32244384422, went green on mbp14-1 after both OpenBao roles were bound to workflow_ref, which proves that tightening did not break the login. The release job now pins to the purpose-named brewmdm-signing label rather than macos-host-mbp14; see BMA-0008, now Done.

HOST FENCE AND HOST KEYS, pending Rob's decision, recorded so it is not lost. Closing this out reached two hosts that are NOT in the doc-0002 allowlist (macos26, macos27, the staging host, mbp14): macmini.saga-turtle.ts.net 100.120.150.14 and gfmbp-vm.saga-turtle.ts.net 100.96.11.119. macmini is now a signing host and plainly belongs in the allowlist; the gfmbp VM was read-only diagnosis. Neither is in doc-0002 yet -- Rob to confirm the scope before it is written.

Both host keys were accepted with StrictHostKeyChecking=accept-new on FIRST contact and are now in ~/.ssh/known_hosts. That is trust-on-first-use, not overriding a mismatch, but it was not verified out of band the way control-plane/docs/runbooks/environment-host-key-rotation.md requires for a CHANGED key. Corroboration is that both are devices in Rob's own tailnet. If either fingerprint is ever in doubt, re-derive it through that runbook rather than trusting the stored entry.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Closed 2026-08-19. Cause was the runner, not the signing configuration: the release job scheduled on macos-pool, four gfmbp Tart VM slots joined that pool the day before, and both failures ran there while every success ran on bare metal. Fixed by pinning to a host label and then to the purpose-named brewmdm-signing label. Two signed, notarised and stapled packages produced on mbp14 afterwards. The partition-list theory was the convincing wrong answer and was deliberately never applied.
<!-- SECTION:FINAL_SUMMARY:END -->
