---
kind: reference
reader: contributor
---

# Enrollment transport

`BrewMDMEnrollmentTransport` implements device enrolment by an enrolment token
and by interactive approval. The interactive client creates an in-memory pending claim, proves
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
   sends the validated platform and Homebrew prefix proposal, or the selected
   reader-pairing proposal, for a completion challenge. It signs the challenge
   and submits one retained proof body with one retained idempotency key.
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
  value, a duplicate or an unknown key refuses the whole configuration. It is accepted with
  and without an enrolment token, because a refused token falls back to an interactive claim.
- With the key, a claim's verification URI must be exactly
  `<approvalOrigin>/activate-device?code=<locator>`, compared byte for byte. The API origin is then refused, unless it is the same origin.
- Without the key, the verification URI is checked against the API origin as before.
- It is local configuration only. It is never sent, signed, stored in the enrollment binding, read from a
  response or used to select transport. The binding, sessions, trust context and bootstrap use `origin`.
- An agent built before this key refuses a configuration that contains it, and an enrolled Mac that has this
  file reads it for every session. So an older agent on a Mac with the key has no session, no policy and no update, and
  cannot roll itself forward: someone with root has to edit the file there. Update the agent first, never
  authorise a rollback past this version while the key is present, and remove the key before going back.

## Interactive retry, cancellation and concurrency

The interactive client never sleeps, polls or retries autonomously. A `429` or
`503` returns fixed retry state for an explicit caller action. So does a `502` or `504`
from a load balancer, except on the interactive possession proof. The server may have
accepted that proof already and refuses a second one, so the claim ends and the caller
starts a new one.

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
[`URLSessionEnrollmentHTTPTransport`](https://github.com/m7kni/brewmdm-macos-agent/blob/main/Sources/BrewMDMEnrollmentTransport/URLSessionEnrollmentHTTPTransport.swift)
constructs the fixed claim, challenge and completion paths. For [managed
enrolment](mode-1-integration-kit.md#managed-enrolment), the daemon uses the
enrolment token only in claim initiation. A token for one Mac and a token for
many use the same path. Token claims use initiation v3, commitment v2 and
completion receipt v2. The claim proof binds the supplied presenter and custody
on both creation and replay. The commitment also binds the platform, Homebrew
prefix and `system-keychain-root-helper/v1` custody. The receipt must match the
held claim and commitment, including on replay. Interactive claims continue to
use commitment v1. The device signs the key-possession proof and the
enrolment commitment as usual, and the agent verifies no signed server response
before the claim. The daemon keeps no enrolment state on disk until the Mac is
bound. The daemon repeats a claim, proof or completion that got no clear answer,
a bounded number of times. The server answers a repeated claim with the one it
already made. It does so under a new device name too, so if the Mac is renamed
the next claim uses the current name. The server also accepts the same proof
again for a token claim. Only the server's own refusal message counts as a
refusal of the token. After a refusal,
or when the retries run out, the daemon falls back to a new interactive claim,
never to an approved session. When the retries run out, the daemon keeps the
claim in memory and goes on with it before the next interactive claim, unless an
install, a profile or a change of the token source has put another token in
place of its own. While an interactive claim waits for
approval, the daemon looks again after each try. A token that it has not yet
claimed with ends the wait, unless the completion has already been sent. A claim whose
proof the daemon knows to be accepted goes on, because its token is spent. A
staged token file stays while its claim has no clear answer, so a restarted
daemon claims with it again. When a profile token replaces such a claim, the
daemon removes the file only if it still holds that claim's token. The name of
the earlier claim is not kept over a restart: a restarted daemon uses the
current name.

After token enrolment, the daemon stores a signed v5 binding at
`/private/var/db/brewmdm/enrollment-binding.v5`. It verifies the record against
the device key, platform, custody and configured origin. An existing v4 binding
continues to be used without conversion; interactive enrolment uses v4. If v4
and v5 are both present, or the v5 record is invalid, the daemon fails closed
instead of starting a new enrolment. An enrolled Mac can resume from its
verified binding without enrolment configuration, but a configured origin must
match the binding. Use the [supported uninstaller](mode-1-integration-kit.md#removal-and-replacement)
for a reset rather than deleting state by hand.

A configuration file from an older setup may still contain `instanceId` and
`authorizationId`. The daemon checks their form, ignores their values and reads
the file as if it had `"enrollmentTokenSource": "file"`. Do not write these keys
in a new file. The installer deletes the enrolment records that older agents
left in `/private/var/db/brewmdm-preauthorisation`.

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
A token claim is abandoned in the same way, but a token whose proof was not
accepted stays staged for the next start. A daemon that stops after the server
accepted the proof, and before the Mac is enrolled, needs a new token or an
interactive claim. Durable sessions, reporting cadence and queueing,
package-operation authority, release signing, notarisation and distribution
remain separate contracts.
