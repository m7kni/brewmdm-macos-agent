# macOS agent notes

Topic notes moved out of `AGENTS.md` so they load only when relevant. `AGENTS.md` indexes each
section with the trigger for reading it.

## Package.resolved identity after a repin

**Check `Package.resolved`'s `identity` by eye after any repin, and never trust the local gate to catch
it.** SwiftPM derives package identity from the **mirror URL's last path component**, so resolving
against a revision-named mirror writes `protocol-<revision>` instead of `brewmdm-protocol`.
`Scripts/check-package-policy.sh` requires the canonical identity in the committed lockfile.

The **resolvers** accept it: `Scripts/protocol-pinned-revision.sh` is the one pin reader for both
private dependencies (`protocol` by default, `agent-core` as an optional second argument). It accepts
the canonical identity plus the anchored mirror-rewritten `<stem>-<40 hex>` forms, because a release
run resolves the root package against revision-named file mirrors *before* packaging runs.

It is structurally invisible from a local run: a local `swift build` re-resolves against
`.build/checkouts/brewmdm-protocol` and **rewrites the identity back to `brewmdm-protocol` on disk**
before any checker reads it, so `just check` passes against a file it silently repaired itself,
while CI's plain-checkout jobs (`Policy checks`, `installer`) read the committed bytes. Diff `Package.resolved`
against `git show HEAD:Package.resolved`, or run the checker against the committed version.

## Linux-neutral Swift source boundary

The Linux-neutral Swift source boundary lives in agent-core (its `Scripts/linux-neutral-targets.txt`), not in this repository; the CI job runs agent-core's own script and list.

## Lab Macs, releases and verification

- The ADE-enrolled Mac is the owner's own machine: only non-risky deliveries that can be
  withdrawn, and only with task-local authority. The lab VMs are `macos27` (latest macOS) and `macos-dev` (latest developer beta), VMPal VMs on that Mac; the earlier lab hosts and `macos26` no longer exist. Because
  `log show --start` parses its argument in the host's local time, a UTC stamp can return zero lines
  with exit 0: use `/usr/bin/log show --last 10m`.
- A `SecurityAgent` admin prompt holds Secure Input, so synthetic keystrokes (paste included) are
  dropped; `sudo profiles install` no longer exists. A configuration profile therefore only goes onto
  a Mac by System Settings plus one human keystroke. An enrolment profile's SCEP challenge is valid
  for 15 minutes: mint it with the human already waiting.
- Restart the daemon before measuring convergence or any runtime surface: a daemon that failed closed
  at startup keeps polling and never starts its surfaces. Measure again after several minutes;
  inventory publication is change-triggered, so an empty table soon after an assignment means "not
  yet". A fleet with no Brewfile has no effective policy (`policy/effective` 404s) and the daemon never
  submits inventory, so every package surface is legitimately empty. Sequence daemon-dependent proofs
  after enrolment is proven. A daemon restart itself publishes inventory, so record baseline
  observation ids before restarting.
- A unix socket file proves nothing about a listener; `sudo lsof -U` does. Take a checked path from
  the source constant, not a previous report.
- The uninstaller is convergent but reports failure on runs that do work: `service-account-removal`
  `readbackFailed` (exit 70) is an impatient verification, so run it again. `endpoint-log-status-removal`
  `metadata` is the permanent wedge in packages built before `e233946`; recover with
  `sudo "/Library/Application Support/BrewMDM/brewmdm-install-lifecycle" install`. Read the stage,
  never just the exit code. APFS `st_dev` is not reboot-stable (the root inode is): identity checks on
  an installed prefix need `ATTR_VOL_UUID`. A reinstall creates a second active endpoint row.
- Release: `release-package.yml` is `workflow_dispatch` gated on the actor and declares eight required
  inputs (`version`, `minimum_agent_version`, `maximum_agent_version`, `minimum_macos_version`,
  `maximum_macos_version`, `channel`, `rollback_floor`, `build_variant`); an empty dispatch returns
  422 and creates no run. Seven are derivable from `docs/endpoint-update-release.md` (a bare `X.Y.Z`
  floor sorts above every prerelease build of that version); `rollback_floor` is operator-owned and
  every dispatched value is appended to that doc's ledger. While this repository is private, both jobs
  run on the owner's Macs, label `brewmdm-signing`, in the `release-signing` environment; the Mac is
  already on the tailnet, so the job must not join it or touch its DNS, routes or hosts file. From
  2026-12-21 to 2026-12-22 they ran on a GitHub-hosted `xcode-27` Mac, and they go back to one when
  the repository becomes public: revert that change, and set `runner_environment` on the four OpenBao
  roles to `github-hosted` with it. The job refuses a compiler other than CI's: move the pinned
  version when the CI Macs move. A `curl (7)` to the secret store from a release job is the Mac's own
  tailnet connection until proven otherwise. The OpenBao JWT mount is `gha/`, not `jwt/`; the roles
  bind `workflow_ref` to `release-package.yml@refs/heads/main`. A release makes eleven baseline calls
  to Apple's timestamp server and signs only after the full repository gate, so read the actual error
  before blaming the code. `Permission denied (publickey)` on a private-dependency checkout is an
  orphaned deploy key: read `gh api repos/m7kni/<repo>/keys` on the target, not the consumer.
- Signing host (a hosted runner is a logged-in session and does not need this): a job-user runner is
  started by a root LaunchDaemon, so its jobs are in the system security session. There the keychain
  search list comes from the system domain (`list-keychains -d user` changes nothing that is read),
  and `find-identity` evaluates in process over that list (`SecIdentitySearchCreateWithPolicy`,
  `SecurityTool/macOS/identity_find.m`, Security-61901.80.25), so the G2 intermediate a job imports
  into its own keychain is not in the list it searches and `find-identity -v` says 0 valid identities.
  The system `trustd` is not claimed to be involved. The host needs the public G2 intermediate in
  `/Library/Keychains/System.keychain`, as the earlier signing hosts had: `sudo security import
  Packaging/apple-developer-id-g2-ca.pem -k /Library/Keychains/System.keychain` (no trust setting;
  undo with `sudo security delete-certificate -Z <its SHA-1> /Library/Keychains/System.keychain`).
  `Scripts/signing-trust.sh preflight` refuses a host without it before OpenBao is read, and `report`
  prints the cause after an import. A throwaway VM whose runner starts in a logged-in session does not
  need it.
- Tests: a double more permissive than its production counterpart passes by construction, and a
  fixture assembled from the fields your code reads never represents a third party's real response.
  Byte equality of two fixtures is not agreement between decoders. Count occurrences with `-o`/`-io`,
  never `-c`, which counts lines.

## Old package uninstaller

Packages built before the BMA-0056 fix (`06d00f4`) carry an uninstaller that can `exit 70` after
restoring Homebrew ownership but before clearing state, leaving the next install a silent no-op.
Reset such packages by hand.
