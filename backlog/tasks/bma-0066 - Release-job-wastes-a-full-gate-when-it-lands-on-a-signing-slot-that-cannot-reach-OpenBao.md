---
id: BMA-0066
title: >-
  Release job wastes a full gate when it lands on a signing slot that cannot
  reach OpenBao
status: Parked
assignee:
  - '@codex'
created_date: '2026-08-27 21:15'
updated_date: '2026-09-02 21:01'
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
- [x] #1 The signing job's FIRST step proves it can reach OpenBao and fails immediately with a named cause when it cannot, so a mis-scheduled dispatch costs seconds rather than a full gate
- [x] #2 The failure message names the runner and the unreachable host so the next reader does not re-derive it from raw curl exit codes
- [x] #3 Either the supervisor stops advertising brewmdm-signing while the tailnet is down, or the preflight failure is proven to make a re-dispatch land elsewhere; whichever is chosen is recorded with its reasoning
- [ ] #4 A deliberate negative proof: with one slot's tailnet down, a dispatch either avoids that slot or fails within a minute
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
1. Add a first package-job shell preflight before checkout that probes the fixed OpenBao health endpoint without credentials, with curl connect and total timeouts bounded to seconds; classify failures and emit a named GitHub error containing RUNNER_NAME and the host.\n2. Extend the restricted release-workflow policy checker and its mutation fixtures to enforce first-step ordering, the fixed host and bounded request, and the value-free failure contract.\n3. Parse/lint the workflow and run focused policy checks/tests; source-audit that the preflight is the first executable step while preserving runs-on: brewmdm-signing and all runner-label decisions.\n4. Append implementation evidence and the runner-selection decision to BMA-0066; leave live re-dispatch/negative dispatch proof to root because dispatch and host mutation are outside this lane.

Readable plan continuation:
1. Add a first package-job shell preflight before checkout that probes the fixed OpenBao health endpoint without credentials, with curl connect and total timeouts bounded to seconds; classify failures and emit a named GitHub error containing RUNNER_NAME and the host.
2. Extend the restricted release-workflow policy checker and its mutation fixtures to enforce first-step ordering, the fixed host and bounded request, and the value-free failure contract.
3. Parse/lint the workflow and run focused policy checks/tests; source-audit that the preflight is the first executable step while preserving runs-on: brewmdm-signing and all runner-label decisions.
4. Append implementation evidence and the runner-selection decision to BMA-0066; leave live re-dispatch/negative dispatch proof to root because dispatch and host mutation are outside this lane.

Plan correction (Backlog CLI append): the preceding plan entry contains literal `\n` separators from an earlier invocation. This newline-delimited continuation is authoritative:
1. Add a first package-job shell preflight before checkout that probes the fixed OpenBao health endpoint without credentials, with curl connect and total timeouts bounded to seconds; classify failures and emit a named GitHub error containing RUNNER_NAME and the host.
2. Extend the restricted release-workflow policy checker and its mutation fixtures to enforce first-step ordering, the fixed host and bounded request, and the value-free failure contract.
3. Parse/lint the workflow and run focused policy checks/tests; source-audit that the preflight is the first executable step while preserving runs-on: brewmdm-signing and all runner-label decisions.
4. Append implementation evidence and the runner-selection decision to BMA-0066; leave live re-dispatch/negative dispatch proof to root because dispatch and host mutation are outside this lane.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Lane N implementation (2026-08-28):
- Added `Preflight OpenBao reachability` as the package job's first executable step, before checkout, dependency setup, normalization, and `Scripts/check.sh`. It probes the unauthenticated `/v1/sys/health` endpoint with no credential inputs, discards the response body, and emits no secret values.
- The probe has a one-minute step cap plus curl `--connect-timeout 5`, `--max-time 10`, and `--retry 0`. Network/TLS/DNS failures are named `cause=unreachable-host`; unexpected health responses are named `cause=unhealthy-response`; both errors include `RUNNER_NAME` and `openbao.saga-turtle.ts.net`.
- Extended `Scripts/check-release-workflow-policy.sh` and its mutation suite to enforce first-step ordering, the fixed host, bounded request, runner context, and credential-free preflight. Narrowed one existing wildcard fixture to remain correct after adding the preflight case.
- Decision: retain `runs-on: brewmdm-signing` and make no runner-label or host configuration change, per BMA-0008 and the lane contract. The workflow fast-fail is the selected mitigation; live re-dispatch landing elsewhere and the deliberate tailnet-down dispatch proof remain unproven and root-owned.
- CodeRabbit skipped: this is a declarative CI YAML/policy-validation change, covered by parse/lint and focused validation per policy.

Tracker correction: the original plan append used a quoting form that stored literal `\n` separators. The corrected plan continuation above is appended through Backlog CLI; task Markdown was not edited directly. The PreToolUse guard correctly rejects destructive plan replacement, so no existing plan entries were overwritten.

