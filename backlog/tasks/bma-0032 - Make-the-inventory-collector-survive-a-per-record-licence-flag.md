---
id: BMA-0032
title: Make the inventory collector survive a per-record licence flag
status: Done
assignee: []
created_date: '2026-08-17 09:17'
updated_date: '2026-08-19 01:52'
labels:
  - v2
milestone: m-2
dependencies:
  - BMA-0038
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
- [x] #1 An inventory containing one over-length licence expression produces a complete snapshot with that record flagged, proven against real captured brew output rather than a synthetic fixture
- [x] #2 Genuine decode failures still fail the batch; a test proves malformed JSON and a limit-exceeded record take different paths
- [x] #3 The underlying conformance error is preserved in diagnostics rather than masked, so the next failure of this class is diagnosable from logs alone
- [x] #4 A test uses the real krb5 340-byte expression, not a shortened stand-in
- [x] #5 The protocol repin is complete and counted with the documented --hidden -i command
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [x] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Wave 45 compared this task with BMP-0007 before implementation. They are not competing fixes: BMP-0007 is the producer/conformance half that defines a required per-record truncation signal and the real 340-byte krb5 vector; this task is the macOS consumer half that reports the flagged record, preserves genuine decode failures, and retains diagnosable conformance errors. A consumer-only catch/skip would guess protocol meaning and weaken strict decoding.

Wave 45 authorises protocol cuts only for Tier 2 Cut 3, but this task AC #5 and its description require consuming BMP-0007 and a counted repin. Unattended decision: PARK without source changes. Concrete resume boundary: after an authorised BMP-0007 cut lands, repin macos-agent, first prove the current collector fails the captured krb5 case for the intended limit-exceeded reason, then implement flagged-record handling while malformed JSON still fails the batch, run Scripts/check.sh, and prove the counted repin.

Wave 46 cut BMP-0007 in batched protocol revision 1b8999d. Uncommitted macOS WIP now proves against a complete real krb5 capture that the 340-byte expression becomes license=nil plus licenseTruncated=true while the full snapshot survives; malformed JSON still fails; diagnostic code/path survives; focused inventory suites passed 23/23 and 13/13. The counted repin is 37 occurrences across 14 files with zero old-revision matches. None of this is landed: the combined repin WIP is coupled to BMP-0009 and received a security BLOCK C0/H2/M1/L0. Concrete resume boundary: complete BMP-0009 canonical proposal/topology/immutable-binding authority and obtain a fresh security PASS, rerun the full repository gate after the complete fixture change, then commit BMA-0032 with the counted repin and require exact-head CI. ACs remain unchecked until committed evidence exists.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Wave 47 landed the captured krb5 per-record licence handling with the counted protocol repin in eb5ef50a91ab8a1df9b99de4c576aa202fad6614. The real 340-byte expression produces a complete snapshot with the record explicitly flagged, malformed JSON still fails the batch, and the underlying conformance diagnostic code/path remains available. The unreproducible live fixture is now tracked. Final isolated Scripts/check.sh passed and exact-head CI run 32206136059 completed success. Repin evidence: 37 occurrences across 14 files, zero outgoing-SHA matches, Package.resolved identity exactly protocol. This consumer proves the BMP-0007 truncation signal is read and acted on; other newly pinned protocol contracts are only proven compiled unless separately exercised.
<!-- SECTION:FINAL_SUMMARY:END -->
