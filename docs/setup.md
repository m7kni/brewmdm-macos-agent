# Set up the macOS agent

## Before installation

- Use an Apple Silicon Mac running macOS 27 or later. The package installs to
  the system volume and requires administrator privileges.
- Install native Homebrew first. The installer checks for a real `/opt/homebrew`
  directory and a regular `brew` file at `/opt/homebrew/bin/brew`, not symbolic
  links. If Homebrew is absent, [install it first](#install-homebrew-first).
  The agent package does not bootstrap Homebrew.
- Use the signed BrewMDM package and enrolment configuration supplied by your
  organisation. The installer refuses to overwrite a different build variant.
  If installation is refused, ask the administrator to check which package
  belongs on this Mac.

## Install Homebrew first

On a fresh Mac, have your administrator approve a specific release of the
[official Homebrew macOS package](https://docs.brew.sh/Installation). Verify its
signature and pinned SHA-256 before installing it separately from BrewMDM. If
`/opt/homebrew` already exists but is incomplete, linked or managed by another
system, ask your administrator to review it rather than installing over it.

Homebrew's `HOMEBREW_PKG_USER` preference selects an existing non-root account.
Do not set it to `brewmdm` on a fresh Mac: the ordinary BrewMDM install creates
and checks that service account only after the prefix preflight passes. For an
administrator-led install, use an eligible existing account for Homebrew. The
ordinary BrewMDM installer then checks the prefix and migrates its ownership to
`brewmdm` where admitted. Do not create a stand-in account or change prefix
ownership by hand.

Confirm that Homebrew is usable before installing BrewMDM. An MDM acknowledgement
or app inventory entry does not establish Homebrew prefix readiness, and BrewMDM
does not automatically order or retry agent delivery after Homebrew. Plan access
to the approved package host separately; the agent installer does not fetch
Homebrew or Command Line Tools. See [Homebrew for Mac Admins](https://docs.brew.sh/Homebrew-for-Mac-Admins)
for when developer tools are needed for management jobs.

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
