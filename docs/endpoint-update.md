# How an endpoint updates itself

One page on what actually triggers an agent update, who decides what, and where
the boundaries are. For the compatibility-window inputs see
[endpoint update release windows](endpoint-update-release.md); for reading a
failure see [reading an endpoint](endpoint-diagnostics.md).

## It is a pull, on a fixed clock. Nothing is pushed.

There is no push channel for updates. The control plane never contacts an
endpoint; it only decides what an endpoint will be told when it next asks. Two
independent launchd jobs drive everything, and **they never talk to each other**:

| Job | Runs as | Cadence | What it does |
| --- | --- | --- | --- |
| `<prefix>.daemon` | `brewmdm` (unprivileged), `KeepAlive` | Resolve poll delay, with a protocol fallback | resolve, verify, download, assess, stage |
| `<prefix>.apply` | root, `RunAtLoad false` | `StartInterval` from `applyIntervalSeconds` | install a staged package |

`<prefix>` is `uk.brewmdm` for test builds and `app.brewmdm` for production builds.

After a successful resolve cycle, the daemon waits for the response's
`pollAfterSeconds`. If the cycle throws, it uses
`assignmentPollIntervalFloorSeconds` from `endpoint-update-rollout-limits.v1.json`.
Packaging sets the apply job's `StartInterval` from `applyIntervalSeconds` in
`endpoint-update-apply-limits.v1.json`.

The handoff between them is **a file on disk**, not IPC:
`/var/db/brewmdm/endpoint-update-stage-v1.pkg` plus its manifest, under an
exclusive directory lock. The daemon that talks to the network has no root and
cannot install anything; the job that installs has root and never touches the
network. That separation is why a staged update waits for a separate apply
run; the interval is not an installation deadline.

## Where a release comes from — nothing polls GitHub

The control plane does not discover endpoint updates through GitHub Releases,
a feed, an appcast or a bucket.

Releases are **pushed into it** by an authenticated Owner action. The full chain:

1. `release-package.yml` is dispatched by hand with the version and the
   compatibility window. It builds, signs, notarises and staples, and emits the
   `.pkg` plus a signed manifest per rollout ring.
2. Its only publishing step is `actions/upload-artifact`. **There is not even a
   GitHub Release object** — the package sits as a workflow artifact.
3. Someone downloads that artifact and calls the Owner API from a host that can
   reach the control plane: `POST /api/v1/endpoint-update/releases` with the
   manifests, then `PUT …/packages/{manifestId}` once per ring.
4. The server verifies each manifest signature at registration and stores the
   signed bytes as `bytea`, to be served back byte-for-byte later.

Building an artifact does not register a fleet update. Registration is a
separate authenticated Owner API action.

## What the control plane decides

Eligibility, never timing. An Owner does three things:

1. **`CreateRelease`** submits an independently signed manifest per ring and
   uploads the package once per ring. `ringCount` in
   `endpoint-update-rollout-limits.v1.json` sets the expected manifest count.
   The server verifies each signature at registration and stores the signed
   bytes verbatim (`bytea`, served back byte-for-byte). It refuses while any
   ring of the same variant is still `pending` or `active`, so the previous
   release must be halted first.
2. **`Promote` / `Halt`** — advances a release through its rings, or stops it.
   Rings start `canary` active, `early` and `broad` pending.
3. **`AssignRing`** — puts a device in `canary`, `early` or `broad`. Requires
   `FleetRingManage`. **Every device defaults to `broad`.**

## One poll, end to end

`GET /agent/v1/endpoint-update/resolve`, authenticated by the device session:

1. The server resolves the session digest to a device, and reads **that device's
   ring and build variant**. Both come from the device row, not from the request.
2. **A rollback directive wins if one exists** for the device's current
   assignment. Otherwise it finds the newest release whose ring matching the
   device's ring is `active`.
3. It returns the signed manifest verbatim, and creates the assignment row in
   state `assigned`.

The agent then, all of it fail-closed:

- **admits** — verifies the manifest signature against the trust roots compiled
  into this build, then checks expiry, package identifier, developer team, the
  agent-version window and the macOS-version window
- **downloads** the package by manifest id
- **assesses** it independently: Gatekeeper, and the XAR metadata against the
  manifest. A signature the server vouched for is not enough
- **stages** it durably, after re-checking size and SHA-256 against the manifest
- **acknowledges** with `POST /stages`, moving the assignment to `staged`

After a failed cycle, the daemon waits for the fallback interval before polling
again. Refusal logs name the stage and cause where available. See
[reading an endpoint](endpoint-diagnostics.md).

## Applying

The root job takes its own apply lock and reads the staged package through the
staging store. It verifies the signature, expiry, size and digest, then runs
Gatekeeper on the verified copy it will install.

- **Already installed:** a matching version stops apply unless a failed install
  attempt is still recorded for that manifest. A matching bundle by itself is
  not proof that postinstall succeeded.
- **Forward only:** a different version must be newer than the installed one,
  and its manifest must meet the persisted rollback floor.
- **Attempt budget:** `maximumApplyAttemptsPerManifest` in
  `endpoint-update-apply-limits.v1.json` limits installer attempts. Exhausting
  the budget records a durable failure rather than looping.

Only then does it spawn `/usr/sbin/installer -pkg … -target /` with a fixed
argument vector and a fixed `PATH`.

## Reporting back, and the automatic brake

The daemon reports the terminal outcome — `applied` or `failed` — on a later
poll. The server records it against the assignment, and then re-evaluates the
release. If the failure ratio among applied and failed assignments on the
**active ring** exceeds `automaticHaltFailureRatioBasisPoints` in
`endpoint-update-rollout-limits.v1.json`, the release halts. The control plane
records `automatic-failure-threshold` in the promotion history without an Owner
action.

Rollback is rolling forward. A rollback directive requires the source manifest
and package to still be staged; it does not grant downgrade authority. The
root apply gate refuses lower versions, so recovery from a bad release uses a
higher-versioned rebuild of the good content.

## The properties worth remembering

- **Pull-only, so an offline endpoint is not a failure state**, it is an endpoint
  that has not asked yet.
- **The trust decision is made on the endpoint, against roots compiled into the
  binary.** The control plane's opinion of a manifest is not what admits it.
  macos-agent#47 was a build compiled against the wrong roots, and no amount of
  server-side correctness could have saved it.
- **The protocol settings own the poll floor, apply interval, attempt budget,
  halt threshold and ring count.**
- **The network side never has root and the root side never has the network.**
