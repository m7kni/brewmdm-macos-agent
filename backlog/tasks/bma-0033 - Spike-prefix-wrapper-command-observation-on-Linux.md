---
id: BMA-0033
title: 'Spike: prefix-wrapper command observation on Linux'
status: To Do
assignee: []
created_date: '2026-08-17 09:17'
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
- [ ] #1 A written recommendation exists naming one approach, with the coverage it actually achieves stated as a measured percentage of invocation paths rather than an adjective
- [ ] #2 All three questions above are answered from experiment on a real Linux host, not from documentation
- [ ] #3 The recommendation states explicitly whether it modifies the Homebrew install and, if so, argues why that is acceptable here when it is refused on macOS
- [ ] #4 If the recommendation is to defer, it says what would change the answer, so the deferral is a decision rather than an absence of one
- [ ] #5 No implementation lands from this task
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->
