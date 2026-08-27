# Tap trust policy and endpoint contract

Status: Wave 70 SECURITY/REVIEW BLOCK for BMC-0094, BMA-0058 and BMP-0019. No schema, binding, pin, endpoint source,
release, or host is changed by this document.

The 2026-08-27 independent review found unresolved final-spawn trust binding, child write denial,
omission/decommission semantics, shadow-conflict scope, row/state legality and aggregation, and numeric
bounds. BMP-0019 records the full verdict and precise resume boundary.

## Wave 69 BLOCK closure

| Named gap | Frozen closure in this packet |
| --- | --- |
| direct-user mutation race around readback/untrust/subordinate restore | BrewMDM never opens or mutates a user trust store; one service-owned trust-only home makes revocation a single-store operation with no subordinate entries to restore |
| exact report fields and remote handling contradicted each other | exact top-level and entry fields, required non-null remote provenance, digest preimage and conflict representation are frozen below |
| multi-identity aggregation was undefined | entries key by `(identity, remote)`, include desired plus previously owned rows, sort canonically, and reduce to top-level state by the fixed precedence below |

## Decision and boundary

Tap admission and tap trust are different authorities. Existing `allowedTaps` answers whether a tap
may satisfy policy. New `tapTrust` answers which non-official taps the endpoint must place into the
package manager's explicit trust store. Neither authorises an operation, a package, an external
command, a remote URL, a credential, or arbitrary evaluation. A tap must satisfy admission and trust
independently before the existing BMA-0047 final-spawn authority can permit a managed tap operation.

Current upstream behavior is per-user and its supported tap-revoke command also removes subordinate
formula/cask/command entries. Separate CLI calls cannot preserve a concurrently changing user store.
BrewMDM therefore never edits or reconciles any user's configuration home.

Managed evaluation uses one dedicated service-owned configuration home containing only BrewMDM tap
trust. The daemon owns it under the fixed service home, and the signed launcher sets
`HOMEBREW_USER_CONFIG_HOME` to that read-only managed home for its one child. The home rejects
symlink/FIFO/owner/mode substitution and contains no Brewfile, service environment, formula, cask or
command trust. The daemon invokes only supported fixed no-shell `trust`, `untrust`, and JSON-readback
commands as `brewmdm`; no untrusted user can mutate the store. Because no subordinate entries exist,
tap untrust is a complete scoped revocation and needs no unsafe preservation transaction.

This replaces, rather than repairs, the rejected journal/readback/untrust/restore design. External
user trust stores are preserved byte-for-byte because BrewMDM never opens them. A command or test that
mutates a user's store cannot evidence this contract. The managed store rejects any `Brewfile`,
`services/<formula>.env`, `livecheck_watchlist.txt`, formula, cask, command or unrelated tap entry as
`store-conflict`; it never tries to preserve that entry around `untrust`.

Launcher activation refuses with `user-config-shadow-conflict` when rebinding
`HOMEBREW_USER_CONFIG_HOME` would shadow any current supported user configuration: `Brewfile`,
`services/<formula>.env`, or `livecheck_watchlist.txt`. The user's `trust.json` is deliberately
replaced only for the managed child and is reported through the external-trust disposition below;
it is never edited. No other path is inferred from arbitrary directory contents. New users inherit the
shared signed desired set on their first managed invocation. Direct package-manager paths bypassing
the launcher remain outside the managed-path claim and report `launcher-bypass-capable`; live proof
cannot claim endpoint-wide revocation while a bypass exists.

## Signed intent

The `effective-policy.v2` payload gains optional closed `tapTrust`. Absence means this revision does
not commission managed trust and causes no trust-store mutation. Presence means authoritative desired
state, including an empty list which revokes every BrewMDM-owned tap entry:

```text
tapTrust {
  generation: safe integer
  taps: [
    {
      identity: canonical owner/repository
      remote: canonical public HTTPS remote
      connectionTrust: public-https-no-credential
      sources: [allowed-policy | delivered-brewfile]
    }
  ]
}
```

