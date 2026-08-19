---
id: BMA-0033
title: 'Spike: prefix-wrapper command observation on Linux'
status: Done
assignee: []
created_date: '2026-08-17 09:17'
updated_date: '2026-08-19 01:52'
labels:
  - v2
  - scoping
milestone: m-2
dependencies: []
type: chore
ordinal: 33000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Spike for the v2 Linux programme (BMC-0044), from D14. **Deliverable is a written recommendation, not an implementation.** Do not fold this into an implementation lane.

## Why a spike rather than a design

The macOS observation point is `/etc/paths.d/00-brewmdm`, which is macOS `path_helper` and has no Linux counterpart. The obvious substitute, `/etc/profile.d`, is **materially weaker**: it is sourced by *login* shells, so most Linux terminal sessions and every `bash -c` miss it. Coverage would be patchier than macOS and hard to state honestly.

The observer binary itself ports cleanly — a Unix socket and NUL-delimited argv, no Darwin API. Only the anchor point is the problem.

## The option worth testing

Since D8 settled that the agent chowns the prefix anyway, **owning `brew` inside the prefix would catch every invocation regardless of shell or PATH — better coverage than macOS achieves.** It also crosses a line the macOS design drew deliberately: never modify the Homebrew install. That trade is the whole question.

## Three questions the spike must answer

1. **Does `brew update` or `brew upgrade` replace the wrapper?** If so, what reconciles it, and how is a window where observation is silently off detected rather than assumed absent?
2. **Is the boundary already crossed?** macOS never modifies the Homebrew install — but it does take ownership of the whole prefix. Argue explicitly whether prefix ownership already crosses that line or whether wrapping is a further step.
3. **Does it survive Homebrew 6 JSON-API mode?** Verified 2026-08-17 that `brew config` reports `Core tap: N/A` on Linux — there is no local core tap checkout, so anything assuming one is wrong on both platforms.

## Related, and read before starting

BMA-0005 (`Ship brew command telemetry: containment gate plus PATH shim`, Parked) holds the macOS design and the settled contract in `docs/brew-command-path-shim.md`. Its unresolved uninstall edge — an open Bash 3.2 process retaining a hashed wrapper pathname after removal — is macOS-specific but the shape of the problem recurs.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 A written recommendation exists naming one approach, with the coverage it actually achieves stated as a measured percentage of invocation paths rather than an adjective
- [x] #2 All three questions above are answered from experiment on a real Linux host, not from documentation
- [x] #3 The recommendation states explicitly whether it modifies the Homebrew install and, if so, argues why that is acceptable here when it is refused on macOS
- [x] #4 If the recommendation is to defer, it says what would change the answer, so the deferral is a decision rather than an absence of one
- [x] #5 No implementation lands from this task
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [x] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Wave 47 real-host experiment used a disposable native-arm64 Ubuntu 24.04.4 OrbStack container with Homebrew 6.0.18. A regular-file wrapper replaced /home/linuxbrew/.linuxbrew/bin/brew, forwarded to the original repository binary and recorded a fixed marker. It observed 4/6 controlled invocation paths (66.7%): canonical PATH, sh -c, bash -c and the absolute prefix/bin path. It missed 2/6 (33.3%): PATH preferring prefix/Homebrew/bin and the absolute repository binary. This is controlled-path coverage, not a fleet-wide percentage. `brew update` and `brew upgrade` both exited 0, invoked the wrapper, and preserved it byte-identically at SHA-256 fcf363a185e5cd4b7a213807499466222737bcd49fef73be06b30f9016ada035. Replacing it with the native symlink made a successful brew --version produce zero markers; restoration resumed observation. Loss is therefore silent until an integrity validator checks type, owner, mode and digest. Prefix ownership is custody only; replacing the command symlink changes executable resolution and is a further installation mutation. Homebrew 6 JSON API behavior did not provide a stable core-tap invariant: with the local checkout moved aside, brew config reported Core tap: N/A, while brew info --json=v2 still worked and recreated a core checkout. Direct wrapper integrity cannot depend on tap state. The container was restored to its original symlink and removed; no oli host or CT 130 was touched.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Recommendation: defer the Linux prefix-bin wrapper. Resume only when the Linux lifecycle has a named reconciler and an observable maximum unavailable window bounded by scheduler period plus one validation interval, publishing unavailable rather than assuming zero loss. The experiment measured 66.7% controlled-path coverage, showed update/upgrade preserved the wrapper, and also proved silent bypass and silent wrapper replacement remain possible. No implementation landed.

Wave 47 associated the spike with the final integrated Scripts/check.sh success from eb5ef50a91ab8a1df9b99de4c576aa202fad6614 and exact-head CI run 32206136059. The recommendation remains defer: resume only with a named lifecycle reconciler and a bounded, observable maximum outage window. No implementation landed, as required.
<!-- SECTION:FINAL_SUMMARY:END -->
