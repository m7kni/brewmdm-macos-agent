# Enrollment transport

`BrewMDMEnrollmentTransport` implements interactive and preauthorised device
enrolment. The interactive client creates an in-memory pending claim, proves
possession of the proposed device key and completes the owner-approved flow.
The library does not provide a CLI, browser UI, owner approval, installer,
daemon or polling loop.

## Interactive trust and state flow

1. The caller supplies one exact HTTPS origin, optionally a separate browser
   approval origin, a bounded device name and optional placement, and the same injected P-256 signer whose public key is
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

## Browser approval origin

Every request goes to the configured API origin. The owner approves an interactive claim in a browser,
which may need a different origin when the agent API is served on a separate device origin. The optional
`approvalOrigin` key of `/private/etc/brewmdm/enrollment.v1.json` names that browser origin:

```json
{
  "origin": "https://device.example.com",
  "approvalOrigin": "https://console.example.com",
  "proposedDeviceName": "Build Mac",
  "proposedPlacement": null
}
```

- The value is one bare canonical HTTPS origin, in the protocol's canonical-origin grammar. `null`, any other
  value, a duplicate or an unknown key refuses the whole configuration. It is accepted in all
  forms. For a legacy single-use enrolment, only authenticated terminal cleanup can enable an
  interactive claim. A reusable enrolment never switches to interactive on a server refusal.
- With the key, a claim's verification URI must be exactly
  `<approvalOrigin>/activate-device?code=<locator>`, compared byte for byte. The API origin is then refused, unless it is the same origin.
- Without the key, the verification URI is checked against the API origin as before.
- It is local configuration only. It is never sent, signed, stored in the enrollment binding, read from a
  response or used to select transport. The binding, sessions, trust context and bootstrap use `origin`.
- An agent built before this key refuses a configuration that contains it, and an enrolled Mac reads this file
  for every session. So an older agent on a Mac with the key has no session, no policy and no update, and
  cannot roll itself forward: someone with root has to edit the file there. Update the agent first, never
  authorise a rollback past this version while the key is present, and remove the key before going back.

## Reusable managed enrolment

Use the paired control plane and Mac agent before enabling this mode on a Mac with no existing
binding or unresolved single-use enrolment. Add `"enrollmentMode":"reusable"` to the existing
root-owned configuration. Do not supply `instanceId` or `authorizationId`. Set `proposedPlacement`
to the placement on the minted token, including `null` if unset. The server chooses the group and
placement. The Mac checks the receipt against the configured placement; this does not move the
endpoint or override a server decision.

The management system stages one local copy of the bearer at
`/private/var/db/brewmdm/reusable-enrollment-token.v1`. The service home must be owned by the
`brewmdm` account and group with mode `0700`. The file has the same owner and group and mode `0600`.
Supply exactly the canonical unpadded base64url token bytes, without a newline. Never put the token
in the configuration, command arguments, diagnostics or an environment variable. The installer
neither fetches nor stages this input. Do not configure automatic replenishment on a Mac after a
failed or ambiguous enrolment.

Before network use the daemon validates, unlinks and syncs this local copy. It uses the same endpoint
key and claim for bounded retries. Completion replay uses the same proof and idempotency key and
never starts another claim. A refusal, missing token, exhausted retry budget or lost local binding
publication does not start interactive enrolment or retry the token on restart. A completion could
have committed on the server even if the Mac lost the response or stopped before saving the binding.
Check server state before re-staging or explicitly switching an unenrolled Mac to interactive. An
interactive claim still requires a person's approval. If the server returns the receipt without the
original session, the Mac can keep the binding and ask for a new session. That does not establish
policy trust: the server still decides whether the new session can fetch the policy bootstrap.
Never edit a legacy configuration to bypass unresolved recovery. Remove the reusable selector and
any staged input before rolling back to an agent that does not understand it.

## Interactive retry, cancellation and concurrency

The interactive client never sleeps, polls or retries autonomously. A definitive `429` or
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

Only a bare HTTPS origin is accepted.
[`URLSessionEnrollmentHTTPTransport`](../Sources/BrewMDMEnrollmentTransport/URLSessionEnrollmentHTTPTransport.swift)
constructs the fixed claim, challenge and completion paths. It also sends
preauthorised prepare requests for first use or recovery to
`/agent/v1/enrollment/preauthorized/prepare`. If prepare reports a consumed
binding, the preauthorised client can query its disposition at
`/agent/v1/enrollment/preauthorized/reconcile`.

The transport uses an ephemeral `URLSession` with no cache, cookies, shared
credential storage or redirects. Requests and incrementally captured responses
are capped by `DeviceAuthenticationV2Limits.enrollmentIngressBytes`.
`makeConfiguration` sets the local `timeoutIntervalForRequest` and
`timeoutIntervalForResource` defaults. `send` sets the local request timeout;
these timeouts are not protocol limits.

Claim authorization is constructed immediately before dispatch from the
retained claim ID and secret. Claim secrets, proof signatures, challenges,
idempotency keys and any transient session bearer never enter public results,
descriptions, reflection, files, preferences, environment, command arguments
or diagnostics.

## Explicitly deferred

Interactive pending claim state is intentionally abandoned on process exit.
Preauthorised recovery is a separate flow, not a way to resume an interactive
claim secret. Durable sessions, reporting cadence and queueing,
package-operation authority, release signing, notarisation and distribution
remain separate contracts.
