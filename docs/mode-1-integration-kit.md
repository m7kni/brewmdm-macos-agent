---
kind: guide
reader: operator
---

# Mode 1 integration kit

Mode 1 installs the BrewMDM macOS agent through an organisation's existing device
management service. A Mac can have one device-management enrolment, so the
existing service remains responsible for delivering the package while BrewMDM
operates as its own signed agent.

## Kit contents

The kit contains a signed, notarised distribution package. Use the package
artifact and its SHA-256 sidecar from the approved restricted package-build run.
The artifact name has this shape:

```
BrewMDM-<version>-<variant>.pkg
```

`<variant>` is `test` for a lab build or `production` for a production build.
Do not substitute one variant for the other. Their package receipt identifiers,
code identifiers, and endpoint-update trust roots are intentionally different.

## Homebrew and privacy prerequisites

The current installer requires an existing Homebrew prefix at `/opt/homebrew`
on macOS 27 or later. It refuses to install when that prefix or its `brew`
executable is missing or is a symbolic link.

Formula operations run through the containment coordinator as the `brewmdm`
service account. Formula installation and formula removal both completed on a
lab Mac with no BrewMDM PPPC payload, no TCC prompt or denial, and no matching
TCC database row.

Cask installation is refused. For casks, the containment coordinator runs only
an uninstall or a policy-admitted upgrade of an already installed, outdated
cask. A privacy profile cannot enable cask installation.

The exact-daemon profile documented in
[Daemon privacy grants](daemon-privacy-grants.md) applies only to cask
upgrades. Without it, Homebrew can fall back to removing and reinstalling the
app, which loses settings such as its Dock position and login items. Deploy
only the profile that matches the package variant. Do not create or deploy a
broader grant.

## Before deployment

1. Keep the package and its `.sha256` sidecar together. Verify the sidecar's
   digest before uploading the package to the device-management service.
2. Confirm the package is a Developer ID package and that Gatekeeper accepts it:

    ```sh
    shasum -a 256 -c BrewMDM-<version>-<variant>.pkg.sha256
    spctl --assess --type install --verbose=4 BrewMDM-<version>-<variant>.pkg
    ```

3. For a test package, use only a disposable lab group. A test package has
   prefix `uk.brewmdm`; a production package has prefix `app.brewmdm`.
