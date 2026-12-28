---
kind: guide
reader: operator
---

# Daemon privacy grants

The daemon gathers two optional device facts about its own privacy access. The
facts describe only the signed daemon that collected them. They do not describe
the CLI, status companion, installer, or another process on the Mac.

The daemon reports `fullDiskAccess` as `granted` only after opening the fixed
system TCC database read-only and reading one byte. A failed open or read is
`undetermined`. The App Management fact is currently `undetermined`, because
the daemon has no non-mutating probe that can decide it. An absent privacy
object means that an older agent did not run these probes.

## Profile artifacts

The package contains two device-scoped configuration profiles in
[`Packaging/PPPC`](https://github.com/m7kni/brewmdm-macos-agent/tree/main/Packaging/PPPC):

- `BrewMDM-Daemon-Privacy-production.mobileconfig` applies only to
  `app.brewmdm.daemon` signed by Team ID `YU65KTP3N8`.
- `BrewMDM-Daemon-Privacy-test.mobileconfig` applies only to
  `uk.brewmdm.daemon` signed by Team ID `YU65KTP3N8`.

Each profile grants the daemon Full Disk Access (`SystemPolicyAllFiles`) and App
Management (`SystemPolicyAppBundles`). It uses a static code requirement that
pins both the bundle identifier and Team ID. The profile does not target the
CLI or status companion, and it does not include any other privacy service.

Deploy the profile that matches the installed package variant through the
existing device-management service as a system configuration profile. Keep the
profile and package deployment records together. Do not use the test profile
with a production package or the production profile with a test package.

## Which app casks can be upgraded

Homebrew upgrades an app cask by emptying the installed app bundle and filling the same folder
again. It runs as the managed Homebrew account, `brewmdm`, without `sudo`. A cask upgrade that
replaces an app therefore needs this on the Mac first:

- **Ownership.** The `brewmdm` account owns the app bundle and everything in it. The account does not
  need write access to `/Applications`.
- **The privacy profile.** The profile above is installed and matches the package variant. App
  upgrades are tested only with it. It grants App Management but does not change who owns a file, so
  it cannot replace the first condition.

| Installed app | Upgrade |
| --- | --- |
| The `brewmdm` account owns the whole bundle | Allowed |
| An administrator or root owns the bundle | Refused before Homebrew starts |
| The bundle contains a folder of another owner that the account cannot empty | Refused before Homebrew starts |

An app that an administrator installed, by hand or with Homebrew under their own account, is normally
in the second row. BrewMDM cannot upgrade it. The refusal leaves the app as it was, and applies whether
or not the operation includes self-updating casks. Casks that install only command-line tools have no
app bundle, so this section does not apply to them.

The refusal is reported as `prediction-unavailable-or-ambiguous`, which has other causes too. To
confirm this one, read the log on the Mac:

```sh
sudo /usr/bin/log show --last 1h --predicate 'subsystem == "app.brewmdm" AND eventMessage BEGINSWITH "cask-upgrade-refused"'
```

The entry names the cask, the app, the folder that blocks the upgrade (`.` is the bundle itself) and
the numeric ID of its owner.

For an app that BrewMDM refuses, use the app's own updater or deploy the vendor's package through the
device-management service. BrewMDM never changes the owner of an app, and it does not install casks.

!!! warning "Changing the owner"
    An administrator can give the bundle to the `brewmdm` account. Upgrades of a bundle that the
    account owns are tested, but the effect of the change on the app's own updater is not. Any process
    that runs as `brewmdm` can then change that app.

## Profile inventory

A root endpoint-apply job runs the fixed `/usr/bin/profiles -C -o stdout-xml`
command before applying an update. It has an empty environment, a 15-second
deadline, concurrent stdout and stderr drains, and an 8 MiB stdout limit. The
job retains only identifier, UUID, optional display name, optional organization,
optional install date, and device or user scope. It writes that reduced snapshot
atomically to `/Library/Application Support/BrewMDM/configuration-profiles.v1.json`
as `root:brewmdm` mode `0440`.

The daemon only reads a regular, no-follow, root-owned fresh snapshot from that
fixed directory. A missing, invalid, unsafe, or older-than-15-minute snapshot
is absent from the device-facts report. Profile content, payloads, signing
material, and raw command output never enter the report.
