---
kind: explanation
reader: operator
---

# How an endpoint updates itself

The agent polls BrewMDM for updates instead of receiving a push. The service
selects an eligible release for the endpoint's build variant and rollout ring.
The endpoint makes its own trust decision using roots compiled into the agent
and checks that the manifest admits its agent and macOS versions.

## Downloading is not installing

Two independent launchd jobs handle an update. The unprivileged daemon verifies
and downloads the package, assesses it, and stages it on disk. It cannot install
the update. A separate root job reads the staged package; it does not fetch
updates from the network. It verifies the manifest, checks the staged bytes and
runs Gatekeeper assessment again before invoking the system installer.

The next poll uses the delay returned by BrewMDM, or the protocol fallback
when the poll fails. Applying has its own schedule. A staged update is not an
installation deadline or proof of a successful install. Even a matching
version on disk does not by itself prove that the installer finished.
After installation, the [status companion](gui-status-companion.md#companion-updates)
reopens when its current work allows it.

## A refusal is not an invitation to force an update

The apply job refuses older versions and updates below its persisted rollback
floor. If the installer fails, the job has a bounded attempt budget; it does
not retry indefinitely. The daemon reports the terminal outcome on a later
poll. An offline Mac cannot send that report.

If an update appears stuck, see [diagnostics](endpoint-diagnostics.md) for the
local refusal stage and cause. Report the refusal rather than changing trust
settings or installing over another build variant.