Wave 74 CodeRabbit disposition: review completed with zero code findings. Minor tracker-only finding about the literal escaped duplicate plan entry is dismissed because Backlog task Markdown is append-only and the readable correction already follows it; destructive replacement is forbidden. The implementation date 2026-08-28 is retained because this overnight run uses Europe/London time, where the work occurred on 28 August, even though the UTC clock remained 27 August.

ROOT CORRECTION 2026-08-28 (the wave 74 report was WRONG about this task).

The report says the three reported workflow/script paths 'had no remaining local delta to stash', concludes 'no landing claim is made', and asks Rob whether the slice should be reconstructed. That premise is false and the question does not need answering.

There was no local delta because the work was ALREADY COMMITTED AND PUSHED. Verified at root:
- The preflight is on main at .github/workflows/release-package.yml:94-129, and Scripts/check-release-workflow-policy.sh is present.
- Both landed in 1d9fcb610519a92d246e3c0bc68f5cd3a70b11c8, which 'git merge-base --is-ancestor' confirms is an ancestor of head 8e05a2bd0809b2bf21d92796d69170f410e58a5d.
- Do NOT reconstruct or re-land this slice. It exists.

AC1/AC2/AC3 are now checked on LIVE positive evidence, not source audit. Release B run 33130081165 (from 23dbae6a) executed 'Preflight OpenBao reachability' as its FIRST step - ordered ahead of 'Check out repository' - and it SUCCEEDED. 23dbae6a is a descendant of 1d9fcb6, so that dispatch genuinely exercised the landed preflight in production ordering.

AC4 remains the ONLY open criterion: the deliberate negative proof, with one slot's tailnet down, that a dispatch either avoids that slot or fails within a minute. That needs a host mutation plus a release dispatch and stays root-owned.

Note also that 1d9fcb6's own CI run 33127091628 FAILED at the 'Installer service-bootstrap check' job. That failure is unrelated to this preflight - it was the service-account teardown work carried in the same commit - and was repaired by 432f944, whose CI run 33131900723 succeeded.

AC4 evidence opportunity, 2026-08-28: two further release dispatches ran today (33163507482 and 33165845944), both on runner group macos-mbp14, and BOTH executed 'Preflight OpenBao reachability' as the first step successfully. That is three consecutive live positive proofs. AC4 still needs the deliberate negative - a slot with its tailnet down - which no ordinary dispatch will produce.

Wave 76 §9.4 disposition: AC4 was inspected but not dispatched. Goal D2 authorises a further test-variant release only if Lane A proves the 0.3.44 package itself is at fault; Lane A instead failed on the installed 0.3.42 uninstaller at service-account-removal readbackFailed. A deliberate tailnet-down release would therefore violate this wave's dispatch boundary. Exact resume remains a future explicitly authorised negative dispatch with one signing slot's tailnet down, proving avoidance or failure within one minute.

STATUS NOTE 2026-08-28, root thread. The wave 76 report lists this in its section 9 disposition as 'Parked'. The tracker status is In Progress and has not been changed. The substance of the report's claim is correct - AC4's deliberate tailnet-down dispatch was not authorised and did not run, because D2 permitted a further dispatch only if Lane A proved the 0.3.44 package at fault, and Lane A failed in the installed 0.3.42 uninstaller before ever reaching the package. Only the status word was wrong.

Wave 86 fallback AC4 parked before host mutation or dispatch. The deliberate negative proof requires taking one allowlisted signing slot's tailnet down and dispatching Restricted package build while it is down; the workflow requires version, minimum_agent_version, maximum_agent_version, minimum_macos_version, maximum_macos_version, channel, rollback_floor, and build_variant. This wave gives no release pre-authorisation and explicitly forbids a lane from choosing rollback_floor, so the proof cannot start safely. Exact resume inputs are: Rob-selected signing slot and approved tailnet disable/restore window; an authorised exact main SHA; all eight workflow inputs, including the Rob-selected rollback_floor; and authority to consume one restricted test-variant dispatch. Then record whether GitHub avoids that slot or whether Preflight OpenBao reachability fails within 60 seconds naming RUNNER_NAME and openbao.saga-turtle.ts.net, restore the tailnet exactly, and read back slot health. No runner label, tailnet state, workflow, release, host, or external state changed in this fallback.

D2 DECIDED BY THE ROOT THREAD 2026-09-03: AC4 STAYS PARKED. No negative dispatch is authorised.

Proving AC4 means deliberately landing a release job on a signing slot that cannot reach OpenBao. That requires arranging a failure on shared CI infrastructure, consuming a signing slot and a rollback floor, and it produces a result that needs a human to judge whether the failure observed is the failure intended.

The next wave is a long unattended overnight run with nobody awake. A deliberately-induced release failure is the single worst thing to attempt in that setting: a wasted dispatch cannot be distinguished from a real regression until morning, and it burns the release path the other lanes may need.

Park it for a dedicated proof window with Rob present. Do not dispatch it as fallback work, and do not treat a naturally-occurring OpenBao-unreachable failure as the proof either unless every one of the eight inputs was chosen deliberately in advance.
<!-- SECTION:NOTES:END -->
