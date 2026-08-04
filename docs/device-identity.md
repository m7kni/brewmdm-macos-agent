# Device identity custody

`BrewMDMDeviceIdentity` owns one tenant-neutral P-256 signing key. The key is
identity authority; host names, serial-like metadata, inventory fields and
owner-approved display or placement metadata are never identity or tenant
authority.

## Key selection and persistence

The production provider uses `SecureEnclave.P256.Signing.PrivateKey` whenever
`SecureEnclave.isAvailable` is true. Its opaque Secure Enclave representation
is stored as a local-only Keychain generic-password item using
`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`. The representation can
only be used by the originating Secure Enclave and is not exposed by the
module.

The packaged non-login daemon uses a narrower custody adapter because a
background service account has no login Keychain session. It persists only the
Secure Enclave key's opaque, device-bound representation in
`/private/var/db/brewmdm/device-identity-key.v1`. The containing directory must
be owned by the service identity with mode `0700`; the fixed record and its
advisory lock must be regular, no-follow, service-owned mode-`0600` files.
Creation is exclusive, durable and read back through the Secure Enclave before
the key becomes enrollment authority. Unsafe metadata, links, corruption or
key reload failure fail closed without creating a replacement identity. The
general library provider and lifecycle stores retain their Keychain behavior.

When Secure Enclave is unavailable, the provider creates a permanent 256-bit
`SecKey` in the agent account's Keychain. It uses a fixed application tag and
label plus `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`. The deployed
agent's dedicated non-root account and the Keychain application ACL provide
the agent-only boundary. The module does not accept a caller-selected access
group, application tag or production namespace.

Persisted backing always wins over current hardware availability. An existing
software key is not silently replaced if Secure Enclave later becomes
available. An existing Secure Enclave reference that cannot be loaded fails
closed instead of creating a new software identity. Hardware preference is
used only when neither store contains an identity. If both stores contain a
key, the provider treats the conflicting authority as an error instead of
guessing. Neither production signer
has a private-key export API. The only exported key material is the validated
65-byte uncompressed X9.63 public key (`0x04 || X[32] || Y[32]`). Key loss is
recovered by owner-authorized re-enrollment.

## Lifecycle key custody

Rotation stages a fresh key in the active key's existing backing. Re-enrollment
without a usable active key prefers Secure Enclave and falls back to the
software Keychain; it never silently migrates an existing usable software key.
Every generated key has a distinct immutable locator, and an active/staged
locator collision fails closed.

One secret-free Keychain record tracks operation ID and kind, phase, backing,
active/staged locators and public-key fingerprints. The durable phases are
`preparing`, `staged`, `discarding`, `server-committed`, `promoting`, and
`cleanup-required`. `discarding` is restricted to pre-commit staged cleanup
while the old active pointer remains authoritative. Server-commit evidence is
monotonic: a staged-key authentication can advance custody, while old-key
authentication can establish non-commit only before any commit evidence.

Lifecycle transitions hold a Darwin advisory file lock across record, key and
active-pointer operations. Record replacement is compare-and-replace and the
phase graph cannot regress, so a stale process cannot recreate or overwrite a
removed or advanced marker. Promotion first persists server commitment, then
atomically changes the active pointer and reloads/sign-tests the staged key.
Only then may old material be deleted. Every phase resumes idempotently after
restart; missing, duplicate or mismatched records, locators, backings or
fingerprints fail closed without deleting authoritative material.

Lifecycle state never contains a private key, session token, claim credential
or server secret. The provider exposes no recovery guess: `staged` requires
server reconciliation, and cleanup retries remain explicit.

The access policy deliberately requires no biometric or interactive prompt.
This library is intended for the future unattended, dedicated agent account;
installer, account creation, launchd and entitlement design remain separate
work.

## Proof boundary

`DeviceIdentityProofBuilder` signs only protocol-owned framed bytes from
`BrewMDMProtocol`, including the v0.2 authentication and v0.3 lifecycle
domains. CryptoKit raw signatures and Security-framework DER
signatures are converted to exact 64-byte IEEE-P1363, normalized to low-S by
the protocol implementation, encoded as canonical unpadded base64url and
verified against the exported public key before they leave the builder.
Envelope validation, method and route registration, timestamps and body
digests remain protocol authority. This layer performs no enrollment or HTTP
transport.

## Claim and session secrets

`DeviceClaimSecret` and `DeviceSessionCredential` accept exactly 32 bytes and
hold them in process memory. They provide only scoped borrowed-byte access;
they do not conform to `Codable`, `RawRepresentable` or string-conversion
protocols and provide no preferences, environment, argv or persistence API.
Descriptions, debug descriptions, reflection and dumps are redacted.

The backing mutable allocation is cleared with `memset_s` before deallocation.
That is best-effort process-memory hygiene, not a guarantee against copies made
by callers or the operating system. Callers must keep borrowed access narrow
and must not copy credentials into logs, errors, preferences, environment
variables, command arguments or repository fixtures. Public errors are fixed,
secret-free codes and discard underlying Keychain, signer and protocol error
details.
