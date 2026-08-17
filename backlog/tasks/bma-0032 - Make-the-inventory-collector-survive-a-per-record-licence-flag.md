---
id: BMA-0032
title: Make the inventory collector survive a per-record licence flag
status: To Do
assignee: []
created_date: '2026-08-17 09:17'
labels:
  - v2
milestone: m-2
dependencies: []
type: feature
ordinal: 32000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Consumer half of BMP-0007 (protocol). Phase 0 of the v2 Linux programme (BMC-0044), and a live macOS fix in its own right.

## What is wrong today

`HomebrewInventoryCollector.collect` wraps the whole projection in one `do/catch` and maps **any** failure to `.invalidInventorySource`:

```swift
do {
    installed = try HomebrewInventorySourceV2.decodeAndProject(inventoryOutput.stdout)
    ...
} catch {
    throw HomebrewInventoryCollectorError.invalidInventorySource
}
```

There is no per-record skip, so one over-long licence expression discards the entire snapshot and the endpoint reports no inventory at all. Verified 2026-08-17: `krb5` declares a 340-byte SPDX expression against the 255-byte bound, on **both** platforms.

The catch also masks the underlying conformance error, which is what made this hard to diagnose — the real message is `Homebrew inventory limit-exceeded at formulae.13.license` and it is only visible by unwrapping `.invalidProjectedContent`.

## What changes here

Consume the per-record truncation signal BMP-0007 puts on the wire, so a flagged record is reported as flagged rather than costing the batch. Keep the strictness that genuinely protects the contract — this is not a licence to swallow decode failures generally.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 An inventory containing one over-length licence expression produces a complete snapshot with that record flagged, proven against real captured brew output rather than a synthetic fixture
- [ ] #2 Genuine decode failures still fail the batch; a test proves malformed JSON and a limit-exceeded record take different paths
- [ ] #3 The underlying conformance error is preserved in diagnostics rather than masked, so the next failure of this class is diagnosable from logs alone
- [ ] #4 A test uses the real krb5 340-byte expression, not a shortened stand-in
- [ ] #5 The protocol repin is complete and counted with the documented --hidden -i command
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->
