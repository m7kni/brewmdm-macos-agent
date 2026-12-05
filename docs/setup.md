# Set up the macOS agent

## Before installation

- Use an Apple Silicon Mac running macOS 27 or later. The package installs to
  the system volume and requires administrator privileges.
- Install native Homebrew first. If it is missing, follow the [Homebrew prerequisite
  steps](#install-homebrew-first). The agent package does not bootstrap Homebrew.
- Use the signed BrewMDM package and enrolment configuration supplied by your
  organisation. The installer refuses to overwrite a different build variant.
  If installation is refused, ask the administrator to check which package
  belongs on this Mac.

## Install Homebrew first

On a fresh Mac, have an administrator approve a specific version of the [official signed
Homebrew macOS package](https://docs.brew.sh/Installation) and record its SHA-256. Verify the
package signature and the pinned digest before deploying it through your approved macOS package
workflow, or before an administrator opens it in macOS Installer. Homebrew's package and any
required Apple Command Line Tools are separate prerequisites. The BrewMDM package neither
fetches Homebrew nor installs developer tools. If developer tools are absent, choose a Homebrew
release that supports installation without them. Plan network access separately: package delivery
needs access to its host, and Homebrew package deployment does not make later Homebrew use offline.

Homebrew's `HOMEBREW_PKG_USER` setting requires an existing non-root account. A fresh Mac does
not yet have the `brewmdm` service account: the BrewMDM install lifecycle creates and checks it
only after the Homebrew preflight passes. Do not create a stand-in account or change prefix
ownership by hand. For an administrator-led setup, let the approved Homebrew install create the
native prefix under an eligible non-root user. The normal BrewMDM installer then checks and
migrates ownership to `brewmdm`; managed Homebrew operations still go through containment and
its policy checks.

Before sending or retrying the BrewMDM package, confirm that `/opt/homebrew` is a real directory
and `/opt/homebrew/bin/brew` is a regular file, neither a symbolic link. In MDM, acknowledgement
means the Mac accepted the install command. It does not prove the prefix is ready, and app bundle
inventory is not a prefix or ownership check. BrewMDM does not automatically order or retry the
agent install after Homebrew. If the prefix is incomplete, linked or managed by another system,
stop and have the administrator review it rather than overwriting it.

## Install, then check enrolment

Installation and enrolment are separate. The package installs the services,
`BrewMDM.app` and the local status command. The daemon reads the separately
supplied enrolment configuration at `/private/etc/brewmdm/enrollment.v1.json`.
It needs outbound HTTPS to the configured BrewMDM API origin. See
[network requirements](network-requirements.md) for the outbound allowlist and
separate proxy guidance for the agent and Homebrew.

Open **BrewMDM** from Applications. If the app shows **Waiting for approval**,
share only the current code with your administrator through your organisation's
approved channel. Approval happens in the BrewMDM console, not in the app.
Use the code currently displayed rather than one saved from an earlier check.
A Mac set up for preauthorised enrolment can enrol without that interactive
step.

Once the Mac shows as enrolled, use [local diagnostics](endpoint-diagnostics.md)
if it still does not check in or apply policy. An installer receipt alone does
not establish that the daemon is running or that the Mac is enrolled.

For administrators, [enrolment transport](enrollment-transport.md) explains the
configuration contract and why browser approval can use a different origin
from the agent API.
