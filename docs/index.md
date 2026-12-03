# BrewMDM macOS agent

BrewMDM runs a native agent on Apple Silicon Macs. The agent collects Homebrew
inventory, checks signed policy and reports results to the BrewMDM service.
Its local tools let you read the state of this Mac, not administer the fleet.

## Set up or diagnose a Mac

- [Set up the macOS agent](setup.md) covers the supported Mac, the Homebrew
  prerequisite and what to expect after the package installs.
- [Network requirements](network-requirements.md) lists outbound destinations
  and explains how the agent and Homebrew handle proxies.
- [Diagnose the macOS agent](endpoint-diagnostics.md) helps distinguish
  approval, check-in, policy and update problems. It shows how to share a
  bounded support bundle instead of raw logs.
- [Command Line Tools](command-line-tools.md) explains what the agent detects
  and why detecting the tools is not the same as installing or reporting them.

## Understand the boundaries

- [Architecture](architecture.md) explains why the daemon, containment
  executor and privileged jobs have different authority.
- [Device identity](device-identity.md) and [enrolment transport](enrollment-transport.md)
  describe key custody and how the agent establishes its identity.
- [Inventory reporting](reporting-transport.md) explains what makes an inventory
  submission complete.
- [Status companion](gui-status-companion.md) explains local status and the
  limited self-service requests the app can hand to the daemon.
- [Endpoint updates](endpoint-update.md) explains why downloading an update
  does not mean it has been installed.

These pages describe what the source implements. A source check or package
check does not establish that a package has been distributed, installed or
verified on a particular Mac.
