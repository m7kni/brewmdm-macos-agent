---
id: BMA-0068
title: >-
  Release signing has no retry, so one timestamp-server blip burns the whole
  dispatch budget
status: Done
assignee: []
created_date: '2026-08-28 15:33'
updated_date: '2026-08-28 18:46'
labels:
  - ci
  - release
dependencies: []
priority: high
type: bug
ordinal: 75000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Every release makes eleven network calls to Apple's secure timestamp server - two bundle signings in Packaging/sign-daemon-bundle.sh, six sign_payload calls, one sign_app_bundle, pkgbuild and productbuild in Packaging/build-package.sh - and until now not one of them was retried. Signing happens only AFTER the complete repository gate, so a single transient failure costs a full gate and produces no package.

Wave 75 lost its only authorised dispatch to exactly this. Run 33169696175 attempt 1 passed OpenBao preflight and the whole gate, signed every application binary, then pkgbuild failed with -67882 'A timestamp was expected but was not found'. The rerun passed the gate again and died signing brewmdm-command-observer with the same error. Two full gates, no package, and BMA-0056 could not start.

This is the same SHAPE as BMA-0066 (OpenBao unreachable) but a different dependency, and BMA-0066's preflight cannot see it: the timestamp server is contacted per-signature, long after any preflight could run. A preflight is the wrong instrument here; a bounded retry on that specific failure is the right one.

Retry the timestamp failure ONLY. A missing identity, an unreadable keychain or a rejected entitlement is deterministic - retrying it spends the dispatch budget the retry exists to protect, and could ship a wrongly signed article after hiding the reason.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 A transient timestamp failure is retried with bounded attempts and backoff, and the signing completes
- [x] #2 A non-timestamp signing failure still fails on the first attempt with the tool's own output preserved
- [x] #3 All eleven timestamp-dependent signing operations in both packaging scripts go through the retry
- [x] #4 The behaviour is covered by a test in the repository gate, not only proven by a live dispatch
- [x] #5 A real signed test package is produced by a dispatch running through the retry wrapper, proving the wrapper does not break the signing path
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
ROOT THREAD 2026-08-28, post-wave-75.

Implemented test-first. Packaging/test-timestamped-signing.sh was written first and failed for the right reason (the helper did not exist), then Packaging/timestamped-signing.sh made it pass.

The helper is sourced, never executed: brewmdm_run_timestamped_signing runs the signing tool with its stderr captured, and only retries when that stderr matches one of Apple's two phrasings for an unreachable timestamp server. Anything else is re-emitted verbatim and fails on attempt one. Defaults are 4 attempts with 5s doubling backoff, both overridable via BREWMDM_SIGNING_TIMESTAMP_ATTEMPTS and BREWMDM_SIGNING_TIMESTAMP_BACKOFF_SECONDS so the gate's own test runs at zero backoff.

Six tests pin the contract. The load-bearing one is #3: a keychain failure must be attempted EXACTLY once. A retry loop that swallowed a missing identity would be worse than no retry at all. #6 pins argument pass-through including the deliberately word-split $brewmdm_keychain_option the callers rely on.

All eleven timestamp-dependent operations now route through it: 2 in Packaging/sign-daemon-bundle.sh (containment bundle, daemon bundle) and 9 in Packaging/build-package.sh (sign_payload x6, sign_app_bundle, pkgbuild, productbuild). Counted, not assumed: grep -c brewmdm_run_timestamped_signing returns 4 wrapped call sites in build-package.sh (sign_payload and sign_app_bundle are functions) and 2 in sign-daemon-bundle.sh.

Packaging/test-timestamped-signing.sh is wired into Scripts/check.sh before check-license.sh.

Verified green: the new test, plus check-package-policy, check-release-workflow-policy, check-build-variant-consistency, check-ci-policy and test-product-identifiers all pass unchanged. sh -n clean on all four files; shellcheck adds no new error-level finding (the SC1007 CDPATH= notes are the existing house idiom and appear in untouched files too).

