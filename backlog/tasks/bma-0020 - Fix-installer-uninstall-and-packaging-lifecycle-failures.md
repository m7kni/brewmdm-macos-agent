---
id: BMA-0020
title: 'Fix installer, uninstall and packaging lifecycle failures'
status: Done
assignee: []
created_date: '2026-08-14 15:50'
labels:
  - historical
dependencies: []
ordinal: 20000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
## What was built and why

A cluster of installer, release-gate, uninstall, and postinstall lifecycle defects were fixed, all
sharing one theme: a failure that presented as either silence or an unrecoverable wedge, with no
diagnostic surface an operator could use. A closing hardening pass (#68) then fixed multiple
fallback/false-pass gaps across the installer, uninstaller, packaging, product-identifier, and
signing test harnesses so each rejects a deliberately permissive mutant or a previously-real
production bug.

## #12 — preinstall refuses correctly, but exit 65 is unrecoverable from any log

`Installer/preinstall` now writes a bounded diagnostic via `/usr/bin/logger -s -t uk.brewmdm.installer`
to the unified log immediately before exiting 65, for both failing branches (missing prefix,
missing/symlinked `bin/brew`); the fail-closed refusal itself is unchanged.

**Trap / false-pass mechanism:** PackageKit reports its own `Code=112` and discards the preinstall
script's actual exit status — `exit 65` was recorded in no log anywhere: not `install.log`, not the
unified log, not the installer UI. The only diagnostic surface an operator saw was a generic "contact
the software manufacturer" dialog naming `./preinstall`; reading package source was the only way to
learn the real cause.

**Negative result:** verified at fleet scale 2026-08-08 — 8 of 8 EC2 Macs booted from a no-Homebrew
AMI all refused install correctly with zero residue (`receipts=0 daemon=0 cli=0`, the fail-closed
behavior is correct and unchanged) but gave the operator zero diagnosability beforehand.

**Deferred:** a proper `installation-check`/`volume-check` pre-flight dialog stating the Homebrew
requirement before install starts was identified as the real UX fix but was not implemented — this
issue shipped only the minimal `logger` breadcrumb.

**Negative result:** no newly signed package was built or dispatched for this fix, so it does not
claim the changed preinstall executed through Installer on a VM — only the regression against
isolated missing/symlinked prefix shapes and the retained exit/diagnostic behavior are proven;
package signing remains Rob-owned.

Completing commit `300076078dcc60dbab13b10a02a3bffa7c52ac92` — an earlier comment mis-transcribed this
as `30007608e28b0f9caeaa33903959247d690fcae3`, corrected same day (both forms appear in the record).

## #14 — the release gate cannot resolve the pinned protocol checkout, and fails with no output

Added `Scripts/resolve-protocol-root.sh`, resolving the protocol checkout strictly against the exact
revision pinned in `Package.resolved` (never a glob), used by both `Scripts/check.sh` and the
packaging test scripts.

**Trap / false-pass mechanism:** `test -f "$limits"` under `set -eu` exits 1 having printed nothing —
"failure presents as an absence," the same class of bug as #12. The release workflow log ended with
`package skeleton passed` then `Process completed with exit code 1`, with zero error text.

**Correction:** `#29`'s CI wiring moved the SwiftPM local mirror path to
`.build/checkouts/protocol-<revision>`, and `release-package.yml` supplies
`.private-dependencies/protocol-<revision>`; `ci.yml` was updated to pass `BREWMDM_PROTOCOL_ROOT`
explicitly to compensate, but `release-package.yml` was not — it runs bare `Scripts/check.sh`, so
nothing set the variable there.

**Negative result:** the release workflow had not been dispatched since #29 landed, so nothing caught
this — every `test` and `production` dispatch would have failed identically and silently until this
fix.

**Architectural decision:** `release-package.yml` itself is deliberately left unchanged —
`Scripts/check-release-workflow-policy.sh:121` pins `run: Scripts/check.sh` byte-for-byte, so the fix
belongs in the gate script (which now resolves and exports the root once when unset), not in the
pinned workflow.

**Non-guessable:** resolution candidate order is `.private-dependencies/protocol-<revision>`,
`.build/checkouts/protocol-<revision>`, `.build/checkouts/protocol`; a candidate is accepted only if
it carries `schema/endpoint-update-limits.v1.json` and, where it is a git checkout, its `HEAD` equals
the pin.

**Deferred:** the final acceptance box — an actual `Restricted package build` dispatch reaching
signing and notarisation — was left unchecked in the record; only local verification of both
packaging checks plus all four policy contracts is confirmed. No commit named in the record.

## #15 — uninstall is permanently wedged on any endpoint that has actually run, and reports nothing

Replaced discarded `rmdir` with bounded descriptor-relative no-follow recursive removal of the
service home; restores/reads back the complete Homebrew tree by numeric IDs; resumes exact partial
teardown states instead of wedging; adds stage-naming log output; live-proven on a populated
endpoint. Source repair at `9366d704a0ae2addf4158dd49f503641d624dbd2`, in agent main
`422662451d144cc2fa1e133a89bd38de5ab3495b`.

**Correction / trap:** the uninstaller used `rmdir(2)` on `/var/db/brewmdm` (the service account home)
and **discarded its result** — `rmdir` only removes empty directories, and this directory is never
empty on a working endpoint (live count on macOS 27: 7,249 entries). This meant uninstall could never
succeed on any endpoint that had actually enrolled — only on the one case nobody uninstalls.

**Correction / trap:** every lifecycle failure collapsed to a bare `exit 70` with no `logger` output
and no unified-logging trace at all (`log show --predicate 'subsystem == "uk.brewmdm"'` was empty) —
the same defect class #12 fixed for `Installer/preinstall`, left in place here.

**Negative result / consequence:** the throw landed **between** ownership-restore and
account-removal, so a failed uninstall left a broken half-state: Homebrew ownership restored, but the
`brewmdm` account and `/private/var/db/brewmdm-installer/install-state.v1` both survived. A surviving
state file made the next install silently no-op (`installLocked()` just read the state and returned)
without re-migrating Homebrew ownership — endpoint ended up with `/opt/homebrew` owned by the console
user while the daemon expected the service account.

**Standing constraint:** after uninstall, no file under `/opt/homebrew` may be owned by the removed
service account — verified live (zero files owned by uid 502 after a real uninstall of ~25,000
Homebrew-tree entries).

**Trap discovered during live proof, tracked separately as #20:** OpenDirectory record-deletion
read-back false-fails once per record even after successful deletion — the supported uninstaller
needed 3 invocations to fully complete on real hardware (attempt 1 exited 70 after home/user removal,
attempt 2 exited 70 after group/install-state removal, attempt 3 succeeded). This is expected
resumable behavior, not a regression, though the underlying false-fail was itself fixed in #20.

**Negative result:** manual VM reset (removing payload, `/var/db/brewmdm`, installer state, chowning
`/opt/homebrew` back, deleting account/group, forgetting receipt) is explicitly NOT the supported
path — it is exactly what this issue exists to make unnecessary.

## #20 — OpenDirectory deletion read-back false-fails once per service record during uninstall

User/group deletion each tolerate a bounded stale read-back (up to three fresh absence observations,
250ms apart, ~500ms max added latency per record) before failing closed; a single uninstall
invocation now completes the full home+user+group teardown. Commit
`d5f0ae0bef789a2e680447173fa8c0945337adfd`.

**Trap discovered live during #15's proof:** `ODRecord.delete()` removes the record, but an
*immediate* POSIX/OD read-back still observes stale state and throws `readbackFailed` — the supported
uninstaller needed three separate invocations before this fix to complete on a real populated
endpoint.

**Non-guessable:** retry bound is three fresh absence observations separated by 250ms (500ms max
added latency per deleted record); each OpenDirectory absence observation opens a **new local
ODNode** — the same fresh-node absence path is reused by final teardown verification specifically so
the long-lived mutation node cannot reintroduce stale state later in the same invocation.

**Standing constraint:** conflicting or persistently present records still fail closed — the retry
tolerance is bounded, not unlimited.

**Negative result:** live re-proof of this specific fix was not attempted at completion time because
the only permitted re-enrolled macOS 26 endpoint had already been terminally retired/uninstalled (per
#15); a later comment records that a fresh disposable macOS 26 endpoint exists but is reserved for
Wave 7 package-replacement proof and was deliberately not consumed to re-prove this already-closed
finding.

## #45 — postinstall fails the whole upgrade on a launchctl bootout/bootstrap race

`postinstall` now waits synchronously for a booted-out job to disappear before bootstrapping it,
applied to both system-service restarts and the GUI user-agent restart. No commit named in the
record.

**Trap:** `launchctl bootout` returns 0 immediately while teardown proceeds asynchronously;
bootstrapping immediately after can hit `EIO` (Input/output error, `Bootstrap failed: 5`) —
intermittent, timing-dependent, not deterministic. A retry of the identical command on the identical
package succeeded minutes later.

**Negative result / trap:** after this failure the endpoint was left with a `pkgutil` receipt naming
the OLD version while the daemon binary on disk and running were the NEW version — the compensating
`trap 'recover_fixed_services || true' EXIT` reloaded every service, so nothing was left unloaded, but
receipt and payload disagreed. `EndpointUpdateApplyComposition` reads exact packaged identity from the
receipt to decide whether a release is already installed, so a receipt that disagrees with the
binaries is a bad input to the forward-apply gate.

**Standing constraint:** the compensating `trap` must still leave every fixed system job loaded on
any failure path — preserved by the fix.

**Deliberate deferral:** reconciling a receipt that already disagrees with the payload is out of
scope here — the fix is to stop producing that state, not to repair it after the fact. Retry logic
inside the apply job is also out of scope.

## #68 — harden installer and packaging harnesses against fail-open substitutes

Closed — fixed multiple fallback/false-pass gaps across installer, uninstaller, packaging,
product-identifier and signing test harnesses so each rejects a deliberately permissive mutant or a
previously-real production bug. Commits `1714832`, `7f4d813`, `c19cef0` (head
`c19cef0f018cfe6d1e4379a9d01b8c04d8d40d95`), CI `31793562674`.

**Enumerated false-pass classes fixed** (same family of trap as #47/#48/#49 — "a check that silently
confirms whatever was already believed"): cross-variant receipt inspection previously could not
distinguish a genuinely absent `pkgutil` receipt from an operational `pkgutil` failure — now fails
closed on operational error instead of treating it as absence. Package-script generation previously
could mask an unreadable or missing preinstall source file. Negative literal scans (for the old
hardcoded namespace) previously could not distinguish "no match" from "scan failure," and did not
reject unresolved product-prefix placeholders. Generated launchd `MachServices`/counts/`Program`
paths lacked exact assertions. Postinstall compensation and the full uninstaller lacked executable
failure/order/status coverage. The signing harness needed to build the **requested** variant using
the **exact resolved** protocol checkout, and refuse a production-namespaced artifact before codesign
when testing the test variant. Opposite-variant package proof needed to use the resolved exact-SHA
protocol checkout rather than assuming network access or a `.build/checkouts` layout. The PATH shim's
static/Bash tombstone proof needed to run inside the normal repository gate rather than being a
separately skippable check.

**Standing constraint:** no protocol, host, deployment, or signing mutation was authorised by or
performed under this issue — the signing harness changes were syntax/static-validated only; actual
signing remains Rob-owned.

Condensed from GitHub issues #12, #14, #15, #20, #45, #68; originals at
docs/history/issues/0012.md, docs/history/issues/0014.md, docs/history/issues/0015.md,
docs/history/issues/0020.md, docs/history/issues/0045.md, docs/history/issues/0068.md.
<!-- SECTION:DESCRIPTION:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Fixed a cluster of installer/release-gate/uninstall/postinstall lifecycle defects that each presented as silence or an unrecoverable wedge (PackageKit swallowing preinstall's exit status, a missing protocol-root env var on the release workflow, rmdir on a non-empty service home, OpenDirectory read-back false-fails, and a launchctl bootout/bootstrap race), then closed a set of false-pass gaps across the installer/packaging/signing test harnesses. Issues #12, #14, #15, #20, #45, #68.
<!-- SECTION:FINAL_SUMMARY:END -->
