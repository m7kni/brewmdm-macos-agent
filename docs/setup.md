---
kind: guide
reader: operator
---

# Set up the macOS agent

## Before installation

- Use an Apple silicon Mac running macOS 27 or later. The package installs to
  the system volume and requires administrator privileges. The installer does
  not support Intel Macs: BrewMDM expects the native `/opt/homebrew` prefix,
  not the Intel `/usr/local` prefix.
- Install native Homebrew first. The installer checks for a real `/opt/homebrew`
  directory and a regular `brew` file at `/opt/homebrew/bin/brew`, not symbolic
  links. If Homebrew is absent, [install it first](#install-homebrew-first),
  or use the separate [MDM preparation package](#prepare-a-fresh-mac-through-mdm).
  The ordinary agent package never installs Homebrew.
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

For an administrator-led install, use an eligible existing account for Homebrew.
The ordinary BrewMDM installer then checks the prefix and migrates its ownership
to `brewmdm` where admitted. Do not create a stand-in account or change ownership
by hand. To start with a `brewmdm`-owned prefix instead, use the MDM preparation
sequence below.

If the agent package refused because Homebrew was missing, submit it again only
once Homebrew is usable. The package preflight checks the shape of the prefix
without running `brew`. Passing it does not prove that `brew` runs or that the
service account can write to the prefix. An MDM acknowledgement or app inventory
entry proves neither. BrewMDM does not automatically order or retry agent delivery
after Homebrew. Plan access to the approved package host separately; the agent
installer does not fetch Homebrew or Command Line Tools. See [Homebrew for Mac Admins](https://docs.brew.sh/Homebrew-for-Mac-Admins)
for when developer tools are needed for management jobs.

## Prepare a fresh Mac through MDM

This is an opt-in sequence for Apple silicon Macs without Homebrew. Don't assign
it to Macs with an existing prefix, including a partial installation or link.
The Owner approves each package and its digest. Do not queue all three packages
at once: an MDM acknowledgement only tells you the Mac received the command.

1. Deliver the signed `BrewMDM-Homebrew-Preparation-<version>-<variant>.pkg`
   from the matching agent release. This is a distribution installer for the
   system volume. For declarative package installation, deliver the outer package.
   This separate package creates or checks the
   fixed `brewmdm` service account and writes Homebrew's `HOMEBREW_PKG_USER`
   preference to `/private/var/tmp/.homebrew_pkg_user.plist`. The preference is
   root:wheel, mode `0600`, with no ACL. No agent or Homebrew is installed,
   no enrolment starts and no network request is made by the script. Check
   the preparation receipt and the local preference before queuing Homebrew;
   this package has no app for MDM app inventory to verify.
2. Deliver the unmodified [official signed Homebrew package](https://docs.brew.sh/Installation)
   through your MDM. Verify its installer signature and pin its SHA-256 in
   the delivery. The Mac must be able to reach the approved package host.
   Review the pinned vendor release's own network needs separately; the agent
   does not fetch the installer, bypass the digest, or install developer tools.
3. Check that `/opt/homebrew` is a real directory owned by `brewmdm`, that
   `/opt/homebrew/bin/brew` is a real executable file, and that the account can
   write the prefix (`sudo -u brewmdm -H /bin/test -w /opt/homebrew`). Verify
   Homebrew starts as that account before delivering the ordinary agent package.
   If the agent install was already attempted and refused, submit it again only
   after those checks pass. BrewMDM does not infer those checks from a receipt,
   app inventory or an MDM acknowledgement, or automatically order the packages.

If preparation fails, investigate the refusal and retry it while the prefix is
still absent. It can reuse the exact service account and never replaces a foreign
preference, touches the prefix or starts Homebrew. If the vendor package leaves a
partial prefix, stop and review the vendor failure rather than reinstalling over
it. After successful provisioning or if you cancel the rollout, remove the owner
preference if it still exists and is the file this package supplied. The
provisioned account is the Homebrew owner, not owned by the ordinary agent
receipt; uninstalling the agent does not remove that account.

## Install, then check enrolment

Installation and enrolment are separate. The package installs the services,
`BrewMDM.app` and the local status command. The daemon reads the separately
supplied enrolment configuration at `/private/etc/brewmdm/enrollment.v1.json`,
or from a managed preference when that file does not exist. See
[managed enrolment](mode-1-integration-kit.md#managed-enrolment) for both forms.
With neither and no enrolment binding, the app shows **Not configured**
and the daemon waits. An enrolled Mac can resume from its verified binding.
It needs outbound HTTPS to the configured BrewMDM API origin. See
[network requirements](network-requirements.md) for the outbound allowlist and
separate proxy guidance for the agent and Homebrew.

Open **BrewMDM** from Applications. If the app shows **Waiting for approval**,
share only the current code with your administrator through your organisation's
approved channel. Approval happens in the BrewMDM console, not in the app.
Use the code currently displayed rather than one saved from an earlier check.
A Mac that has an enrolment token can enrol without that interactive step.

Once the Mac shows as enrolled, use [local diagnostics](endpoint-diagnostics.md)
if it still does not check in or apply policy. An installer receipt alone does
not establish that the daemon is running or that the Mac is enrolled.

For administrators, [enrolment transport](enrollment-transport.md) explains the
configuration contract and why browser approval can use a different origin
from the agent API.
