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

Formula installation and formula removal both completed on a lab Mac with no
BrewMDM PPPC payload, no TCC prompt or denial, and no matching TCC database row.
Cask installation and upgrades use the exact-daemon profile documented in
[Daemon privacy grants](daemon-privacy-grants.md). Deploy only the profile that
matches the package variant. Do not create or deploy a broader grant.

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
4. For a cask package or cask upgrade, deploy the matching exact-daemon PPPC
   profile from [Daemon privacy grants](daemon-privacy-grants.md). Formula-only
   deployments need no profile.

## Deploy the package

In the existing device-management service, add the verified `.pkg` artifact as
a macOS package deployment. Scope it to the intended Mac group, then install it
once. Do not wrap the installer in a shell script and do not add a profile as a
second deployment. The package owns its launchd services and its service account.

Package installation is idempotent only for the same variant. The package
refuses a cross-variant install so that a test package cannot replace a
production installation, or the reverse. If a Mac has the other variant,
uninstall it through the supported product uninstaller, install the replacement
variant, then complete a fresh interactive enrolment.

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
`brewmdm doctor` check must pass after interactive enrolment is complete. A fresh
installation cannot pass enrolment-dependent checks before that step. Preserve the package digest, receipt version,
and these command results with the deployment record.

To verify idempotence, send the same package a second time after the first
verification. Allow the daemon's asynchronous startup to settle, then repeat the
receipt, daemon, status, and doctor readback. A second
successful install is not proof of a different package or variant; it only
proves that the same package can be applied again.

## Enrolment

The package does not carry an unattended or pre-authorised enrolment path.
A pre-authorisation file staged on the device is ignored.
After installation, use the normal interactive BrewMDM enrolment flow and have
an authorised owner approve the request in the control plane. Unattended
enrolment through package deployment waits on BMC-0117, which is under a security
BLOCK. Do not put an enrolment
credential, approval code, or private key in a device-management profile,
package script, custom attribute, or command.

## Removal and replacement

Use the installed uninstaller when an agent must be removed:

```sh
sudo "/Library/Application Support/BrewMDM/brewmdm-uninstall"
```

Do not delete the agent's launchd files, service account, application bundles,
or state directories by hand. After removal, verify that the old receipt is
absent before applying a different variant or starting a fresh enrolment.
