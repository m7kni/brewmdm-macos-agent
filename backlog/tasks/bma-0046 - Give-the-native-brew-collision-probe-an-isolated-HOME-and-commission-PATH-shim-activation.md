---
id: BMA-0046
title: >-
  Give the native brew collision probe an isolated HOME and commission PATH-shim
  activation
status: Parked
assignee: []
created_date: '2026-08-23 21:44'
updated_date: '2026-08-24 16:32'
labels:
  - path-shim
  - security
dependencies:
  - BMA-0045
references:
  - BMA-0044
  - BMA-0005
priority: high
type: task
ordinal: 48000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
DarwinBrewCommandPathShimProbe invokes fixed native brew --version with an empty environment, so Homebrew refuses because HOME is unset. Supplying /var/root allows the probe but grants persistent root-account configuration and credential authority and can activate the PATH shim for the first time. Give the probe a minimal allowlisted environment with an owner-verified empty authority HOME. Task creation does not grant first-live activation authority.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 Fixed native /opt/homebrew/bin/brew --version succeeds on a stock lab Mac with Homebrew present and no collision, using a non-empty HOME that points to an initially empty owner-verified authority directory
- [ ] #2 The probe HOME is not /var/root, /var/db/brewmdm, any login user home, or an inherited value; its parent, owner, mode, descriptor identity, cleanup, and residue behavior are frozen and tested
- [ ] #3 The probe environment is an explicit allowlist and supplies no ambient credential helper, Git, SSH, netrc, askpass, keychain selector, XDG configuration, or interactive input authority
- [ ] #4 Probe failure, timeout, oversized output, malformed version output, signing-verification failure, or HOME provisioning failure produces unavailable status and cannot fail package installation
- [ ] #5 Existing external-manager collision detection remains unchanged and prevents activation when detected
- [ ] #6 Activation is impossible unless BMA-0045 is complete and runtime-directory readback succeeds before paths.d activation
- [ ] #7 A signed lab hand-install proves package installation succeeds, the expected shim availability transition occurs, native brew argv, stdio, and exit behavior remain failure-open, and the observation socket works at the new fixed path
- [ ] #8 Package-operation HOME, cache and log continuity, endpoint-secret protection, cask refusal, protocol, root-helper, and signing authority remain unchanged
- [ ] #9 Focused probe and lifecycle coverage plus the complete repository gate pass, and exact-head CI is green
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
ROB DECISION 2026-08-24: FIRST-LIVE PATH-SHIM ACTIVATION AUTHORISED on macos26 AND macos27 for wave 63, against the recommendation to defer it. This is the explicit commissioning AC6 and the task description require - BrewMDM's brew may go ahead of Homebrew in PATH for the first time on any endpoint, on those two hosts only. Preconditions are unchanged and binding: BMA-0045 must be complete and its runtime-directory readback must succeed before paths.d activation, external-manager collision detection must still prevent activation when it fires, and native brew argv/stdio/exit behaviour must remain failure-open. No other host is in scope; the standing fence is macos26, macos27, the staging host and mbp14.

Wave 64 dependency park: BMA-0045 did not reach Done or a live runtime-directory readback, so the authorised first-live PATH-shim activation was not started. Release A remains unused. Resume only after BMA-0045 lands, exact-head CI is green, and live runtime-directory readback succeeds on the allowlisted endpoints.

WAVE 65 DEPENDENCY PARK, 2026-08-24. BMA-0045 parked before mutation because its required security regression tests conflict with wave-65 exclusive Tests/ ownership. No activation, release dispatch, endpoint mutation, or stash application occurred. Resume only after BMA-0045 lands, its exact-head CI is green, and live runtime-directory readback succeeds; then begin the isolated-HOME repair and first-live activation exactly as commissioned.
<!-- SECTION:NOTES:END -->
