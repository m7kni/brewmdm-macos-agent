---
id: BMA-0040
title: >-
  Decide whether the immutable enrolment binding needs a keyed integrity tag
  rather than an unkeyed SHA-256
status: To Do
assignee: []
created_date: '2026-08-19 14:01'
labels:
  - security
dependencies: []
priority: medium
ordinal: 42000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
`BrewMDMEnrollmentBindingStore.encode` appends a bare `SHA256.hash(data: body)` over the record body, and `decode` accepts any file whose trailing 32 bytes match that recomputation. The digest is integrity-against-corruption only; it authenticates nothing.

Consequence, proven live on macos27 on 2026-08-19 while closing BMA-0038's live half: a forged `enrollment-binding.v3` carrying a different platform/prefix pair and a recomputed digest decodes as a valid binding. The daemon then correctly refuses it with `cause=binding-conflict` and fails closed, so the immutability contract holds -- but it holds because of the comparison against the machine's own authority, NOT because the file resists substitution.

This is deliberately filed as a question, not a defect. The file is mode 0600 owned by `brewmdm` in a root-owned directory, so the attacker who can rewrite it is already local root, and local root can equally replace the daemon binary. The judgement to make is whether the immutable binding is meant to be defence-in-depth against exactly that, in which case an unkeyed checksum is the wrong primitive and the tag should be keyed by material the root helper holds.

Do not treat the live forgery as an exploit report. It was a deliberate test of BMA-0038 AC #4/#6 run with the original restored byte-exactly afterwards, and it is the reason the negative proof exists at all.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 A written decision records whether the binding's integrity tag stays unkeyed or becomes keyed, and states which threat model that choice answers
- [ ] #2 If keyed: the key is held by the root helper within its existing signing-only boundary, no new mach service or privilege path is added, and a test proves a binding forged with a recomputed unkeyed digest is refused at decode rather than at the platform/prefix comparison
- [ ] #3 If unkeyed is kept: the reasoning is recorded in the store's own source so the next reader does not re-open it, and BMA-0038's live finding is cited
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->