Taps sort uniquely by `(identity, remote)` and each source list is bytewise sorted and duplicate-free.
`sources` is non-empty and closed. `remote` must pass the complete pinned BMA-0047 canonical-public
remote corpus. Local paths, custom/private/ambiguous remotes, a different resolved remote and any
credential handoff are refused before trust application. Trust is added and read back by exact remote
reference so repointing a local tap name cannot inherit authority.
The control plane derives it only from explicit allowed-tap policy and taps in an activated delivered
Brewfile. Drafts, inventory, catalogue presence, installed packages, credentials and previous trust
never add authority. Removing the last source removes the tap from desired trust. Generation is
strictly increasing when the desired set or provenance changes and stable otherwise.

## Applied-state report and state machine

Add `schema/tap-trust.v1.schema.json`, identified by `urn:brewmdm:protocol:tap-trust:v1`, containing
one closed `tapTrustApplicationReport` with exactly `schemaId`, `protocolVersion`, `reportId`, `instanceId`,
`deviceId`, `observedAt`, `policyIdentity`, `generation`, `state`, `externalTrustDisposition`,
`launcherBypassDisposition`, `entries`, and `reportDigest`.
`policyIdentity` is the existing signed-policy coordinate tuple and envelope digest.

Each entry is closed and contains `identity`, `remote`, `connectionTrust`, `desired`, `sources`,
`ownership`, `applied`, and `outcome`. Ownership is `brewmdm | absent | unknown`. Outcome is
`trusted | untrusted | apply-refused | revoke-refused | readback-unavailable | store-conflict`.
The exact policy- or ownership-ledger-bound remote is always required and never null or replaced by
an observed remote. A repointed identity becomes a distinct `(identity, remote)` conflict row;
no unrelated remote, repository content, credential, user name, UID, home path, trust-file bytes,
command line, or process data is reported. `sources` is
non-empty when desired and empty for a formerly owned entry reported after revocation.

Top-level state is `converged | applying | revoking | policy-unavailable | store-unavailable |
partial | conflict`. The endpoint state machine is:

`externalTrustDisposition` is `preserved-uninspected | shadow-conflict`; it never enumerates a user
entry. `launcherBypassDisposition` is `managed-path-only | bypass-capable`. The report entry set is
the canonical union of current desired rows and every previously BrewMDM-owned ledger row not yet
proven revoked, keyed and sorted bytewise by `(identity, remote)`. There is exactly one row per key.
The top-level state is the worst result under this fixed precedence: `conflict`, `store-unavailable`,
`policy-unavailable`, `partial`, `revoking`, `applying`, `converged`. Shadow conflict or an ownership/
remote collision is `conflict`; bypass capability does not falsify managed-store convergence but
prevents any endpoint-wide trust claim.

1. Strict-decode a current or last-known-good signed `tapTrust` term and atomically reserve its policy
   identity, generation, deny set, ownership-ledger generation and report generation; absence leaves
   state untouched and reports no commissioned report.
2. Advance to deny evaluation for taps whose desired source was removed before attempting store
   cleanup. This deny set is checked by the signed launcher and managed execution path.
3. Read the sole managed store with descriptor-safe checks, compare it with the ownership ledger, and
   apply only required tap additions/removals. Any subordinate or unrelated entry is store corruption,
   not state to preserve, and keeps launcher admission deny-only.
4. Read back through the upstream JSON interface and require exact `(identity, remote)` equality for
   every managed entry and no unowned entry in the service-owned store.
   Partial or truncated output is failure, never an empty set.
5. Publish only if policy identity, desired generation, deny set and ledger generation still match.
   Restart reconstructs the same tuple before evaluation. Only exact readback is `converged`.

Offline operation follows the existing last-known-good signed-policy rules. Fetch or decode failure
does not erase a still-valid desired set. Trust-store or readback failure fails closed for newly
desired or revoked taps and reports the failure; it never widens trust. Official taps remain
implicitly trusted and are excluded from authored `tapTrust`.

## Wave 70 schema and generated delta

Wave 70 changes only these protocol surfaces for this seam:

- `schema/effective-policy.v2.schema.json`: add optional `$defs.tapTrust`, `$defs.tapTrustEntry`,
  canonical public HTTPS `remote`, closed `connectionTrust`, and payload property `tapTrust`; keep
  `allowedTaps` unchanged. Generation is zero through the existing maximum safe integer; identity is
  the existing 139-byte tap identity and remote is at most 2,048 UTF-8 bytes.
- `schema/effective-policy-limits.v1.json`: add `tapTrustEntries`,
  `tapTrustProvenanceEntriesPerTap`, and `tapTrustGenerationMaximum`.
- new `schema/tap-trust.v1.schema.json` and `schema/tap-trust-limits.v1.json`.
- generate strict Swift, Go and TypeScript intent/report types and constants; add valid and invalid
  vectors for empty authoritative desired state, dual provenance, revocation, store corruption,
  unknown enum/member, unsorted/duplicate arrays, oversize ingress and digest mismatch.

The report requires `schemaId=urn:brewmdm:protocol:tap-trust:v1`, `protocolVersion=1`, a fresh
`reportId` UUID, the closed policy-identity tuple, generation, state, ordered unique entries,
`observedAt` Unix seconds and `reportDigest`. The digest is SHA-256 over ASCII domain
`brewmdm.tap-trust-report.v1`, one zero byte, and RFC 8785 canonical report bytes with the digest
omitted, encoded as unpadded base64url. It covers every exact top-level field and managed entry,
including the two dispositions, and no user-store content.

`tap-trust-limits.v1.json` freezes `outerIngressBytes=1048576`, `nestingDepth=8`,
`aggregateJsonNodes=32768`, `tapTrustReportEntries=4096`, `tapIdentityUtf8Bytes=139`,
`tapRemoteUtf8Bytes=2048`, `tapTrustProvenanceEntriesPerTap=3`, `endpointTrustStores=1`,
`trustReadbackBytes=1048576`, and `trustReportDigestBytes=32`. Consumers duplicate no default.

The control plane persists desired generation/provenance and bounded reports, signs the term, and
renders intended versus applied state. The endpoint applies and readbacks the term. A repin alone is
not evidence: focused tests must prove the control plane emits every field and the endpoint reads,
enforces and reports every field and bound.

| Consumer | Disposition required by the consolidated revision |
| --- | --- |
| protocol Go/Swift/TypeScript | generate the exact intent/report/disposition enums and reject unknown, duplicate, unsorted, over-bound and digest-mismatched values |
| control plane | Go derives only explicit policy/Brewfile provenance, signs every field, ingests bounded managed-entry-only reports, and TypeScript renders intended/applied plus the two honest dispositions |
| macOS agent | Swift owns the dedicated store, ledger, launcher binding, readback and deterministic aggregation; BMA-0047 final-spawn authority is revalidated unchanged |
| agent-core | source is unaffected; the frozen three-deep equality contract still requires the protocol repin/new immutable core release before the product repin |

## BMA-0047 and future MDM attachment

D5 attachment — MDM may add only a separately reviewed provenance case feeding the same signed
desired state and service-owned store; it never creates a second store or bypasses BMA-0047.

The BMA-0047 authority fence, immutable attempt coordinates, sealed one-use permit, receipt algebra,
production-cycle entry point and complete dynamic corpus remain unchanged. Tap trust is a predecessor
to that authority, never a substitute or a way to mint a permit. No trust application runs through a
generic remote operation or executes repository content.

A future MDM consumer attaches by producing the same resolved `tapTrust` desired state with explicit
`mdm-declaration` provenance added as a separately reviewed closed source case. MDM delivery never
writes a second trust store, bypasses endpoint readback, or changes BMA-0047 authority. Adding that
source requires a schema revision, consumer dispositions and fresh security review.

## Review evidence

An independent reviewer must verify dedicated-store ownership/corruption, remote/corpus binding,
revocation ordering, shadow-conflict and bypass disclosure, last-known-good generation
coupling and the BMA-0047 seam. Any post-verdict change requires a fresh verdict. Wave 69 evidences
design only; live managed-path evaluation and revocation remain unproven.
