---
id: BMA-0012
title: 'Implement P-256 device identity, rotation and System-keychain custody'
status: Done
assignee: []
created_date: '2026-08-14 15:50'
labels:
  - historical
dependencies: []
ordinal: 12000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
## What and why

Shipped `BrewMDMDeviceIdentity` (P-256 signing, Secure-Enclave-preferred with a Keychain fallback, byte-exact protocol proof construction) and its crash-safe key-rotation/lifecycle successor `DeviceIdentityLifecycleKeyProvider`. Separately, migrated the Apple developer signing identity to a new team, which exposed and then fixed a defect where a signing-identity change permanently orphans the on-device identity key in the System keychain, and closed the resulting uninstaller/runbook hygiene gap.

## Architectural decisions (with reasons)

- Prefer Secure-Enclave-backed non-exportable P-256 signing; use protected agent-only Keychain-backed software P-256 as the explicit fallback. Reason: minimizes exportable private-key material while still supporting hardware without a Secure Enclave. Export only the exact 65-byte uncompressed public key, never private key material; signatures are converted to exact 64-byte IEEE-P1363 and normalized to low-S before transmission. Secrets and session credentials are process-memory-only in this slice — never preferences, environment, argv, logs, or repository fixtures.
- Key-rotation durable phases are exactly `preparing`, `staged`, `server-committed`, `promoting`, `cleanup-required`; the active key pointer never changes before durable server-commit evidence, so a crash at any boundary recovers deterministically without guessing and without risking two simultaneously-active keys. The old active key stays usable until durable server commit; re-enrollment without usable active custody prefers Secure Enclave then falls back to software Keychain, matching the original preference order. Lifecycle state stores no private key, session/claim credential, or secret, ever.
- The System-keychain-orphan fix only deletes-and-recreates a key on `errSecInteractionNotAllowed` (`-25308`); key absence uses the ordinary create path; a healthy key is left untouched; every other (non-ACL) signing error leaves the existing key intact — fail-safe, does not delete on ambiguous errors. The resulting re-enrolment deliberately presents as a new enrolment through the existing path.
- The uninstaller now removes the tagged key from the System keychain idempotently — `errSecItemNotFound` (`-25300`, "already gone") must not fail the uninstall.

## Privilege boundary — the Secure Enclave decision, in full

The device-identity design in this group is Secure-Enclave-**preferred**, not Secure-Enclave-avoided: it attempts hardware-backed signing first and falls back to software Keychain only when Secure Enclave is unavailable, explicitly to minimize exportable key material. This is a deliberate architectural choice recorded on #3/#4, not an experiment that ruled Secure Enclave out. Separately, the read-only status companion shipped in this repository's other group is explicitly barred from any Secure-Enclave, fallback, or OS-version-branch capability at all — but that is a scope boundary for a component that owns no device identity, not a rejection of Secure Enclave use elsewhere in the agent. These extracts do not contain the experiment that produced the project-wide "never attempt Secure Enclave" rule, because it is recorded in the **other** repository: `control-plane` issue #6 (`control-plane/docs/history/issues/0006.md`) states the root cause of blocked enrolment on macOS 27 as *"non-login Secure Enclave custody: the service account has no unlockable keybag/default keychain, so CryptoKit creation is denied before persistence"*. **So the SE-preferred design described above is superseded.** The current standing constraint is absolute — no Secure Enclave, no fallback path, no OS-version branch — and it forbids the fallback precisely because the fallback is what made this design look survivable while enrolment was silently failing. Treat everything above as history.

## Corrections (framing intact)

- A CI run for the key-rotation lifecycle (30816340027) failed despite correct source/native test behavior — this was believed to be a source defect and was WRONG. The actual cause was Swift Testing running the new Keychain/flock lifecycle suite concurrently with timing-sensitive POSIX cleanup tests on the macOS 26 runner, producing load-induced deadline/cancellation failures. Fix was making the complete Swift gate run serially, not touching production behavior.
- The manual `SecItemDelete` workaround initially applied to both lab VMs for the orphaned-key defect was purely manual, not in the code — a future reader finding both endpoints enrolled must not read that as evidence the code fix existed at that time.

## Traps and false-pass mechanisms

- A direct headless SSH Keychain runtime probe on macOS 26 failed closed because that session has no unlocked default Keychain — correctly attributed to belonging to a later installer/dedicated-agent-account slice, not misreported as a runtime pass.
- The orphaned device-identity key is locatable only by `kSecAttrApplicationTag` combined with an explicit `kSecMatchSearchList` naming the opened System keychain. Both `kSecAttrLabel` and `kSecAttrApplicationLabel` return `-25300`, which reads identically to "the key is already gone" and sends investigation down a dead end. There is no `security delete-key` CLI subcommand.
- The documented full-clean-reset runbook does NOT clear this key — it removes the app, containment/daemon bundles, launchd plists, `/var/db/brewmdm`, `/private/var/db/brewmdm-installer`, the service account/group, and the `pkgutil` receipt, but never touches the System keychain, leaving a permanently unenrollable endpoint with no diagnostic naming the cause.
- A local secrets file continued pointing at the OLD signing team's credentials after OpenBao had already been repointed to the new team; authentication succeeded (old credentials were still valid), so the drift was invisible until a submission lookup failed with "Submission does not exist or does not belong to your team." CI was unaffected because the release workflow reads signing material from OpenBao, not this file.
- A notarisation submission that appeared stuck was actually not rejected — CI hit its 45-minute timeout and cancelled while Apple was still processing; the submission later showed status Accepted. The ceiling was too low for a first submission from a brand-new team.

