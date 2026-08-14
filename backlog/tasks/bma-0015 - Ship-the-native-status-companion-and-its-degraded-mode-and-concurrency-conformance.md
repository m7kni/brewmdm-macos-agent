---
id: BMA-0015
title: >-
  Ship the native status companion and its degraded-mode and concurrency
  conformance
status: Done
assignee: []
created_date: '2026-08-14 15:50'
labels:
  - historical
dependencies: []
ordinal: 15000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
## What and why

Shipped `BrewMDM.app`, a minimal SwiftUI local daemon-status/enrollment companion packaged as a third independently-signed sibling bundle, then formalized it as a strictly read-only status surface — explicitly not a second control plane or a duplicate of the web Owner console — and froze its mutation boundary and three-bundle packaging layout. Follow-on issues hardened its degraded-mode behaviour, accessibility announcements, a diagnostics-copy privacy boundary, and two view-model concurrency races.

## Privilege boundary (hard constraint, stated in full)

The companion app owns no BrewMDM user/Owner or endpoint device identity, and no credential, entitlement, keychain item, device key, enrollment binding, policy, session, or remote-operation capability. Its only IPC is one bounded request, `BrewMDMDaemonStatusClient.status()`, to `uk.brewmdm.daemon.status`. It must never contact the root helper, the containment coordinator/bundle, the agent transport, the operation journal, or the Homebrew runner, and has no Secure Enclave, fallback, OS-version branch, admin-prompt, helper, or command authority. It must not invoke `brewmdmd`, `brewmdm-containment`, Homebrew, shell commands, or launchd; must not read or write policy, journal, enrolment-binding, report-latch, root-key, or device-session material; and must not refresh policy, start or approve enrolment, create a session, retry a report, repair install state, or receive operation offers. Any future user-initiated local action needs a separately frozen authority contract — no retry, repair, sync, run-now, or privileged-action button is implied by this shape.

## Decisions from the follow-on hardening issues (with reasons)

- Main-window selection-resolution was extracted into a pure `BrewMDMMainDestination` helper specifically so the fallback contract (Software/Activity/Enrollment fall back to Overview when disconnected; Software also falls back on starting/failed-closed) can be regression-tested independent of the view.
- Operation start/finish VoiceOver announcements are deduplicated: starts reuse the existing action title, and finishes combine target identity with the existing closed terminal-state vocabulary (example: "homebrew/core/example, Succeeded") — deliberately narrower than inventing a second operation-copy catalogue. Rule pinned by test: an initial already-running snapshot must never manufacture a synthetic transition; only a later *observed* start or terminal transition announces. Identity/state equality dedups repeated refreshes without coupling to indeterminate progress-bar motion; a new operation identity resets dedup without replaying its initial state. Deliberately excluded: progress fraction/ETA, operation history, notification-permission surface.
- Copied diagnostics text must never include the locator code, verification URI, locator expiry, or a remote operation UUID — only the approved bounded diagnostic fields (connection, state, snapshot-state, bounded operation summary). This is now enforced by a regression test using unmistakable sentinel values specifically so an empty-output false pass is impossible. No production leak was actually found — the existing code was already correct; the test is a durable guard against regression.
- Two separate view-model races were fixed under the same pattern — "reserve/fence state before an await that yields, not just before it": (1) `refreshCatalogue`/`refresh` each await notification delivery mid-refresh, and every state mutation performed *after* such an awaited notification must be independently generation-fenced, because a single fence before the await is not sufficient — an older suspended task can resume after a newer refresh has already completed and overwrite its state. (2) `deliverRequestNotifications` must snapshot the previous request map and advance `lastObservedRequests` synchronously, *before* its first awaited delivery — advancing it only after delivery left a window where a second overlapping refresh could read the same stale baseline and re-deliver the same terminal transition (e.g. duplicate "Software request approved" notifications).

## Traps

This repository has no Swift-format lint in its complete check script; one status-view-model test file intentionally keeps a pre-existing four-space style, and running a standalone strict formatter against it reports unrelated whole-file legacy formatting. Do not bulk-reformat pre-existing files to "fix" this — it widens blast radius for no behavioral value. New code should follow the file's existing style; acceptance for this class of change is focused tests plus changed-hunk/diff checks plus the repository gate, not a whole-file format pass.

## Negative results

- Exact-SHA hosted CI for both the initial companion ship and its read-only formalization was refused before any step executed, by the GitHub repository account's billing/spending-limit gate (runs `31058910117` and `31069956341`) — no hosted-CI-green claim was made for either, only local verification/gate evidence.
- The main-window destination-repair fix's evidence boundary is stated explicitly as source/test only — no protocol/XPC, no GUI automation, no VM-visible or signed-package claim.

## Non-guessable specifics

- Bundle/signing identifier `uk.brewmdm.app`; the daemon status listener accepts exactly the signed same-Team set `{uk.brewmdm.cli, uk.brewmdm.app}` — never a wildcard/prefix/team-only requirement; the app independently pins the daemon identity to `uk.brewmdm.daemon`.
- Packaged at `/Applications/BrewMDM.app`, signed independently with the existing Developer ID Application identity, hardened runtime, no embedded daemon profile or keychain entitlement, strict non-relocatable PackageKit component; uninstall removes only the app, adding no LaunchAgent/Login Item/helper.
- Sibling bundle layout: `/Applications/BrewMDM.app`, `/Library/Application Support/BrewMDM/BrewMDMDaemon.app`, `/Library/Application Support/BrewMDM/BrewMDMContainment.app`. The containment app stays a sibling specifically so daemon re-signing cannot invalidate it; the daemon and containment bundles share a dedicated provisioning profile and narrow keychain access group, while the GUI (`uk.brewmdm.app`) has hardened runtime, no embedded provisioning profile, no `keychain-access-groups` entitlement, and no access to that profile.
- Required enrollment-screen copy, sourced from `design/strings.md`: "Send the code to whoever administers your Macs."; "They approve this Mac in the BrewMDM console. It cannot be approved here."; "You get a notification, and the menu-bar icon stops asking for approval."; "You can close this window. BrewMDM keeps waiting in the menu bar." Preserved constraints: code/expiry remains one non-live VoiceOver stop; Copy code remains separately actionable; no approval action was added (enrollment authority unchanged).

Condensed from GitHub issues #8, #9, #23, #25, #26, #27, #28, #33; originals at docs/history/issues/NNNN.md.
<!-- SECTION:DESCRIPTION:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Shipped `BrewMDM.app`, the read-only local daemon-status companion, formalized its strict no-mutation privilege boundary and three-bundle packaging layout, then fixed its degraded-mode window-selection fallback, enrollment-screen guidance copy, VoiceOver operation announcements, a diagnostics-copy privacy leak (none found, guarded by test), and two view-model refresh races. From GitHub issues #8, #9, #23, #25, #26, #27, #28, #33.
<!-- SECTION:FINAL_SUMMARY:END -->
