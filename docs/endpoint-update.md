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
| `<prefix>.daemon` | `brewmdm` (unprivileged), `KeepAlive` | 300 s poll | resolve, verify, download, assess, stage |
| `<prefix>.apply` | root, `RunAtLoad false` | `StartInterval` 300 s | install a staged package |

`<prefix>` is `uk.brewmdm` for test builds and `app.brewmdm` for production builds.

Both intervals come from the protocol, not from the agent:
`assignmentPollIntervalFloorSeconds` in `endpoint-update-rollout-limits.v1.json`
and `applyIntervalSeconds` in `endpoint-update-apply-limits.v1.json`.

The handoff between them is **a file on disk**, not IPC:
`/var/db/brewmdm/endpoint-update-stage-v1.pkg` plus its manifest, under an
exclusive directory lock. The daemon that talks to the network has no root and
cannot install anything; the job that installs has root and never touches the
network. That separation is the point, and it is why an update can sit staged
for up to 300 seconds before it is applied.

## Where a release comes from — nothing polls GitHub

The control plane makes **no outbound requests for updates at all**. It does not
watch GitHub Releases, a feed, an appcast, or a bucket. Its only outbound HTTP
is OIDC discovery and the Cloudflare email API; there is no GitHub coupling
anywhere in it beyond Go module import paths.

Releases are **pushed into it** by an authenticated Owner action. The full chain:

1. `release-package.yml` is dispatched by hand with the version and the
   compatibility window. It builds, signs, notarises and staples, and emits the
   `.pkg` plus three signed manifests.
2. Its only publishing step is `actions/upload-artifact`. **There is not even a
   GitHub Release object** — the package sits as a workflow artifact.
3. Someone downloads that artifact and calls the Owner API from a host that can
   reach the control plane: `POST /api/v1/endpoint-update/releases` with the
   three manifests, then `PUT …/packages/{manifestId}` once per ring.
4. The server verifies each manifest signature at registration and stores the
   signed bytes as `bytea`, to be served back byte-for-byte later.

Step 3 is a **manual step, and the only unautomated link in the chain**. It is
deliberate to the extent that publishing a fleet update should be an attributable
Owner action rather than a side effect of a green build — but it is not a
designed control, it is simply not built yet. Automating it needs a machine
identity holding the release-management permission, which is a design question
and not a wiring one.

## What the control plane decides

Eligibility, never timing. An Owner does three things:

1. **`CreateRelease`** — submits three independently signed manifests, one per
   ring, and uploads the package once per ring. The server verifies each
   signature at registration and stores the signed bytes verbatim (`bytea`,
   served back byte-for-byte). It refuses while any ring of the same variant is
   still `pending` or `active`, so the previous release must be halted first.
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

Nothing here is retried aggressively. A refusal simply means the next poll tries
again 300 seconds later, and the refusal is logged with the stage and cause that
produced it — see `endpoint-diagnostics.md`. Until #39 that path was silent, and
every rejection was indistinguishable from a healthy endpoint with nothing to do.

## Applying

The root job takes the same lock, reads the staged package, and re-does the work
it cannot take on trust — signature, expiry, size, digest, Gatekeeper — because
the staged file has been sitting on disk since some earlier poll.

Then three gates, in order:

- **already installed** — if the installed release version equals the manifest's,
  it stops. This is why hand-installing version N and registering version N
  proves staging but can never prove apply.
- **forward only** — the manifest must be ahead of what is installed and at or
  above the persisted rollback floor.
- **attempt budget** — `maximumApplyAttemptsPerManifest` is 3. Exhausting it
  writes a durable failure drop rather than looping.

Only then does it spawn `/usr/sbin/installer -pkg … -target /` with a fixed
argument vector and a fixed `PATH`.

## Reporting back, and the automatic brake

The daemon reports the terminal outcome — `applied` or `failed` — on a later
poll. The server records it against the assignment, and then re-evaluates the
release: if failures on the **active ring** exceed
`automaticHaltFailureRatioBasisPoints` (1000, i.e. 10%), the whole release is
halted with reason `automatic-failure-threshold`. No human is needed for that,
and the halt is written into the promotion history like any manual one.

Rollback is the same machinery in reverse: a signed rollback directive names a
source and destination manifest digest, resolve hands it out ahead of any
forward assignment, and the agent verifies the directive against the manifest it
currently holds before staging the destination.

## The properties worth remembering

- **Pull-only, so an offline endpoint is not a failure state**, it is an endpoint
  that has not asked yet.
- **The trust decision is made on the endpoint, against roots compiled into the
  binary.** The control plane's opinion of a manifest is not what admits it.
  macos-agent#47 was a build compiled against the wrong roots, and no amount of
  server-side correctness could have saved it.
- **Every numeric bound is protocol, not code.** Poll interval, apply interval,
  attempt budget, halt threshold, ring count.
- **The network side never has root and the root side never has the network.**
