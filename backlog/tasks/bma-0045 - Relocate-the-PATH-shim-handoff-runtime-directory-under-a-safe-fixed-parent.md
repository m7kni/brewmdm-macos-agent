---
id: BMA-0045
title: Relocate the PATH-shim handoff runtime directory under a safe fixed parent
status: To Do
assignee: []
created_date: '2026-08-23 21:44'
labels:
  - path-shim
  - security
dependencies: []
references:
  - BMA-0044
priority: high
type: task
ordinal: 47000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
The PATH-shim activation path currently provisions /private/var/run/brewmdm, while /private/var/run is root:daemon 775 on stock macOS. A daemon-group process can rename the handoff directory, and the lifecycle correctly rejects that group-writable ancestor. Move the socket to a dedicated fixed runtime directory under a safe parent without weakening the invariant, reusing the service HOME or root-only installer state, or making the PATH shim available in this task.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 The fixed runtime directory and socket path are frozen under a parent whose complete ancestor chain is owner-verified, free of set-ID bits, and neither group- nor other-writable before the leaf is created or trusted
- [ ] #2 The runtime leaf is descriptor-provisioned and read back with exact owner, service group, and mode; symlinks, pathname substitution, unexpected ownership, set-ID bits, or unsafe parent modes fail closed
- [ ] #3 Install lifecycle, daemon receiver, and unprivileged observer use one identical socket pathname, with no stale /private/var/run/brewmdm producer or consumer
- [ ] #4 The non-root daemon can bind and drain the socket, and an unprivileged observer can send the fixed bounded record without gaining directory mutation authority
- [ ] #5 Unsafe runtime-path state degrades shim status to unavailable and cannot fail package installation or alter native brew execution
- [ ] #6 Existing /private/var/run/brewmdm state receives an explicit install, upgrade, and uninstall disposition without following or trusting substituted paths
- [ ] #7 Production-root filesystem coverage exercises the actual fixed ancestor chain rather than only an injected temporary root
- [ ] #8 The task leaves the PATH shim inert: no successful native probe, paths.d activation, or first-live activation is part of this increment
- [ ] #9 No protocol, credential, root-helper, signing, cask, or package-operation HOME authority changes
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->
