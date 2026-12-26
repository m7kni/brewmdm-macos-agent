---
kind: explanation
reader: contributor
---

# Device identity custody

`BrewMDMDeviceIdentity` owns one tenant-neutral P-256 signing key. The key is
identity authority; host names, serial-like metadata, inventory fields and
owner-approved display or placement metadata are never identity or tenant
authority.

## Key custody and signing

Production has one custody path on every supported macOS version:
`system-keychain-root-helper/v1`. The root helper creates and retains one
permanent P-256 private key in `/Library/Keychains/System.keychain` under root
authority. The non-root daemon and containment coordinator never receive or
persist private-key material; they request the public key or a signature over
the authenticated XPC boundary.

The signing service accepts only the exact same-team daemon and containment
identities running as the fixed `brewmdm` account. Its closed purposes are the
published device-authentication, device-lifecycle, enrollment-commitment,
enrollment-binding, endpoint-log-batch and version-lock-application-receipt protocol revisions. It accepts no caller-selected key, keychain, locator,
algorithm, executable, command, path or mutation. The status service remains a
separate CLI-only XPC surface.

Secure Enclave use from a launchd daemon is unsupported by Apple, so production
never attempts it and has no software fallback or OS-version branch. There is
no assurance-attestation field: the server enrollment record stores the single
versioned custody identifier instead. The only exported key material is the
validated uncompressed X9.63 public key. Signatures are raw IEEE-P1363
ECDSA-SHA256 and are verified by the client before use.

There is no alternate local active/staged key store. A future custody-version
change is an explicit owner-authorized wipe and re-enrollment, not a
compatibility migration. One deliberate recovery exists: when the System
keychain refuses the existing key because its access control needs interaction
the non-interactive service cannot give, the root helper deletes that key and
creates a new one. The new key is a new device identity, so the device must
re-enrol; the old identity is never reused or silently continued.

## Proof boundary

`DeviceIdentityProofBuilder` signs only protocol-owned framed bytes from
`BrewMDMProtocol`, including authentication-v2, lifecycle-v1,
enrollment-commitment-v1 and enrollment-commitment-v2 domains. Security-framework
DER signatures are converted to exact raw IEEE-P1363, normalised to low-S by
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
