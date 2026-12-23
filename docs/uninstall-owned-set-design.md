# Uninstall owned set

## Status and boundary

This is the design for
[macOS-agent issue 110](https://github.com/m7kni/brewmdm-macos-agent/issues/110)
(legacy id BMA-0085): the uninstall list and the files the package and the
agent create can diverge. It was written against `main` at `027a886` and
changes no code. A build lane implements it in the slices at the end.

The issue names the residual from the endpoint custody relocation design
(revision 4.2). That design never landed, and its working packet is not in this
repository, so this note reads "the three endpoint payload files" as the three
endpoint state sets the uninstaller already lists by name: the endpoint-update
apply set under `/private/var/db/brewmdm-installer`, the apply-failure record
set and the endpoint-log stream record set under the service home. The audit
below does not stop at those three: a check that only reconciles them would
pass while the rest of the owned set still drifts.

Privilege boundary, unchanged by this design:

- Removal stays in the two places that already hold it: the fixed shell
  uninstaller [`Installer/brewmdm-uninstall`](../Installer/brewmdm-uninstall),
  which an administrator runs as root, and the existing root install lifecycle
  executable it calls
  ([`BrewMDMInstallLifecycle`](../Sources/BrewMDMDaemon/BrewMDMInstallLifecycle.swift)).
- The root helper signs and does nothing else. It gains no removal, no command
  and no new caller. No launchd job, Mach service or XPC endpoint is added.
- The uninstaller never touches device-management enrolment, configuration
  profiles or enrolment inputs supplied by the administrator (see
  [Never removed](#never-removed)). The one administrator file it removes is the
  trust pin, `/private/etc/brewmdm/policy-trust.v1.json`.

Once the manifest in [Keeping the lists in sync](#keeping-the-lists-in-sync)
exists, it is the one home of the owned set. The tables here are the audit
baseline at `027a886` and the target the first implementation must reach; they
are not maintained after that.

## Who removes what

Uninstall has three removers, in this order:

1. **The shell uninstaller, before the lifecycle.** It boots out the five
   system jobs and the console user's agent, waits for the script job and the
   daemon process to exit, and refuses to continue on any unexpected launchd or
   `pgrep` status. It also refuses to start from a script that the script job runs.
2. **The lifecycle `uninstall` command.** Under the install-state lock it
   plans the Homebrew ownership restore, replaces the PATH launcher with the
   forwarding tombstone and removes the shim activation and runtime directory,
   restores and reads back ownership, removes the endpoint-log status record
   set, removes the service account (and with it the whole service home) when
   the installer created it, removes the one tagged device identity key, and
   removes the install-state record last.
3. **The shell uninstaller, after the lifecycle succeeds.** It removes fixed
   literal paths one at a time and proves each absent (`exit 74` otherwise).

A file belongs to exactly one remover. The service home is removed as one unit
by the lifecycle; the shell's explicit service-home rows exist for the case
where the account is not removed (see [Residuals](#residuals)).

## Baseline: the current uninstall list

Every path the shell removes today. `<p>` is the substituted product
identifier prefix (`uk.brewmdm` test, `app.brewmdm` production).

| Path | Kind |
| --- | --- |
| `/Library/LaunchDaemons/<p>.{root-helper,daemon,containment,apply}.plist` | four files |
| `/Library/LaunchAgents/<p>.user-agent.plist` | file |
| `/Library/PrivilegedHelperTools/<p>.root-helper` | file |
| `/Library/Application Support/BrewMDM/BrewMDMDaemon.app` | bundle |
| `/Library/Application Support/BrewMDM/BrewMDMContainment.app` | bundle |
| `/Applications/BrewMDM.app` | bundle |
| `/Library/Application Support/BrewMDM/brewmdm-user-agent` | file |
| `/Library/Application Support/BrewMDM/brewmdm-install-lifecycle` | file |
| `/usr/local/bin/brewmdm` | file |
| `/Library/Application Support/BrewMDM/brewmdm-endpoint-apply` | file |
| `/private/var/db/brewmdm-installer/endpoint-update-apply-v1.pkg` | file |
| `/private/var/db/brewmdm-installer/.endpoint-update-apply-v1.lock` | file |
| `/private/var/db/brewmdm-installer/endpoint-update-apply-attempts-v1.json` | file |
| `/private/var/db/brewmdm-installer/.endpoint-update-apply-attempts-v1.json.tmp` | file |
| `/private/var/db/brewmdm/endpoint-update-apply-failure-v1.json` | file |
| `/private/var/db/brewmdm/.endpoint-update-apply-failure-v1.lock` | file |
| `/private/var/db/brewmdm/.endpoint-update-apply-failure-v1.json.tmp` | file |
| `/private/var/db/brewmdm/endpoint-log-stream.v1.json` | file |
| `/private/var/db/brewmdm/.endpoint-log-stream.v1.json.lock` | file |
| `/private/var/db/brewmdm/.endpoint-log-stream.v1.json.tmp` | file |
| `/Library/Application Support/BrewMDM/brewmdm-uninstall` | file, last |

The same list is written out by hand two more times:
[`Installer/test-brewmdm-uninstall.sh`](../Installer/test-brewmdm-uninstall.sh)
builds its fake install and its "nothing owned remains" set from it, and
[`Packaging/test-package-skeleton.sh`](../Packaging/test-package-skeleton.sh)
greps the uninstaller for each line. None of the three is derived from the
producers, so a name that none of them lists is invisible to all of them.

## Baseline: what the package and the agent create

Removed-by values: **shell**, **lifecycle**, **home** (removed with the service
home when the installer created the account), **kept** (deliberately left),
**none** (left by accident: a gap).

### Package payload

Staged by [`Packaging/stage-package-root.sh`](../Packaging/stage-package-root.sh).

| Path | Removed by |
| --- | --- |
| launchd plists, root helper, the three bundles, user agent, lifecycle, endpoint apply, CLI, uninstaller | shell |
| `/Library/Application Support/BrewMDM/brewmdm-command-observer` | **none (G4)** |
| `/Library/Application Support/BrewMDM/brew-command-launcher` | **none (G4)** |
| `/Library/Application Support/BrewMDM/brew-command-tombstone` | **none (G4)** |
| package receipt `<p>.agent.<variant>` in the receipts database | **none (G6)** |

### Created by `preinstall` and the lifecycle

| Path | Removed by |
| --- | --- |
| `/private/var/db/brewmdm-installer/` (root, 0700) | kept (directory) |
| `/private/var/db/brewmdm-installer/install-state.v1` | lifecycle |
| `/private/var/db/brewmdm-installer/.install-state.v1.lock` | **none (G3)** |
| `/private/var/db/brewmdm-installer/.install-state.v1.tmp` | **none (G3)** |
| service account user and group records | lifecycle, when created |
| `/private/var/db/brewmdm/` service home and everything in it | lifecycle (home), when created |
| System keychain key tagged `<p>.root-helper.device-identity.v1` | lifecycle |
| `/private/etc/paths.d/00-brewmdm` | lifecycle |
| `/private/etc/zshenv`, only while it carries the BrewMDM marker line | lifecycle |
| `/private/var/db/brewmdm-runtime/` handoff directory | lifecycle |
| legacy `/private/var/run/brewmdm` handoff directory | lifecycle, best effort |
| `/opt/brewmdm/bin/brew` and its two parent directories | kept: becomes the forwarding tombstone ([shim contract](brew-command-path-shim.md)) |
| `/Library/Application Support/BrewMDM/brew-command-path-shim-state.v1` | **none (G5)** |
| `/Library/Application Support/BrewMDM/.brew-command-path-shim-probe-home` | kept: transient leaf; residue is retained by its own contract |
| `/opt/homebrew` ownership | lifecycle restores it; nothing is deleted |

### Created at run time by the root apply job

| Path | Removed by |
| --- | --- |
| `/private/var/db/brewmdm-installer/endpoint-update-apply-v1.pkg` | shell |
| `/private/var/db/brewmdm-installer/.endpoint-update-apply-v1.lock` | shell |
| `/private/var/db/brewmdm-installer/endpoint-update-apply-attempts-v1.json` | shell |
| `/private/var/db/brewmdm-installer/.endpoint-update-apply-attempts-v1.json.tmp` | shell |
| `/private/var/db/brewmdm-installer/.endpoint-update-apply-attempts-v1.lock` | **none (G1)** |
| `/private/var/db/brewmdm-installer/endpoint-update-rollback-floor-v1` | **none (G2)** |
| `/private/var/db/brewmdm-installer/.endpoint-update-rollback-floor-v1.tmp` | **none (G2)** |
| `/private/var/db/brewmdm-installer/.endpoint-update-rollback-floor-v1.lock` | **none (G2)** |
| `/Library/Application Support/BrewMDM/configuration-profiles.v1.json` | **none (G5)** |
| `/Library/Application Support/BrewMDM/.configuration-profiles.v1.<random>` temporaries | **none (G5)** |

The apply-failure record set is written by root into the service home; the
shell removes it, and so does the home removal.

### Created at run time in the service home

The daemon, containment executor and root helper keep every other durable
record in `/private/var/db/brewmdm`: enrolment binding, policy trust,
journals, endpoint-update staging, receipt and assessment sets, the endpoint-log
status and stream sets, package and tap homes. The stores that own them are
the source of truth; the conformance probe's
[`serviceStoreArtifacts`](../Sources/BrewMDMConformanceProbe/main.swift) list
is a third copy of their names. All of them go with the home (removed by
"home"). The endpoint-log status set is also removed explicitly by the
lifecycle, and the endpoint-log stream and apply-failure sets by the shell.

## Findings

Each gap was found by reading the producers against the uninstaller at
`027a886`. G1 was also reproduced (see [Evidence](#evidence)).

- **G1.** The apply-attempt store creates
  `.endpoint-update-apply-attempts-v1.lock`
  ([`DarwinEndpointUpdateApplyAttemptStore`](../Sources/BrewMDMEndpointUpdate/DarwinEndpointUpdateApplyAttemptStore.swift)).
  The uninstaller lists the record and its temporary but not the lock, so the
  lock survives every uninstall.
- **G2.** The rollback-floor record set
  ([`DarwinEndpointUpdateRollbackFloorStore`](../Sources/BrewMDMEndpointUpdate/EndpointUpdateStores.swift))
  lives in the installer directory and nothing removes it.
- **G3.** The lifecycle removes `install-state.v1` but not its lock or a
  temporary left by an interrupted write.
- **G4.** Three payload files are staged and signed but never removed: the
  signed command observer, the launcher template and the packaged tombstone
  template.
- **G5.** Two root-written files in Application Support survive: the PATH-shim
  availability marker and the configuration-profile inventory snapshot with
  its randomly named temporaries. The snapshot lists installed profiles; it is
  inventory, not a profile.
- **G6.** The uninstaller never forgets its package receipt. `preinstall`
  refuses a cross-variant install while the other variant's receipt exists,
  and the [integration kit](mode-1-integration-kit.md) tells the operator to
  verify the old receipt is absent after removal, so the documented
  replacement path cannot complete without a manual `pkgutil --forget`.
- **G7.** A re-run after the lifecycle finished cannot converge. The lifecycle
  removes the install-state record as its last step; a second
  `brewmdm-install-lifecycle uninstall` reads no state and exits 70 at stage
  `state-read`, and the shell stops under `set -e` before any file removal.
  A run killed between the lifecycle and the end of the shell phase therefore
  leaves the launchd plists, payload and endpoint state behind for good, and
  launchd loads those plists again at the next boot.
- **G8.** The shell removes `brewmdm-install-lifecycle` in the middle of its
  list. A run killed after that point re-runs into `exit 69` (lifecycle not
  executable) with the rest of the list still on disk.
- **G9.** The harness cannot see G1, G7 or G8. Its fake install is written
  from the same hand list as the uninstaller, so a name missing from both is
  never planted. Its lifecycle stand-in lives outside the fake library and is
  recreated on every run, so it can never be absent, and it always succeeds,
  so the "state already removed" rerun is never exercised.

## Reconciled owned set

The target. Rows not listed keep their current remover.

| Path | Remover | Note |
| --- | --- | --- |
| `/private/var/db/brewmdm-installer/.endpoint-update-apply-attempts-v1.lock` | shell | G1 |
| `/private/var/db/brewmdm-installer/endpoint-update-rollback-floor-v1` | shell | G2, decision D3 |
| `/private/var/db/brewmdm-installer/.endpoint-update-rollback-floor-v1.tmp` | shell | G2 |
| `/private/var/db/brewmdm-installer/.endpoint-update-rollback-floor-v1.lock` | shell | G2 |
| `/private/var/db/brewmdm-installer/.install-state.v1.tmp` | shell, after the lifecycle exits | G3 |
| `/private/var/db/brewmdm-installer/.install-state.v1.lock` | shell, after the lifecycle exits | G3 |
| `/Library/Application Support/BrewMDM/brewmdm-command-observer` | shell | G4 |
| `/Library/Application Support/BrewMDM/brew-command-launcher` | shell | G4 |
| `/Library/Application Support/BrewMDM/brew-command-tombstone` | shell | G4 |
| `/Library/Application Support/BrewMDM/brew-command-path-shim-state.v1` | shell | G5 |
| `/Library/Application Support/BrewMDM/configuration-profiles.v1.json` | shell | G5 |
| `/Library/Application Support/BrewMDM/.configuration-profiles.v1.*` | shell, fixed-prefix match in that one directory | G5, decision D5 |
| package receipt `<p>.agent.<variant>` | shell, `pkgutil --forget` of its own variant only | G6, decision D4 |
| `/private/var/db/brewmdm-installer/` | shell, `rmdir` only when empty | decision D6 |
| `/Library/Application Support/BrewMDM/` | shell, `rmdir` only when empty | decision D6 |

The shell's post-lifecycle phase runs in this order, so that an interruption
at any point leaves a state the next run can finish:

1. launchd plists (nothing can load again at boot);
2. root helper, bundles, CLI and every Application Support executable except
   the lifecycle and the uninstaller;
3. installer-directory, service-home endpoint and Application Support state
   rows, including the install-state lock and temporary;
4. the package receipt, after checking it with `pkgutil --pkg-info` (present:
   forget; absent: done; any other status: stop) exactly as `preinstall`
   reads it;
5. `brewmdm-install-lifecycle`;
6. the two directories, each only when empty;
7. `brewmdm-uninstall` itself.

Each step removes and proves absence as today. The only glob is the
configuration-profile temporary prefix, inside a root-owned `0755` directory
that no other account can write.

## Interrupted state

Every state an interrupted uninstall can leave must converge on the next run
of the same uninstaller, exit 0, and leave no owned path and no touched
unowned path. The lifecycle is the gate: the shell removes nothing until the
lifecycle has succeeded or proved it already succeeded.

| State on re-run | Required behaviour |
| --- | --- |
| Services still loaded, nothing removed | as a first run |
| Services booted out, lifecycle not yet run or failed part way | lifecycle resumes as today (its stages are idempotent); then the shell phase |
| Lifecycle finished: install state absent, account absent, lifecycle present | lifecycle `uninstall` treats that as already complete and exits 0 (G7); then the shell phase |
| Install state absent but the service account exists | lifecycle still refuses: it cannot tell an earlier failed install from a finished uninstall |
| Lifecycle executable absent and install state absent | the shell skips the lifecycle call and continues (G8) |
| Lifecycle executable absent and install state present | `exit 69` as today: ownership cannot be restored without it |
| Any prefix of the shell list already removed | the rest is removed; absent rows are already done |
| Only a lock or a temporary remains | it is removed |
| Receipt already forgotten | step 4 is done |
| A volume is mounted in the script runner's directory | everything else is removed, the volume is left alone, and the run ends with `exit 74` and says what to unmount and delete by hand |

The already-complete rule for the lifecycle is a read-only check under the
existing lock: install state absent, service account absent,
`/private/etc/paths.d/00-brewmdm` absent, no marked `/private/etc/zshenv`, the runtime directory absent, and the
`/opt/homebrew` root owned by an account that still resolves. The state record
is removed last, so its absence with the rest proves every earlier step
finished. The ownership condition is a guard: if the prefix is
ever left owned by an account that no longer exists, there is no snapshot to
restore from, so the lifecycle keeps refusing as it does today rather than
reporting success. The rule adds no path, argument or privilege.

## Never removed

The uninstaller and the lifecycle must never touch these. The checks below
plant each one and require it to survive byte for byte.

- **Device-management enrolment and every configuration profile**, including
  the enrolment profile and the daemon privacy (PPPC) profile an administrator
  deploys from [Daemon privacy grants](daemon-privacy-grants.md). Uninstall runs
  no `profiles` or `mdmclient` command and touches nothing under the managed
  preferences or configuration-profile stores.
- **Enrolment inputs the administrator supplies:**
  `/private/etc/brewmdm/enrollment.v1.json` and its directory, and
  `/private/var/db/brewmdm-bootstrap/` (the pre-authorisation staging area).
  The uninstall does not touch either file or directory. An install can retire the
  staged file as part of the handoff, but it never owns the staging directory.
- **Anything in the System keychain** other than the one key whose application
  tag is `<p>.root-helper.device-identity.v1`.
- **The Homebrew prefix's contents.** Only ownership is restored; installed
  formulae and casks stay.
- **The forwarding tombstone** at `/opt/brewmdm/bin/brew` and its parents.
- **The other variant's** files, launchd jobs and receipt; every other
  `/etc/paths.d` entry, launchd job and user home.
- **Recovery Lock, FileVault and Activation Lock state.**

The agent's own enrolment custody is different and is removed today by design:
the daemon's enrolment binding goes with the service home, and the release
runbook documents removing the device identity key as part of a complete
reset. The lifecycle also removes the package's dedicated pre-authorisation
custody before removing the service account. A replacement install starts a
fresh enrolment, as the [integration kit](mode-1-integration-kit.md) describes.

## Keeping the lists in sync

### The manifest

One committed, test-only data file,
`Installer/uninstall-owned-set.v1.tsv`, never staged into the package. One row
per owned path, tab separated:

```text
# path	kind	origin	remover
```

- `path` is absolute, with the literal `__BREWMDM_PRODUCT_IDENTIFIER_PREFIX__` placeholder
  the uninstaller already uses.
- `kind` is one of `file`, `bundle`, `prefix-glob`, `directory-if-empty`,
  `receipt`.
- `origin` is `payload`, `preinstall`, `lifecycle` or `store`.
- `remover` is `shell`, `lifecycle`, `home`, `tree` (removed with the script
  runner's directory), `kept` or `never`.

The uninstaller keeps its literal list and does not read the manifest at run
time (decision D1); the checks make the two equal.

### The checks

| Id | Check | Runs in | Catches |
| --- | --- | --- | --- |
| M1 | The harness builds its fake install from every manifest row, runs the transformed uninstaller, and compares the fake `rm` event log with the `shell` rows: one extra or one missing target fails. Anything left that is not a `kept` or `never` row fails. | `Installer/test-brewmdm-uninstall.sh` via `just uninstall-check`: the portable CI job on Linux and `just check-fast` | a row the uninstaller forgets; a path it removes that is not owned |
| M2 | The interrupted matrix is generated from the manifest: a lone-row case for every `shell` row, every prefix of the shell order already removed, the lifecycle-finished rerun and the lifecycle-absent rerun. The lifecycle stand-in moves inside the fake library so it can be absent. One mutant per directory (a deleted row) must fail first. | same | G7, G8 and every future lone lock or temporary |
| M3 | Every `never` row is planted and must survive unchanged; the uninstaller text must not run `profiles` as a command or contain `mdmclient`, `/etc/brewmdm`, `brewmdm-bootstrap`, `ConfigurationProfiles`, `Managed Preferences` or `enrollment` (this widens the existing `enrollment-binding` refusal; the inventory snapshot's file name is not a command). The exact line that removes the trust pin file is the one exception. | same | an uninstaller that reaches enrolment or profiles |
| M4 | A portable source scan: every fixed file name declared by a store or lifecycle path under the installer directory, Application Support or the service home (`static let ...Name = "..."` and the lifecycle's fixed relative paths) must have a manifest row, and every `store` row must still name a literal in `Sources/`. | same | a new store file with no uninstall decision; a stale row |
| M5 | The package BOM (`lsbom -p f`), collapsed to bundle roots, equals the `payload` rows. | `Packaging/test-package-skeleton.sh` via `just packaging-check` on macOS CI | G4 and any future staged file |
| M6 | A Swift test drives each store that accepts an injected directory or location (today: apply system, apply attempts, rollback floor, apply failure, endpoint-update staging, endpoint-log stream and status, install state) through first write, lock acquisition and an interrupted publish where the store allows one, lists the directory, and requires every created name to be a manifest row for that store's production directory. | `just test` on macOS CI | names built at run time (the endpoint-log stream derives its lock and temporary from the record name), and locks created only on first use |

M1 to M4 run on the existing Linux uninstall job, so most drift fails without a
Mac. M5 and M6 need macOS and run in the existing jobs. No new `just` recipe is
needed: the checks live in scripts the current recipes already run.

### Proving the checks

Each check must be seen red for the right reason before the uninstaller
changes. On `027a886` with only the manifest and the checks added:

- M1 and M4 fail on G1, G2, G3, G4 and G5;
- M2 fails on G7 and G8;
- M5 fails on the three G4 files;
- M6 fails on the apply-attempt lock (G1) and the rollback-floor set (G2).

Then the uninstaller, lifecycle and manifest change, and the same checks pass.
A deliberate mutant per directory (one row deleted from the uninstaller) is
kept in the harness, as the existing forgotten-lock mutant is.

## Decisions

- **D1. The uninstaller keeps literal paths; the manifest is test data.**
  Reading a data file at uninstall time would make a root script's deletion
  set depend on a second file. Generating the removal block at staging time
  was rejected because the shipped file would then differ from the reviewed
  source and the skeleton's line greps.
- **D2. Agent enrolment custody is still removed.** The binding and device
  key are agent state created after install, and the shipped runbook and
  integration kit promise a complete reset followed by fresh enrolment.
  Keeping them across uninstall would be a product change, not a
  reconciliation. Device-management enrolment and administrator-supplied
  enrolment inputs are never touched.
- **D3. The rollback floor is removed.** Uninstall is documented as a complete
  reset and prints "no managed install state remains". The floor guards the
  unattended update path; reinstalling an older package already needs root,
  which the endpoint-update threat model places out of scope, and the
  programme floor is enforced by the release record, not by endpoint residue.
  Keeping a root-only file forever would make the success message false.
- **D4. The uninstaller forgets only its own receipt, near the end.** Its
  variant is fixed at staging, so the identifier is derived the same way
  `preinstall` derives the other variant's. It never forgets the other
  variant's receipt. Forgetting before removing the lifecycle and itself means
  an interrupted run can still be finished by running the uninstaller again.
- **D5. One fixed-prefix match for the snapshot temporaries.** The writer uses
  random suffixes, so an exact list cannot name them. The match is limited to
  regular files with that prefix in one root-owned directory. Changing the
  writer to a fixed temporary name would also work and is the build lane's
  call; either way the manifest records the shape.
- **D6. Package directories go only when empty.** Removing a non-empty
  directory would delete files the package does not own. Never `rm -r` on a
  directory the package shares with anything else.

## Residuals

- **R1. Service home when the account pre-existed.** If the installer adopted
  an existing exact `brewmdm` account, the lifecycle keeps the account and
  home, so every service-home record except the explicit shell rows and the
  log status set survives uninstall, the enrolment binding included. Closing
  that needs the lifecycle to remove the named service-home records
  descriptor-relatively when it does not remove the home; that is a separate
  change. The already-complete rule above also refuses in this case, because
  the account is still present, so a rerun after a finished lifecycle needs
  the same follow-up.
- **R2. Downloader temporaries** are written to the daemon's per-user
  temporary directory and unlinked on every exit path; a crash leaves one to
  the operating system's temporary cleanup.
- **R3.** Packages built before this change keep their old uninstaller.
  Installing the new package first, then uninstalling, applies the new list.

## Implementation slices

1. Manifest plus M1 to M4, red on the current uninstaller (portable; provable
   on Linux).
2. Uninstaller order and rows, G1 to G6 and G8; M1 to M4 green.
3. Lifecycle already-complete rule (G7), with a Swift test that runs
   `uninstall` twice against the existing fixtures; M2 green.
4. M5 and M6 on macOS CI.

None of these slices touches the root helper. Slices 2 and 4 touch guarded
packaging paths (`Packaging/**`), so they land as guarded changes.

## Evidence

Run on a Linux host at `027a886`, no macOS tools:

- `just uninstall-check` passes on the unchanged tree (its two mutants are
  rejected and every case is green).
- With one line added to a scratch copy of the harness that plants the real
  `.endpoint-update-apply-attempts-v1.lock` (the uninstaller unchanged), the
  harness fails: `unowned leftovers: .../db/brewmdm-installer/.endpoint-update-apply-attempts-v1.lock`,
  then `half-removed state did not converge`.
- A scratch scan of the fixed names declared by the endpoint-update, apply,
  install-state and endpoint-log status stores against the uninstaller lists
  the G1, G2 and G3 names as missing. The other missing names are
  service-home records that the home removal owns.

G2 to G9 rest on reading the source at `027a886`; no Mac, package or endpoint
was used.
