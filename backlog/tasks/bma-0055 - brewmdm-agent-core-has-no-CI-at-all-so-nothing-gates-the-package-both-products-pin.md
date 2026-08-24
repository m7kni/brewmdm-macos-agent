---
id: BMA-0055
title: >-
  brewmdm-agent-core has no CI at all, so nothing gates the package both
  products pin
status: To Do
assignee: []
created_date: '2026-08-24 11:00'
updated_date: '2026-08-24 12:14'
labels:
  - ci
dependencies: []
priority: high
ordinal: 57000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
`m7kni/brewmdm-agent-core/.github/workflows/` contains exactly one file, `trigger-docs-sync.yml`. There is no build, no test and no policy job. Verified 2026-08-24: `gh run list` for the repository returns only documentation-sync runs, and the final wave 63 head `127000fe` exposes zero check runs, which is why wave 63 had to report agent-core CI as unproven rather than green.

This is the one repository in the three-deep pin chain with no gate on its own source. Both products consume it as an immutable tagged package - macos-agent and linux-agent each pin `v0.1.1` / `5918583c` - so a defect landed on agent-core `main` is invisible until someone cuts a tag and repins, at which point it surfaces inside a product's release path instead of in the package that caused it.

BMA-0031's wave 57 park note lists CI among the files the extraction was expected to create in the core repository. The extraction landed; the CI did not.

Wave 63 merged agent-core's Renovate onboarding PR (`127000fe`), so dependency PRs will now open against a repository that cannot check them. That makes the gap worse, not neutral: a green-looking Renovate PR there is green because nothing ran.

Scope note: agent-core is deliberately boardless and its work is tracked as `bma` here (Rob, 2026-08-21). Do not invent a task prefix for it.

The gate must build and test the package on both platforms the products need - Darwin and Linux - because the whole point of the core is that it is platform-neutral, and `docs/dependency-pinning.md` freezes the pin order that depends on it.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 brewmdm-agent-core builds and runs its tests in CI on every push to main and every pull request
- [ ] #2 The gate covers both Darwin and Linux, because the package exists to be platform-neutral and a Darwin-only gate would not have caught the class of defect BMP-0008 fixed
- [ ] #3 The protocol pin embedded in agent-core is asserted to equal the revision its manifest and resolution declare, so a silent pin drift fails the gate rather than reaching a product repin
- [ ] #4 A deliberate mutation of the pinned protocol revision fails the gate, proven by running it, not by inspection
- [ ] #5 The private-protocol checkout credential the core gate needs is no broader than the read-only access macos-agent CI already uses, and is referenced by path, never by value
- [ ] #6 A Renovate pull request against agent-core reports real check runs rather than appearing green because nothing executed
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 Scripts/check.sh (needs BREWMDM_PROTOCOL_ROOT; both callers resolve it through Scripts/resolve-protocol-root.sh)
<!-- DOD:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
PRE-WAVE-64 BLOCKER FOUND 2026-08-24: this task cannot be done by a lane as it stands, because agent-core has no way to authenticate to its own dependency.

Verified live:
- `m7kni/brewmdm-agent-core` has ZERO Actions secrets, and its only deploy key is an INBOUND one, `brewmdm-macos-agent CI (read-only)`, which lets macos-agent read agent-core. Nothing lets agent-core read anything.
- `m7kni/brewmdm-protocol` carries three read-only deploy keys, one per consumer: `brewmdm-macos-agent-ci-readonly`, `brewmdm-control-plane-actions-readonly-2026-08-03`, `brewmdm-control-plane-ci-readonly-2026-08-04`. There is no agent-core key.
- macos-agent CI is the pattern to copy: `.github/workflows/ci.yml:89` checks out protocol with `ssh-key: ${{ secrets.BREWMDM_PROTOCOL_DEPLOY_KEY }}`.

So agent-core CI cannot build: its manifest pins `m7kni/brewmdm-protocol` at `1b8999df67e7`, protocol is private, and a workflow's default `GITHUB_TOKEN` cannot read another private repository.

WHAT IS NEEDED, and it is Rob-owned because it is a keypair: a fourth read-only deploy key on `m7kni/brewmdm-protocol` named for this consumer, with its private half stored as `BREWMDM_PROTOCOL_DEPLOY_KEY` in `m7kni/brewmdm-agent-core`. That is the same shape already provisioned twice, so it needs no new mechanism and no new design. Do NOT provision a PAT and do NOT widen an existing key's scope to cover a second repository.

