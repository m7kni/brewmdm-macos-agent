---
id: BMA-0023
title: >-
  Derive build variant and product identifiers from one source instead of
  hard-coded literals
status: Done
assignee: []
created_date: '2026-08-14 15:50'
labels:
  - historical
dependencies: []
ordinal: 23000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
## What was built and why

The endpoint-update path had never once worked in the test variant because the build variant had two
independent, silently divergent sources of truth. This group found and fixed the root cause, closed
the two-sources-of-truth gap structurally, and then froze a single product-identifier-prefix seam
ahead of production's separate `app.brewmdm` namespace.

## #47 — admission rejects on the endpoint a manifest it provably accepts off-endpoint

Root cause found and fixed: `BrewMDMDaemon` was the only target with no `swiftSettings:
variantSwiftSettings`, so it always compiled against `EndpointUpdateProductionRootSignatureVerifier`
regardless of the requested build variant. Every test build's daemon had therefore refused every
test-signed manifest — the endpoint-update path had never once worked in the test variant. Fixed at
`e5dc86b`; guarded going forward by `Scripts/check-build-variant-consistency.sh`. Commits: `ee2109f`
(re-serialisation fix — correct but not the cure), `514f514` and `5358f43` (diagnostic builds
splitting the cause), `e5dc86b` (root-cause fix), `54a093c` (trust-lineage record; fix verified
live).

**Trap, costly** (cost four rounds of inspection): `nm -a brewmdmd | grep <SwiftTypeName>` returns
**zero** on a binary that plainly uses the type, when the type appears only as a generic argument of
another type's metadata (e.g. `EndpointUpdateProductionRootSignatureVerifier` as a generic parameter
of `EndpointUpdateStagingComposition`) — the symbol is mangled with word substitutions
(`AA0dC31ProductionRootSignatureVerifierV`). Must pipe through `xcrun swift-demangle` or the check
silently confirms whatever was already believed.

**Trap:** the `uk.brewmdm.agent.test` package identifier is written by `build-package.sh` from a
**shell variable**, not compiled in — so the `pkgutil` receipt is **not** evidence of a binary's
actual build variant; only the (demangled) symbol table is.

