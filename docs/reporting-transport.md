---
kind: reference
reader: contributor
---

# Reporting transport

`BrewMDMReportingTransport` sends Homebrew inventory and other agent requests.
For an inventory report, the caller decides when to collect and report; the
inventory client neither stores the report nor schedules a retry after it returns.

## Request flow

1. Collect one `HomebrewInventorySnapshotV2`, encode it as JSON, and require a
   successful protocol decode/verification before it can be sent.
2. Obtain an in-memory device session through the fixed device-authentication
   challenge and session exchange.
3. POST the verified snapshot to
   `/agent/v1/inventory/homebrew/snapshots` with that session as a Bearer
   credential.
4. Require HTTP `200` and a strict `committed` or `replayed` receipt.

The session exchange is bound to `POST /agent/v1/authentication/session` by a
protocol-owned proof challenge and body digest. The session credential length
is `DeviceAuthenticationV2Limits.credentialBytes`. The credential stays in
process memory and is not written to preferences, files, environment variables,
command arguments or diagnostics.

## Transport boundary

The transport accepts only a bare HTTPS origin: no path, query, fragment or
embedded user information. The fixed route families in
[`URLSessionAgentHTTPTransport`](https://github.com/m7kni/brewmdm-macos-agent/blob/main/Sources/BrewMDMReportingTransport/URLSessionAgentHTTPTransport.swift)
use two prefixes:

- `/agent/v1/` for authentication, inventory, policy, operations, catalogue,
  device facts, app reporting, runtime-surface status, endpoint-log streaming,
  command analytics and version-lock receipts;
- `/api/v1/agent/` for dependency edges, custom attributes, command offers,
  endpoint secrets and install candidate licence evidence.

HTTP requests use an ephemeral `URLSession` with no cache, cookies, shared
credential storage or redirects. Body limits depend on the route and direction:
for example, `DeviceAuthenticationV2Limits.authenticationIngressBytes` for the
control body cap, `HomebrewInventoryLimits.maximumSnapshotV2EncodedBytes` for
inventory uploads and `EffectivePolicyV2Generated.outerIngressBytes` for
policy responses. The default HTTP request timeout is set in `send`, and
`defaultResourceTimeoutInterval` provides the default resource timeout. These
are local settings. Operation long polls and messages use the separate
`operationPollTimeout` and `operationMessageTimeout` values derived from
`OperationTransportLimitsV1`.

Copies of one transport share an ephemeral session for each pair of request
and resource timeouts. Foundation can reuse a connection to that origin. An
open connection keeps the TLS handshake it started with. After a server closes
the connection, Foundation handles the next handshake and evaluates the server
certificate. Sleep or a network change can interrupt a request. The transport
reports failures to the caller without adding a retry.

Malformed origins, responses, body sizes and transport failures surface only as
fixed error codes; raw report data, response bodies, headers and credentials
are not diagnostic output.

## Receipts and retry limits

A successful inventory response must contain exactly `status` and `receipt`. The receipt
must contain exactly `id`, `collectedAt`, `acceptedAt` and `becameCurrent`.
The ID is a canonical lowercase UUIDv4. Timestamps must be valid UTC calendar
dates in `YYYY-MM-DDTHH:MM:SSZ` form, with optional fractional seconds before
`Z`. `becameCurrent` must be a JSON boolean, not a number. The response must
fit the authentication ingress byte, nesting depth and aggregate JSON node
limits in `DeviceAuthenticationV2Limits`. Unknown, missing or substituted fields,
invalid values and responses exceeding those limits are terminal failures for
that report call.

If your inventory endpoint returns numeric values for `becameCurrent`, invalid
dates or an over-limit response, change it to return a valid receipt. Otherwise
the agent treats the upload as failed even if the server committed the snapshot.

The module retains the encoded report in memory for the duration of a single
call. `HomebrewInventoryReportClient.report()` sets the local attempt budgets
for credential acquisition and inventory upload. An ambiguous challenge/session
transport failure or an
explicit `429`/`502`/`503`/`504` starts a fresh acquisition cycle with a new challenge and
idempotency key. An ambiguous inventory transport failure or upload
`429`/`502`/`503`/`504` retries the exact retained bytes. An initial upload `401` permits
one fresh session acquisition before resending those bytes; a second `401` is
terminal. It never recollects while retrying. Retry delays use capped
exponential jitter, limited by `ReportingRetryPolicy.maximumDelay`.

## Policy application reports

The daemon records policy application acknowledgements and, when a policy
contains a version-lock assignment, signed version-lock application receipts.
It keeps pending reports in local journals and attempts delivery again during
policy convergence or refresh. A reporting failure does not change the policy
application result.

For either report, an HTTP `401` causes the agent to invalidate the rejected
session, acquire a session and retry once with the same report. If the retry
also returns `401`, the acknowledgement stays pending, but the version-lock
receipt is removed from the pending journal. Version-lock receipts are also
removed on HTTP `400` or `409`. Before sending, the agent also removes receipts
for a different device or an older authority version, and receipts with the
same authority version but a mismatched key. They are not marked as delivered.
A receipt for the same device with a newer authority version stays pending for
a reporter using that binding.

Temporary version-lock delivery failures, including HTTP `429`, HTTP `503` and
transport failures, leave the signed receipt pending for a later attempt with
the same bytes. Other refused responses also leave it pending, apart from the
statuses above. A later policy application can produce a new receipt after an
earlier one was removed.

The unified log uses subsystem `brewmdm` and category
`version-lock-application-receipt`. The event
`version-lock-application-receipt-refused` can indicate a removed receipt or a
response that remains pending; it does not by itself distinguish those cases.

## App observation receipts

The daemon runs an app observation pass followed by a definition-file pass.
Each pass can upload up to 8 receipts concurrently, so receipts can arrive out
of scope order. This limit applies separately to each pass.

Every authenticated `GET /agent/v1/app-reporting/definition-files/scope`,
including each page, and `POST /agent/v1/app-reporting/definition-files` sends
`BrewMDM-Definition-Reader: shared-labels-v1`. This advertises the agent's
[fixed set of reviewed definition files](https://github.com/m7kni/brewmdm-macos-agent/blob/main/Sources/BrewMDMInventoryCollector/DefinitionFileReader.swift).
The agent refuses a scope that names a path outside that set and sends no
receipt for it.

After a pass observes a missing route, a temporary server failure or an
enrolment change, it stops scheduling uploads and cancels the remaining
in-flight uploads. Some uploads may already have completed. A withdrawn scope
does not stop the other uploads.

## Cancellation and exclusions

Cancellation is checked before and between the authentication stages and before
each HTTP request. Cancelling a request stops its own transfer and produces
a fixed cancellation error. Other requests on the session can finish. When
the last copy of a transport goes away, its sessions finish pending work and
invalidate themselves.

The inventory client excludes a daemon, launchd item, installer, enrollment,
device lifecycle management, durable offline queue, background delivery,
reporting cadence, generic credential persistence, package mutation, root
helper, signing, notarisation and release distribution. Server authorization,
replay storage, inventory retention and audit semantics remain control-plane
authority.
