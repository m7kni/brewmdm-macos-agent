---
id: BMA-0009
title: Bootstrap Homebrew via the official installer when absent
status: Parked
assignee: []
created_date: '2026-08-14 15:44'
updated_date: '2026-08-19 15:31'
labels:
  - homebrew-bootstrap
  - backlog
milestone: wave36
dependencies: []
references:
  - docs/history/issues/0062.md
ordinal: 9000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
## What this is — backlog, not started

The agent installer package currently requires Homebrew to already exist: `preinstall` checks for a real prefix at `/opt/homebrew` and refuses otherwise (`preinstall: /opt/homebrew missing or not a real Homebrew prefix; BrewMDM requires Homebrew.`). **That guard is correct and must survive whatever this becomes** — failing closed beats installing an agent that can't manage anything. The problem is the product's first-run story is "go install Homebrew yourself, then come back", which is a bad experience for exactly the operator BrewMDM is for: someone rolling this onto machines that don't have it yet.

Proposal: when Homebrew is absent, bootstrap it via the **official installer** rather than refusing.

## Why it's worth doing

Live evidence from the 2026-08-12 lab rebuild: both endpoints were freshly imaged, the package refused on both, and installing Homebrew by hand took **over forty minutes per machine** — almost all of it Xcode Command Line Tools, which the official installer pulls automatically when absent. On a real fleet that's forty minutes of admin attention per machine, times the fleet, before BrewMDM has managed anything.

## What makes this harder than it looks (each has to be answered before writing code)

- **The installer runs as root; Homebrew must not be owned by root.** Package scripts execute as root, but the official installer expects an admin user and creates a prefix owned by that user. Getting this wrong produces a prefix nothing can write to — worse than no prefix, because it fails later during ordinary operation instead of at install time. Whichever account ends up owning `/opt/homebrew` is a deliberate decision, and it interacts with the containment coordinator's execution identity.
- **It needs network access at install time, to a third party.** Today's package installs from a local file with no egress. Fetching and executing a remote script during installation is a real change to the product's trust surface and should be a stated, reviewable property. It also directly conflicts with the restricted-egress direction in control-plane#85 — a fleet that can't reach the bottle CDN can't run the installer either.
- **It can take tens of minutes with no progress signal**, and a silent forty-minute install looks hung and will get killed by someone assuming it's stuck.
- **Architecture and prefix**: `/opt/homebrew` on Apple silicon, `/usr/local` on Intel; the existing guard already hardcodes the former, so a bootstrap has to handle both or state explicitly that Intel is unsupported.
- **It should probably not be unconditional** — an operator installing onto a machine where Homebrew was deliberately removed, or where a specific prefix is managed by something else, shouldn't get one appearing. Worth deciding between a package variant, an installer choice, and an install-time preference.

## Linked design direction (Rob, 2026-08-12)

The network-dependency objection is the biggest one, and there's an existing far-future backlog item, control-plane#55, for the control plane to serve the agent package rather than a human carrying a local file to the machine. Extending that to also serve a **pinned, digest-verified copy of the official installer** answers the objection directly: the endpoint only ever talks to its own control plane, the operator can see exactly which installer revision their fleet runs, and an egress-restricted site works because no third party is in the path. Scope and trust model for that live on control-plane#55, which owns the design; the constraint carried over here is unchanged: **the official installer, pinned and verified, never a vendored or repackaged Homebrew.**

**Both remain backlog.** Neither this issue nor control-plane#55 is to be started from that decision alone — this stays a backlog item, not an active blocker on anything.

## Explicitly out of scope

Vendoring, mirroring or repackaging Homebrew itself; any bootstrap path that isn't the official installer; solving restricted-egress fleets in general (that's control-plane#85's problem).

Migrated from GitHub issue #62; full original at docs/history/issues/0062.md.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 A decision is recorded for prefix ownership, and a test proves the resulting prefix is writable by the identity that actually runs brew.
- [ ] #2 The network dependency is explicit: documented as a property of the installing package, and absent from any path that runs without it.
- [x] #3 Bootstrapping is opt-in by a recorded mechanism, not unconditional.
- [ ] #4 The existing fail-closed guard still refuses when bootstrapping is not selected or not possible. It is not replaced.
- [ ] #5 A slow or failed bootstrap leaves the machine in a state a second attempt can recover from, with no partial prefix.
- [x] #6 Intel is either handled or explicitly refused with a reason.
- [ ] #7 Live proof on a freshly imaged endpoint with no Homebrew and no Command Line Tools.
<!-- AC:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Wave 36 decision boundary: implement bootstrap, if resumed, as a distinct opt-in BrewMDM Homebrew Bootstrap package for Apple silicon. It uses the official Homebrew macOS .pkg configured for the brewmdm service account, verifies pinned local material by exact SHA-256 and size before fixed-argv installer execution, journals recoverable phases, then invokes the ordinary package and existing ownership lifecycle. The ordinary package remains network-free and its current absent-prefix refusal remains unchanged. Intel is explicitly unsupported because current packaging, process execution, PATH, containment and ownership seams all assume /opt/homebrew.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Read-only Wave 36 assessment. Prefix ownership and execution identity remain brewmdm; root and console-user ownership are rejected because both daemon and containment execution run as brewmdm. The opt-in mechanism is a distinct bootstrap artifact and receipt, not a preference that changes the normal package. Use the official Homebrew .pkg and its documented HOMEBREW_PKG_USER plist seam, not install.sh executed as root. Recovery requires a root-only lock and atomic phase journal, identity-bounded cleanup of a newly created empty prefix, strict material digest/size/kind verification, and closed progress events with elapsed heartbeats. No code, package, network request, host mutation, signing, notarisation or live install was performed. Unproved: official-pkg behavior without Command Line Tools, tolerance of a pre-created empty prefix, material delivery/authentication, signed packaging and fresh-image behavior.

Wave 48 fallback disposition: NOT STARTED. Live re-check confirmed BMC-0003 remains Parked and explicitly says it is far-future, not startable from a backlog sweep, and must begin with a Rob-prioritised research/scoping brainstorm. That task still owns the authenticated pinned installer-asset metadata and first-install delivery/trust route required by this implementation. BMA-0009 therefore remains Parked at its existing concrete resume boundary; no source, package, network, host or endpoint work ran.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Wave 36 settled the local agent-side contract: distinct opt-in bootstrap artifact, brewmdm-owned Apple-silicon prefix, official pkg, normal package unchanged and Intel refused. Parked before implementation because BMC-0003 owns the mandatory authenticated material-delivery and trust design, while signed/notarised packaging and the required fresh-image live proof are forbidden this wave. Resume after BMC-0003 supplies the pinned asset metadata and delivery route, then implement the local state machine and obtain authorised signed-package fresh-host proof.
<!-- SECTION:FINAL_SUMMARY:END -->
