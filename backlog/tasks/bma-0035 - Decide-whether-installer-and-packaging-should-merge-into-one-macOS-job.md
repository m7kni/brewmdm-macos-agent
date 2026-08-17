---
id: BMA-0035
title: Decide whether installer and packaging should merge into one macOS job
status: To Do
assignee: []
created_date: '2026-08-17 18:07'
labels:
  - ci
  - performance
  - supply-chain
dependencies: []
references:
  - Scripts/check-ci-policy.sh
  - Scripts/check-ci-policy.test.sh
  - .github/workflows/ci.yml
type: chore
ordinal: 35000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
## What this is

`macos-agent` CI runs 4 macOS jobs per run (`installer`, `packaging`, `swift-test` x2 variants) against a shared self-hosted pool that is now **4 slots** (mbp14-1/2/3 + macmini-1; macmini dropped to one slot on 2026-08-17). One push therefore asks for ~100% of the pool, which is the single largest burst footprint in the org and the reason `macos-agent` owns 194 of the 232 jobs that queued more than 60s over the 12 days to 2026-08-17.

The obvious reduction is to fold `installer` (macOS, 5m timeout, p50 12s) into `packaging` (macOS, 10m timeout, p50 2.2m). Both are short, neither uses a matrix. That would take the per-run macOS demand from 4 slots to 3.

**It was proposed on 2026-08-17 and deliberately NOT done.** Two reasons, and the second is the important one.

## Why it is not a free change

**1. `ci.yml` is byte-pinned by `Scripts/check-ci-policy.sh`.** A merge trips at least five assertions:

- `grep -Fxc '    runs-on: macos-mbp14'` is pinned to `3` (would become 2)
- `grep -Fc 'uses: actions/checkout@<sha>'` is pinned to `8` (would become 7)
- `grep -Fxc '          persist-credentials: false'` is pinned to `8` (would become 7)
- `sed -n '/^  installer:/,/^  installer-uninstall:/p'` requires a job literally named `installer`, carrying `runs-on: macos-mbp14` and `Scripts/check-package-policy.test.sh`
- `sed -n '/^  packaging:/,/^  swift-test:/p' | grep -Fxc '    timeout-minutes: 10'` pins the packaging timeout at exactly 10

`check-ci-policy.test.sh` mutation-tests each of these, so the checker and its test suite must move in lockstep with any workflow edit. That is mechanical work, not a blocker on its own.

**2. The separation is a credential boundary, and this is the part that needs a decision.** `packaging` checks out the private `brewmdm/protocol` dependency using `secrets.BREWMDM_PROTOCOL_DEPLOY_KEY`. `installer` does not, and holds no secret at all. Merging would put `Installer/test-service-bootstrap.sh` and `Scripts/check-package-policy.test.sh` inside a job that carries the protocol deploy key, widening that credential's blast radius to two more scripts.

`check-ci-policy.sh` asserts `grep -Fo '${{ secrets.'` is exactly `2` — the policy is explicitly counting secret references to stop exactly this kind of drift. Whether the widening is acceptable is a supply-chain call, not a CI-tuning call.

## Options

- **Keep separate.** Costs one slot per run forever. Write the reason into `ci.yml` so it is not re-proposed a third time.
- **Merge, accepting the wider key exposure.** Cheapest in slots; needs the policy + mutation tests rewritten and the `secrets.` count justification updated.
- **Merge in the other direction** — move `installer`'s two script invocations into the existing `policy` job on `arc-arm64`, if neither genuinely needs macOS. This would remove a macOS slot entirely rather than just consolidating two, and adds no secret exposure. **Check first whether `Installer/test-service-bootstrap.sh` actually requires macOS**; if it only needs a POSIX shell it belongs beside `installer-uninstall`, which already runs on `arc-arm64`. This is probably the best option and has not been investigated.

## Related

- **BMA-0004** (parked) is the umbrella "cut macos-agent CI wall-clock without weakening pinned CI policy" task. This is a specific decision extracted from it, not a duplicate.
- **BMA-0008** covers giving the release-signing runner a distinct label; the shared-label problem is the same family.

## Correction to BMA-0004 worth carrying

BMA-0004 records, from wave 26, that `macmini-*` runners were 43-58s where `mbp14-*` were 206-407s, and concludes "a hardware difference, not a cache effect". **Measured across all 1,363 successful pool jobs in the 12 days to 2026-08-17, that ratio does not hold.** Per-job medians, macmini vs mbp14:

| job | macmini p50 | mbp14 p50 | ratio |
|---|---|---|---|
| macos-agent/Swift tests (production) | 160s | 196s | 0.82x |
| macos-agent/Swift tests (test) | 167s | 193s | 0.87x |
| macos-agent/Packaging checks | 153s | 147s | 1.04x |
| portie/build | 453s | 594s | 0.76x |
| backlog.md-iOS/build | 66s | 49s | 1.35x |

The two machines are within ~1.3x of each other in both directions, not 4-8x. The wave 26 sample was almost certainly measuring cache warmth rather than silicon. macmini (M1, 8GB) was also running 2 concurrent slots on a disk saturated at p99 io_time 1.21; at 1 slot from 2026-08-17 that contention is gone. **Do not plan around a large macmini/mbp14 hardware gap.**
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 A decision is recorded on this task: merge, or keep separate, with the credential-boundary argument addressed either way.
- [ ] #2 If merging: check-ci-policy.sh and check-ci-policy.test.sh are updated in the same commit as ci.yml, and every assertion that changes has a mutation test proving it still fails when violated.
- [ ] #3 If merging: the count of '${{ secrets.' occurrences in ci.yml is still asserted, and the new value is justified in the commit message.
- [ ] #4 If keeping separate: the reason is written into a comment in ci.yml so the next reader does not re-propose it.
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->
