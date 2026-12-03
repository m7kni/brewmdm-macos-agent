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
   deployments need no profile.
5. If the instance serves the agent API on a separate device origin, stage
   [pre-authorised enrolment](#pre-authorised-enrolment) before installing.

## Deploy the package

In the existing device-management service, add the verified `.pkg` artifact as
a macOS package deployment. Scope it to the intended Mac group, then install it
once. Do not wrap the installer in a shell script and do not add a profile as a
second deployment. The package owns its launchd services and its service account.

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

On a shared console and agent origin, you can use interactive claim approval.
After installation, have an authorised owner approve the request in the control
plane. A separate device origin requires pre-authorised enrolment instead.

### Pre-authorised enrolment

Generate a fresh, single-use authorisation for the intended Mac in the control
plane. Before sending the package, have the deployment tool perform two steps
as root:

1. Deliver the [enrolment configuration](enrollment-transport.md) at
   `/private/etc/brewmdm/enrollment.v1.json`. Set `origin` to the signed
   bootstrap's device origin. Include the `instanceId` and `authorizationId`
   from that authorisation. These identify the authorisation; do not put the
   capability in this configuration.
2. Create a real directory at `/private/var/db/brewmdm-bootstrap` with owner
   and group `root:wheel` and mode `0700`. Write the capability through the
   tool's protected file delivery to a new regular, single-link file in that
   directory, `root:wheel` with mode `0600`. Publish it atomically at
   `/private/var/db/brewmdm-bootstrap/pre-authorisation.v1`. Its entire contents
   must be the 43 ASCII characters of the unpadded base64url capability, with
   no newline. Do not use a symbolic link.

Keep the capability out of profiles, package scripts, command arguments,
custom attributes and logs. The installer moves accepted material into its own
custody and retires the staged file. The daemon removes the handed-off file
once the enrolment protocol has durable custody. Missing or unsafe staging
does not fail the package install; verify enrolment separately with `brewmdm
status`. If an interrupted installation lost the handoff, issue a new
single-use authorisation rather than reusing the original capability. The
staging directory belongs to the deployment tool, not the package.

## Removal and replacement

Use the installed uninstaller when an agent must be removed:

```sh
sudo "/Library/Application Support/BrewMDM/brewmdm-uninstall"
```

Do not delete the agent's launchd files, service account, application bundles,
or state directories by hand. After removal, verify that the old receipt is
absent before applying a different variant or starting a fresh enrolment.