## Privilege boundaries (Apple signing)

- Creating `DEVELOPER_ID_APPLICATION_G2` / `DEVELOPER_ID_INSTALLER` certificates can only be performed by the Apple Account Holder via the web portal — the public API refuses with "This operation can only be performed by the Account Holder."
- Revoking an existing Developer ID certificate can only be done by Apple Developer Program Support, not via API, even with valid account credentials.
- The device identity private key's ACL pins the signing code's team identifier (`certificate leaf[subject.OU]`); when the root helper is re-signed under a different team, the ACL falls through to `KeychainPromptAclSubject`, which a launchd daemon (no UI session) cannot satisfy — fails with `SecKeyCreateSignature` error `-25308` / `errSecInteractionNotAllowed`.

## Negative results

- Revocation of the seven old-team Developer ID certificates could not be completed via API (Apple policy, not a permission gap) — remains a Rob-owned action requiring an Apple Developer Program Support request; not blocking since the new-team path already reached terminal success.
- The associated staging database was fully dropped and recreated during the team migration, not migrated (55 commits / 19 schema files behind, no incremental migration path exists, pre-v1 status permits this). Pre-wipe dump retained at `/tmp/brewmdm_internal-pre-f84e575-20260812.dump` inside the postgres container.
- The adjacent premise from a separate issue (#15) — that the uninstaller `exit 70`s via `rmdir` on a non-empty `/var/db/brewmdm` — was rechecked during this work and found already fixed (current source performs bounded descriptor-relative recursive removal); no repair was needed.
- The recovery path still presents as a new enrolment even after both the code fix and the uninstaller fix, so the old endpoint row and its accumulated evidence are orphaned each time the recovery mechanism fires. Closing the "silently left behind key" hygiene gap does not change that re-enrolment-as-recovery orphans history.

## Non-guessable specifics

- Protocol pins: #3 `77c80e3f92452102a10d113a2506862fc10cff5f`; #4 v0.3.0 `c4671993c99d75dbce4402a9beb8ce479d5a5f9c`.
- Old signing team `D3CJ67Z95V`, new team `YU65KTP3N8` (M7KNI Ltd); bundle identifier `uk.brewmdm.daemon`; new App ID `5APPCQ4JPQ`; Developer ID Application cert `7CJ4DXQXJB` (local SHA-1 pin `6CFC85F26110798A6C6F16AABA6D1797C4B90D2D`); Developer ID Installer cert local SHA-1 pin `A85FC6317C7A95C3941AB09E952B59409D034873` (Apple does not expose the Installer cert resource through the public certificate API); active profile `5UU68K65BW`, UUID `7f3abe31-1dfb-494d-a95c-da6c15d462bf`.
- Superseded local credentials file retained as `signing.env.D3CJ67Z95V.superseded-20260812`; repointed 2026-08-12; notarisation timeout ceiling raised to 90 minutes (later real submissions completed under 6 minutes).
- Key tag `kSecAttrApplicationTag = uk.brewmdm.root-helper.device-identity.v1`, stored in the legacy file-based System keychain `/Library/Keychains/System.keychain`. Manual recovery procedure verified on both lab VMs: `SecItemDelete` with `kSecClass=kSecClassKey`, that application tag, and `kSecMatchSearchList` holding `/Library/Keychains/System.keychain`, then restart the daemon to mint a fresh key under the current team's ACL. Successful automated recovery emits closed-vocabulary log record `event=device-identity-key-recovered cause=device-identity-acl-refused`.

## Deliberate deferrals

- Key rotation was explicitly deferred out of #3 into #4; key loss in the #3 slice requires owner re-enrollment.
- The System-keychain-orphan code fix was deliberately deferred on 2026-08-12 because the trigger (a signing-identity change) was dormant, with named un-defer conditions: (a) another signing-identity change becomes likely, including a certificate expiring; (b) work begins on self-hosters building their own agents (control-plane#94), making this a first-run experience rather than a migration edge case; (c) a second reproduction appears from a cause other than a signing-identity change. The fix was nonetheless implemented in a later wave (2026-08-13), overriding the deferral.

Condensed from GitHub issues #3, #4, #57, #58, #63; originals at docs/history/issues/NNNN.md.
<!-- SECTION:DESCRIPTION:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Shipped device-identity signing (`BrewMDMDeviceIdentity`, Secure-Enclave-preferred with Keychain fallback), crash-safe key rotation/lifecycle custody, an Apple developer signing-team migration, and a fix plus uninstaller/runbook cleanup for the System-keychain key-orphan defect that migration exposed. From GitHub issues #3, #4, #57, #58, #63.
<!-- SECTION:FINAL_SUMMARY:END -->