Note for scoping: linux-agent also has zero secrets and its CI is green, which is not a counter-example — its gate runs dependency-policy and shell checks and never performs a private checkout. AC1 here requires a real build and test, which does.

Until the key exists a lane should park this rather than invent a credential path. Everything else in the task is unblocked.

OPENBAO SIDE PROVISIONED 2026-08-24 by the assistant. The credential blocker recorded above is CLEARED for push-to-main builds. No durable secret was created and none should be.

Three objects, all readback-verified:
- permission set `github-app-broker/permissionset/brewmdm-agent-core-ci` — installation 152180747 (m7kni), `repositories=[brewmdm-protocol]`, `permissions={contents: read}`.
- policy `gha-brewmdm-agent-core-ci` — grants `github-app-broker/token/brewmdm-agent-core-ci` and nothing else. No wildcard.
- JWT role `auth/gha/role/brewmdm-agent-core-ci` — binds `repository_id 1341696850`, `repository_owner_id 312016889`, `ref refs/heads/main`, `runner_environment self-hosted`; policy as above; ttl 5m, max 10m, 3 uses, service token.

Deliberately NOT reused: `brewmdm-docs-read` already grants `contents:read` and already lists `brewmdm-protocol`, but it spans five repositories. One policy per consumer is what makes this safe.

PROVEN STRUCTURALLY, which is all that can be proven from a workstation: an admin identity carries `admin` through `identity_policies`, so `bao token create -policy=...` fails the child-subset rule and a scoped token cannot be minted locally. The new role was normalised and diffed against `brewmdm-docs-sync-agent-core`, a consumer already working in production on the same repository, and is byte-identical modulo `repository_id`. Both reads were asserted non-empty BEFORE diffing, because a diff of two empty outputs exits 0 and certifies nothing. The first workflow run is the real test.

WIRING FOR THE LANE — agent-core CI runs on `arc-arm64` like every other BrewMDM job, so it takes the in-cluster egress path and needs NO repository secret:

```yaml
permissions:
  id-token: write     # REQUIRED, or the OIDC request returns nothing and step one fails
  contents: read
steps:
  - name: Mint scoped protocol read token
    id: protocol-token
    uses: rknightion/.github/.github/actions/broker-token@1e0f45bfdc28163f4e3ae99a7d497638ac6d9223 # v1.7.0
    with:
      permission-set: brewmdm-agent-core-ci
      role: brewmdm-agent-core-ci
      join-tailnet: "false"
      resolve-via: openbao.tailscale.svc.cluster.local
  - name: Check out the private protocol dependency
    uses: actions/checkout@<pinned sha>
    with:
      repository: m7kni/brewmdm-protocol
      ref: 1b8999df67e7f45f3a2b829b042a6509a9a9949d
      path: .private-dependencies/protocol-1b8999df67e7f45f3a2b829b042a6509a9a9949d
      token: ${{ steps.protocol-token.outputs.token }}
```

Then mirror it for SwiftPM exactly as `brewmdm-macos-agent/.github/workflows/ci.yml` does around lines 89-133 — `--original https://github.com/m7kni/brewmdm-protocol.git --mirror file://…` plus the immutable-HEAD assertion. Copy that shape; do not invent a resolution path.

⚠️ THIS DOES NOT COVER AC6, AND THAT NEEDS A DECISION BEFORE THE LANE STARTS. Every JWT role in the estate except `lockfile-meraki-dashboard-exporter` binds `ref: refs/heads/main`, so a `pull_request` run is REJECTED AT LOGIN. AC6 requires a Renovate PR to report real check runs, and a PR build that cannot mint a token cannot check out protocol, so it cannot build. This is exactly why macos-agent still uses `secrets.BREWMDM_PROTOCOL_DEPLOY_KEY`: a deploy key works on same-repo PR branches and a broker token does not. Three ways out, for Rob:
1. Deploy key for checkout, as macos-agent does — PR-capable, but a durable secret, which is what the OpenBao design exists to avoid.
2. A second `ref`-unbound PR role — the runbook explicitly warns against loosening, and a PR ref cannot be meaningfully pinned.
3. Split the gate: PR runs do policy, lint, manifest and pin-equality checks needing no private checkout; the full build and test run on push to main. Real check runs on PRs, no new credential, but a Renovate bump is not build-tested before merge — for a package both products pin, that is a genuine weakening.

The broker path looks complete and green right up until the first pull request, so decide before wiring, not after.
<!-- SECTION:NOTES:END -->
