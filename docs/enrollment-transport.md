# Enrollment transport

`BrewMDMEnrollmentTransport` is a library-only interactive device-enrollment
boundary. It creates an in-memory pending claim, proves possession of the
proposed device key, and completes the existing owner-approved control-plane
flow. It does not provide a CLI, browser UI, owner approval, configuration
store, installer, daemon, polling loop or crash-resume promise.

## Trust and state flow

1. The caller supplies one exact HTTPS origin, a bounded device name and
   optional placement, and the same injected P-256 signer whose public key is
   proposed to the server.
2. The client encodes the claim initiation once. A strict application decoder
   validates the created claim and binds its server-minted claim, device and
   key identifiers to the retained initiation digest.
3. The returned pending capability contains the claim secret only in redacted
   process-memory custody. Its verification URI and locator code are display
   material, not authority.
4. An explicit caller action signs and submits the preapproval proof. Only an
   empty `204` is definitive success. A lost post-dispatch response is reported
   as outcome unknown because this proof is not replay-idempotent.
5. After a human owner approves the claim, another explicit caller action
   requests the exact `{}` completion challenge, signs it, and submits one
   retained proof body with one retained idempotency key.
6. `issued` and a matching immutable `not-reissued` replay both return the same
   non-secret enrollment receipt. A bearer is returned only for `issued`, as a
   validated process-memory credential. The daemon retains it in memory; a
   `not-reissued` replay mints a fresh device session from the enrolled key.

All signed values use the pinned public protocol codec. The application-owned
created/completion wrappers reject duplicate, unknown, missing, malformed or
substituted members before capability state advances.

## Retry, cancellation and concurrency

The library never sleeps, polls or retries autonomously. A definitive `429` or
`503` returns fixed retry state for an explicit caller action.

The completion proof bytes and idempotency key are generated once. A
post-dispatch cancellation or ambiguous response preserves that exact logical
operation for explicit replay; it never obtains another challenge or key.
Pre-dispatch cancellation sends nothing. Preapproval post-dispatch ambiguity
is instead outcome unknown and may progress only if the owner can subsequently
see and approve the claim.

Every copy of a pending capability shares one linearizable state. At most one
action is in flight, concurrent actions fail deterministically, and terminal
failure or success drops retained claim/proof/idempotency material.

## HTTP and secret custody

Only a bare HTTPS origin is accepted. The library constructs the fixed claim,
challenge and completion paths and uses an ephemeral `URLSession` with no
cache, cookies, shared credential storage or redirects. Requests and
incrementally captured responses are limited to
`DeviceAuthenticationV2Limits.enrollmentIngressBytes`. Request and resource
timeouts are 30 and 60 seconds.

Claim authorization is constructed immediately before dispatch from the
retained claim ID and secret. Claim secrets, proof signatures, challenges,
idempotency keys and any transient session bearer never enter public results,
descriptions, reflection, files, preferences, environment, command arguments
or diagnostics.

## Explicitly deferred

Pending claim state is intentionally abandoned on process exit. The Wave 1
daemon now supplies persistent identity/configuration custody, one immutable
binding, automatic approval observation, and a closed CLI status presentation.
Crash-resuming claim secrets remains deliberately absent. Durable sessions,
reporting cadence and queueing, package-operation authority, release signing,
notarisation and distribution remain separate contracts.
