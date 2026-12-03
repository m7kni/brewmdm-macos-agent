# Set up the macOS agent

## Before installation

- Use an Apple Silicon Mac running macOS 27 or later. The package installs to
  the system volume and requires administrator privileges.
- Install native Homebrew first. The installer checks for a real `/opt/homebrew`
  directory and a regular `brew` file at `/opt/homebrew/bin/brew`, not symbolic
  links. The agent package does not bootstrap Homebrew.
- Use the signed BrewMDM package and enrolment configuration supplied by your
  organisation. The installer refuses to overwrite a different build variant.
  If installation is refused, ask the administrator to check which package
  belongs on this Mac.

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