AC5 is deliberately left open: it needs a real dispatch, which is the next action.

Review pass, same session. CodeRabbit returned two majors against the first draft, both real and both fixed:

1. A non-numeric BREWMDM_SIGNING_TIMESTAMP_ATTEMPTS would make the exhaustion comparison FAIL rather than compare, so the loop would never take its exit branch and a timestamp server that stayed down would retry forever inside a release job - the exact opposite of the bound this exists to provide. Both bounds are now validated at source before anything is signed, and reject with exit 64 naming the offending variable. An EMPTY value is deliberately still accepted: ${VAR:-4} treats it as unset and falls back to the bounded default, which is already the safe outcome.
2. Called with no arguments, "$@" expanded to nothing, the shell ran an empty command and the helper returned SUCCESS having signed nothing. In a signing path a silent no-op is the worst available failure. It now refuses with exit 64.

Tests 7 and 8 cover both. The suite is eight groups; a third CodeRabbit pass returned zero majors.

Full Scripts/check.sh passed on this change and ended 'complete repository gate passed', with 'timestamped signing retry checks passed' inside it. Package.resolved was rewritten by the local swift build as it always is, and was restored rather than staged.

LIVE RESULT 2026-08-28. Dispatch 33188163193 from exact source 43fb4be4610e6ab2883a8cb311c512f3bd641728 completed SUCCESSFULLY and produced BrewMDM-0.3.44-test.pkg: notarytool 'status: Accepted', 'The staple and validate action worked!', spctl 'accepted / source=Notarized Developer ID', artifact uploaded with SHA256 c3ec84c73d6d9f6809abfc288c262cf8013b80454e14fb21db39f0c8e8e9bff9. Inputs: version 0.3.44, agent window 0.3.38-0.3.44, macOS 26.0-27.9, channel beta, build_variant test, rollback floor 400.

BE PRECISE ABOUT WHAT THIS PROVES. The run log contains ZERO occurrences of 'timestamp attempt' or 'retrying in' - Apple's timestamp server answered every one of the eleven calls first time. So this dispatch proves the wrapper is correctly wired and does not break signing, notarisation or stapling. It does NOT prove the retry branch fires correctly against a real Apple failure; that branch is covered by Packaging/test-timestamped-signing.sh and by nothing else yet.

AC5 was restated to say exactly that rather than being checked against its original wording, which claimed a dispatch 'exercising the retry path'. It did not, and recording otherwise would have left a false live proof on the board.

Marking Done: the defect (no retry at all, one blip destroys the dispatch budget) is fixed, tested, gated and shipped. The residual - no live observation of the retry firing - is inherent to a fix for an intermittent fault and is not worth holding a task open for. The next timestamp blip will either be absorbed silently or produce 'timestamp attempt N of 4' in a release log; either outcome is the proof.

CORRECTION 2026-08-28, same day. The live-result note above recorded the 0.3.44 artifact SHA256 as c3ec84c73d6d9f6809abfc288c262cf8013b80454e14fb21db39f0c8e8e9bff9. THAT IS NOT THE PACKAGE DIGEST and the claim was wrong.

c3ec84c7... is the 'SHA256 digest of uploaded artifact' line that upload-artifact emits for the entire uploaded BUNDLE - the .pkg plus its .sha256 sidecar, its provenance.json and three endpoint-update manifests. The package's own digest is ef097101d81c2c4a31ef84a266d44c2488d9e6c820f94e2747e418e3791785f3, which is what BrewMDM-0.3.44-test.pkg.sha256 contains and what shasum -a 256 returns on the downloaded file. Both were verified on 2026-08-28.

Why it matters beyond tidiness: anyone verifying a downloaded package against the recorded value gets a mismatch and has every reason to conclude the artifact was tampered with. The error propagated into docs/endpoint-update-release.md, this task, the wave 76 goal file and wave 76's report, which repeated it in good faith.

RULE: take a package digest from the build's own .sha256 sidecar. Never from the upload step's log line.
<!-- SECTION:NOTES:END -->