**Correction:** signature verification previously operated on a **re-serialisation** of the decoded
manifest (`JSONEncoder().encode(manifest)` inside `EndpointUpdateStagingComposition`) rather than the
original transport bytes — this was wrong on its own merits even though it turned out not to be the
live bug ("verifying a re-serialisation of a signed document is wrong ... a latent fault even when it
happens to work"). Fixed at `ee2109f`: `EndpointUpdateSignatureVerifier` now takes the decoded value
directly.

**Correction:** `admissionRefusal` previously consulted the shared
`EndpointUpdateTrustRootsV1.projectReleaseRoots` table directly, which lists roots of **every**
eligibility, so a manifest whose lineage a given build cannot verify at all was misreported as
`signature-mismatch` instead of a distinct `trust-root-unknown` — masking the true failure mode.
Fixed to ask the verifier instead.

**Correction, major and previously recorded as fact elsewhere:** "macOS does not persist debug/info
os_log records without explicit subsystem configuration ... even error-level records were not
landing" was **WRONG**. Root cause was tooling, not persistence: **zsh has a builtin named `log`**;
`ssh host 'log show ...'` runs the login shell (zsh), so a bare `log show` hits the builtin and
errors ("too many arguments") rather than reaching `/usr/bin/log`. A `#!/bin/sh` streaming script
worked because `sh` resolves `log` to `/usr/bin/log`. Rule: always invoke `/usr/bin/log` explicitly
for any remote macOS log query, and a command returning nothing is not evidence until it has returned
something for a query known to match. Written to `docs/endpoint-diagnostics.md` (`e1f07ec`).

**Refinement to that correction:** `log show` also **hides `info`-level records unless `--info` is
passed**, even though info records ARE persisted with no configuration (`INFO PERSIST_DEFAULT`);
`debug` genuinely is not captured until `sudo log config --mode "level:debug" --subsystem
uk.brewmdm`. Written to `docs/endpoint-diagnostics.md` (`5179e6b`). This mattered concretely: the
`event=endpoint-update-trust-lineage` record that would have shortened this whole investigation is
`info`-level and would silently not appear without `--info`.

**Non-guessable:** example canary manifest IDs `fb465793-a3c2-4820-abfd-db11280acd73` and
`c77693dd-003d-496b-9bb5-ce1dbac2c0aa`; trust root id
`brewmdm-staging-project-release-2026-08-v1` with `test-only` vs `production` eligibility.

**Cost, stated plainly:** six Apple notarisations and six hand-installs across the #45/#46/#47
investigation chain, because the update path cannot deliver its own diagnostic while it is broken —
each iteration cost one notarisation cycle.

**Deferred/not proven here:** Wave 7's live daemon-self-replacement (apply) proof remains
blocked/not proven by this fix — the apply gate short-circuits on exact packaged identity, so proving
it needs a release strictly newer than whatever is hand-installed; tracked on #18, not claimed here.

**Architectural decision:** moved the admission call out of `downloadAndStage` (whose thrown error
types are a published contract other callers/tests match on) into
`EndpointUpdateStagingComposition`, so admission can be step-wrapped for logging without touching the
downloader's contract — separates `admit` from `revalidate` in the log.

## #48 — the build variant has two independent sources of truth

Completed. The packager now links against the compiled `BrewMDMBuild.o`, reads
`BrewMDMAgentBuild.variant.installerPackageIdentifier` back out of it, and fails closed (exit 65) on
any disagreement with the requested package identity before signing. Commits: `95df71e`
(packager-half source-complete), exact-head CI run `31410889618` (daemon half closed via #47's
`e5dc86b`).

**Architectural decision + reason:** the **compiled binary must be the single source of truth** for
build variant; the packaging script must **assert agreement** against it rather than independently
re-derive the variant from a shell variable — because two independent derivations (compile-time
`Package.swift` define vs. shell `BREWMDM_BUILD_VARIANT` string in `build-package.sh`) can silently
disagree, e.g. a `.build` directory populated under one variant and reused under another (SwiftPM
caches the manifest once; the shell string re-expands every run).

**Correction:** the issue's own original body claimed "No mismatch has been observed." That was
**WRONG within hours** — #47 was exactly this class of defect: one fact (the build variant) derived
in two places (the daemon's missing `swiftSettings` vs. the intended define) with nothing asserting
agreement.

**Trap (same as #47):** `pkgutil --pkg-info` is **not** evidence of a shipped binary's build variant —
only demangled `nm -a` symbol-table inspection is. This also defeats an existing guard: `preinstall`
refuses a cross-variant install by checking the receipt, so a mislabelled package would be guarded
against the wrong thing.

**Non-guessable:** `nm -a brewmdmd | grep -c TestTrust` returns **285** on a genuine test build — a
reference count worth knowing when sanity-checking a binary.

## #67 — product identifiers are hard-coded uk.brewmdm literals; production will use app.brewmdm

Closed — introduced `BrewMDMAgentBuildVariant.productIdentifierPrefix` as the single frozen seam
(test → `uk.brewmdm`, production → `app.brewmdm`); logging, launchd labels/templates, installed
paths, receipt identity, signing identifiers, uninstaller derivation, metadata and operator docs all
now consume it. Commit `0104e8e`.

**Architectural decision + reason:** production will use a **different** bundle/product-identifier
namespace than test — `app.brewmdm` alongside the existing `uk.brewmdm` (Rob, 2026-08-14) — done
deliberately **before** two new privileged surfaces (#55's root LaunchDaemon and #52's PATH shim)
could each bake in a third/fourth independent copy of the literal, because "a launchd label or a
`pkgutil` identifier that changes after endpoints are enrolled is a migration on every managed
endpoint, not a rename" — doing it before those land is strictly cheaper than after.

**Non-guessable:** every consumer of the prefix that was fixed — the log subsystem
(`BrewMDMEndpointLog.swift:411`, the single definition point), the four launchd labels
(`uk.brewmdm.daemon`, `.apply`, `.containment`, `.root-helper`), the `pkgutil` receipt identifier
`uk.brewmdm.agent`, and the operator-facing log predicate (`subsystem == "uk.brewmdm"`) used
throughout runbooks/diagnostics.

**False-pass trap named explicitly in acceptance:** a test asserting the **default** (test) variant
still produces `uk.brewmdm` proves nothing — the required test proves a **non-default** (production)
variant build produces **no** `uk.brewmdm` literal anywhere in the built product; the
refusal/absence is the test.

**Standing constraint:** the uninstaller must boot out and remove labels **derived** from the prefix,
not a fixed hardcoded list — named as the component most likely to be left behind, citing #15 as
evidence uninstall is already the most defect-prone path in the product.

**Remaining Rob-owned prerequisite, explicitly deferred:** production code-signing needs a new Apple
provisioning profile for `YU65KTP3N8.app.brewmdm.daemon` before a production build can be signed; the
existing test-variant profile is unchanged.

Condensed from GitHub issues #47, #48, #67; originals at docs/history/issues/0047.md,
docs/history/issues/0048.md, docs/history/issues/0067.md.
<!-- SECTION:DESCRIPTION:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Found and fixed the root cause of the endpoint-update path never once working in the test variant (BrewMDMDaemon compiled unconditionally against the production signature verifier due to a missing swiftSettings entry), closed the resulting two-sources-of-truth gap between the compile-time build variant and the packaging script's shell variable by making the compiled binary the assertion source, and introduced a single frozen product-identifier-prefix seam ahead of production's separate app.brewmdm namespace. Issues #47, #48, #67.
<!-- SECTION:FINAL_SUMMARY:END -->