4. If the Mac will receive cask upgrades, deploy the matching exact-daemon PPPC
   profile from [Daemon privacy grants](daemon-privacy-grants.md). Formula-only
   deployments need no profile. An app also has to belong to the managed Homebrew
   account: see [which app casks can be upgraded](daemon-privacy-grants.md#which-app-casks-can-be-upgraded).
5. Deliver the [enrolment configuration](enrollment-transport.md#browser-approval-origin)
   before installation. For unattended setup, choose [managed enrolment](#managed-enrolment).

## Deploy the package

In the existing device-management service, add the verified `.pkg` artifact as
a macOS package deployment. Scope it to the intended Mac group, then install it
once. Do not wrap the installer in a shell script. The package owns its launchd
services and its service account.

Package installation is idempotent only for the same variant. The package
refuses a cross-variant install so that a test package cannot replace a
production installation, or the reverse. If a Mac has the other variant,
uninstall it through the supported product uninstaller, install the replacement
variant, then complete a fresh enrolment.

## Verify installation

Run these commands on the Mac after the device-management service reports the
package install complete. Select the matching prefix and variant first:

```sh
prefix=uk.brewmdm       # app.brewmdm for production
variant=test            # production for production

sudo pkgutil --pkg-info "$prefix.agent.$variant"
sudo launchctl print "system/$prefix.daemon"
brewmdm status
brewmdm doctor
```

The receipt must name the selected package identifier. The daemon must be
running, `brewmdm status` must report the current enrolment state, and every
`brewmdm doctor` check must pass after enrolment is complete. A fresh
installation cannot pass enrolment-dependent checks before that step. Doctor reports the last
successful check-in with its age, and a `NOTE control-plane-reachability: not tested` line: it never
probes the control plane, so a recorded check-in is not proof the Mac is reachable now. `brewmdm doctor --json`
prints the same results as JSON. Preserve the package digest, receipt version,
and these command results with the deployment record.

To verify idempotence, send the same package a second time after the first
verification. Allow the daemon's asynchronous startup to settle, then repeat the
receipt, daemon, status, and doctor readback. A second
successful install is not proof of a different package or variant; it only
proves that the same package can be applied again.

## Enrolment

Interactive approval is the default. An Owner approves the request in the console.
If the device API uses a separate origin, set `approvalOrigin` to the console
origin so the Mac can validate the approval link, including on fallback.

### Managed enrolment

An Owner issues an enrolment token in the console for the intended device
variant, group and placement. Choose a short expiry and a use limit matching
the rollout. A token for one Mac has a limit of one and lasts up to a day. It
is delivered and used the same way as a token for many. Scope delivery to those
Macs only. The token allows a device to request enrolment, not to sign in
without device proof.

A token claim carries the Mac's serial number and hardware UUID when both are
available and valid; otherwise it carries neither. The server uses them to
refuse a token that it sent to a different Mac. They are reported by the agent
and do not prove the hardware.

Before upgrading the agent, update every server to support token claim
initiation v3, enrolment commitment v2 and completion receipt v2. An
incompatible server cannot complete token enrolment, so the daemon falls back
to interactive approval. See [enrolment transport](enrollment-transport.md)
for the binding and replay checks.

Configure each new Mac with a managed preference alone or with a configuration
file. A Mac that has the file uses the file.

#### Managed preference only

Deliver no configuration file. Use a device-scoped managed preferences payload
to force the `ManagedEnrollment` dictionary in `uk.brewmdm.daemon` for test or
`app.brewmdm.daemon` for production. Every entry is a string.

| Entry | Required | Value |
| --- | --- | --- |
| `origin` | Yes | The API origin. |
| `approvalOrigin` | No | The console origin, when it differs from the API origin. |
| `token` | No | The Owner-issued enrolment token. |

The daemon refuses a forced dictionary with any other entry, a value that is
not a string or an `origin` that is not a bare HTTPS origin, and
`brewmdm status` then reports `enrollment blocked`. Ordinary defaults are
ignored. The Mac proposes its computer name followed by its serial number as
the device name, and proposes no placement. Without `token`, or with a token
the server refuses, the Mac starts an interactive claim.

The profile and the package can arrive in either order. Until the Mac has the
profile, `brewmdm status` reports `enrollment not configured` and the daemon
reads the preference again every 30 seconds. An enrolled Mac keeps using the
origin it enrolled with after you remove the profile.

Managed preferences may be readable locally. Use protected file delivery
instead if that is not acceptable. An agent that cannot read its configuration
from a managed preference reports `enrollment blocked` when the file is
missing, so update the agent before you rely on a profile alone.

#### Configuration file

Deliver `/private/etc/brewmdm/enrollment.v1.json` as a regular
`root:wheel` file with mode `0644`. Use a unique device name, the actual API
and browser origins and exactly the placement on the authorisation (or `null`
for no placement). This file is not secret. Never put the token in it. A file
that exists but is invalid blocks enrolment: the daemon does not fall back to
the managed preference.

```json
{
  "origin": "https://device.example.com",
  "approvalOrigin": "https://console.example.com",
  "proposedDeviceName": "Workshop Mac 01",
  "proposedPlacement": "Workshop",
  "enrollmentTokenSource": "profile"
}
```

Choose one source before installing.

- `profile`: force the `ManagedEnrollment` dictionary described under
  [Managed preference only](#managed-preference-only), with `origin` matching
  the file's API origin and `token` containing the Owner-issued value. The
  file supplies the device name, the placement and the browser origin.
- `file`: stage the token as a [protected token file](#protected-token-file).
  The daemon removes the file when the server accepts the Mac's proof or
  refuses the token. If the Mac is enrolled another way, the file goes while
  the configuration still names `file`; after a change to `profile`, or with no
  configuration, it stays. The daemon also removes the file when the
  configuration stops naming a token source, or when a profile token replaces
  the unanswered claim made with that file.

The daemon tries a claim, proof or completion up to five times when it gets no
clear answer, with growing waits. On missing or refused material, or when those
attempts fail, it starts an interactive claim. A token that the server refused,
or whose proof it accepted, is not offered again by the same process. A token
that got no clear answer stays in place and is offered again with the next claim
or after a restart, so an outage between the claim and the proof does not lose
it. Each time the daemon replaces an interactive claim it reads the
configuration again, so a token or a source that arrives during the wait is
used without a restart. A file without `enrollmentTokenSource` takes no token
from the profile. When the local file leaves a profile's token unused, the
daemon logs `enrollment-profile-token-unused`. The Mac still signs its own proofs. Check `brewmdm status` and confirm the device's group and placement
in the console. Remove the token profile through the management service after
setup or fallback: a profile left installed can be read again after restart
if the Mac is still unbound. Revoke the token when the rollout ends. Never
put tokens in scripts, arguments, logs, custom attributes or support records.

#### Protected token file

With `enrollmentTokenSource` set to `file`, have the deployment tool stage the
token as root before it installs the package:

1. Create a real directory at `/private/var/db/brewmdm-bootstrap` with owner
   and group `root:wheel` and mode `0700`.
2. Write the token through the tool's protected file delivery to a new regular,
   single-link file in that directory, `root:wheel` with mode `0600`. Publish
   it atomically at `/private/var/db/brewmdm-bootstrap/pre-authorisation.v1`.
   Its entire contents must be the 43 ASCII characters of the token, with no
   newline. Do not use a symbolic link.

The installer moves an accepted file into its own custody and retires the
staged file. A new token replaces one from an earlier install that is still
in custody. The exception is a token whose claim the daemon is completing at
that moment: the installer then leaves the new file staged for the next
install. The installer logs which of these happened, never the token.
Missing or unsafe staging does not fail the package install; verify
enrolment separately with `brewmdm status`. If an interrupted installation
lost the file, stage the token again while it has uses left and has not
expired, or issue a new one. The staging directory belongs to the deployment
tool, not the package.

## Removal and replacement

Use the installed uninstaller when an agent must be removed:

```sh
sudo "/Library/Application Support/BrewMDM/brewmdm-uninstall"
```

Do not delete the agent's launchd files, service account, application bundles,
or state directories by hand. After removal, verify that the old receipt is
absent before applying a different variant or starting a fresh enrolment.
