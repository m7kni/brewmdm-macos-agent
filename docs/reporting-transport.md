# Reporting transport

`BrewMDMReportingTransport` is a library boundary for one Homebrew inventory
report. It is not a daemon, scheduler, installer or durable delivery system.
The caller decides when to collect and report; this module neither stores a
report nor arranges a later retry after it returns.

## Request flow

1. Collect one `HomebrewInventorySnapshotV1`, encode it as JSON, and require a
   successful protocol decode/verification before it can be sent.
2. Obtain an in-memory device session through the fixed device-authentication
   challenge and session exchange.
3. POST the verified snapshot to
   `/agent/v1/inventory/homebrew/snapshots` with that session as a Bearer
   credential.
4. Accept only a strict committed (`201`) or replayed (`200`) receipt.

The session exchange is bound to `POST /agent/v1/authentication/session` by a
protocol-owned proof challenge and body digest. The session credential is
exactly 32 bytes, stays in process memory and is not written to preferences,
files, environment variables, command arguments or diagnostics.

## Transport boundary

The transport accepts only a bare HTTPS origin: no path, query, fragment or
embedded user information. It constructs every agent route itself, in fixed families under `/agent/v1/`:
authentication, inventory, policy, operations, catalogue, device facts,
runtime-surface status, endpoint-log streaming, command analytics and
version-lock receipts. The route builder in `URLSessionAgentHTTPTransport` is the
list of record.

Each request uses an ephemeral `URLSession`. Its cache, cookies and URL
credential storage are disabled, and redirects are refused. Each request and response body is bounded by the limit constant its
protocol owns (for example `DeviceAuthenticationV2Limits`,
`HomebrewInventoryLimits` and `EffectivePolicyV2Generated.outerIngressBytes`
for policy responses); no number is repeated here. Request and resource timeouts are 30 and 60 seconds.
Malformed origins, responses, body sizes and transport failures surface only as
fixed error codes; raw report data, response bodies, headers and credentials
are not diagnostic output.

## Receipts and retry limits

A successful response must contain exactly `status` and `receipt`. The receipt
must contain exactly `id`, `collectedAt`, `acceptedAt` and `becameCurrent`.
The ID is a canonical lowercase UUIDv4 and timestamps must use canonical UTC
milliseconds. Unknown, missing or substituted fields are terminal failures.

The module retains the encoded report in memory for the duration of a single
call. It permits at most three credential-acquisition cycles and five inventory
upload attempts. An ambiguous challenge/session transport failure or an
explicit `429`/`503` starts a fresh acquisition cycle with a new challenge and
idempotency key. An ambiguous inventory transport failure or upload
`429`/`503` retries the exact retained bytes. An initial upload `401` permits
one fresh session acquisition before resending those bytes; a second `401` is
terminal. It never recollects while retrying. Retry delays use capped
exponential jitter, with an upper bound of 15 minutes.

## Cancellation and exclusions

Cancellation is checked before and between the authentication stages and before
each HTTP request. Cancelling an in-flight request invalidates its ephemeral
session and produces a fixed cancellation error.

This slice deliberately excludes a daemon, launchd item, installer, enrollment,
device lifecycle management, durable offline queue, background delivery,
reporting cadence, generic credential persistence, package mutation, root
helper, signing, notarisation and release distribution. Server authorization,
replay storage, inventory retention and audit semantics remain control-plane
authority.
