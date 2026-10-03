---
id: doc-0002
title: BrewMDM wave operating model
type: guide
created_date: '2026-08-14 15:33'
updated_date: '2026-10-03 22:58'
---
> **Generated file - do not edit this copy.** Rendered from `sources/brewmdm-wave-operating-model.md` in
> `m7kni/agent-docs` at commit `80da8f2`. This copy is authoritative for `brewmdm/brewmdm-macos-agent`, so an agent
> with only this checkout has the whole document.
>
> **To change this document, edit the source in `agent-docs`, commit and push it, then run
> `just publish` on its designated publisher host.** Publication uses isolated clones. Never regenerate
> this copy in a development checkout, including after publication or on another machine. Receive
> published updates through normal `git pull`; do not create a second local documentation commit.
>
> Corrections are expected and welcome. Make them at the source so one publication reaches every
> consuming repository. A local edit can disagree with the model and conflict with its next update.
>
> Do not summarise, compress or adapt the body. A compression drifts from its source while continuing
> to look authoritative.
This document carries what is true of **BrewMDM** and nothing that is true of campaigns in general.

The campaign model itself - admission, dispatch and the lane brief, returns and acceptance, gates
and CI, risk tiers and landing, parks and authority, waiting and close-out - lives in the loop
contract, `~/repos/agent-docs/sources/loop/contract.md`, with one `harness-<h>.md` per harness.
Preparation - selection and packing, front-loading authority and decisions, the goal format and the
`loop-lint` rules - lives in `~/repos/agent-docs/sources/loop/planner.md`. Read those first; this one
assumes them.

Inherit the canonical model's asynchronous ordinary CI, ready-queue scheduling, early candidate
reviews, dependency-based release and prerequisite resolution. BrewMDM goals add only their specific
gate commands, lockstep repin requirements, stage/device resource constraints and consequential
synchronisation boundaries. Long-running CI does not by itself block independent authorised work.
The root retains the standing stage and blocker-resolution authority below; isolate shared test
databases and device sessions before overlapping lanes, and preserve required reviews and shared
attempt limits. This does not change an active goal's commissioned authority or grant production access.

**This document deliberately carries no model routing.** Roles resolve to concrete routes through
`harness-codex.md` or `harness-claude.md`. Duplicating a route here would mean a
Claude Code lane could read a Codex model name or `fork_turns` out of a BrewMDM doc, which is exactly
the failure the split exists to prevent.

**It replaces `prompting-codex-brewmdm.md`**, which lived at the org root - a directory that is not a
git repository, so the binding campaign model was unversioned, on one machine, backed up nowhere. It
was retired on 2026-08-14 when this doc and the protocol doc were imported. If a stale path or an old
transcript points at it, this pair is the successor.

---

## The three-repo lockstep

`protocol` is the shared contract and **both consumers pin it by SHA**. A protocol change is not done
until both are repinned and green.

- control-plane pins in **14 places**: **3 12-character pseudo-versions** - one in `go.mod` and
  **two in `go.sum`**, which always carries a line for the module zip and another for its `go.mod` -
  and **11 full 40-character SHAs** in `.github/workflows/ci.yml`. **This bullet read "a 12-character
  pseudo-version in `go.mod`" until 2026-08-18 and that was WRONG**: the `go.sum` pair is structural to
  Go and never absent, so the old wording undercounted every time rather than occasionally.
- macos-agent pins the **full 40-character SHA**, currently in **14 files / 37 occurrences**. That
  number has been stale before - it read "12 files" for several waves - so **count it, never trust a
  written figure**: `rg --hidden -io -F <sha> . | wc -l`.

Two flags in that command are load-bearing and both have cost a half-landed repin:

- **`-i`.** A case-sensitive sweep returned **35 against the true 37** on 2026-08-14, leaving two pins
  stale while the repin looked complete.
- **`--hidden`.** `rg` skips dot-directories by default, and `.github/workflows/ci.yml` alone holds 11
  pins with `release-package.yml` holding 10 - 21 of the 37 are invisible without it.

Acceptance for any repin is that a `--hidden -i` search for the **old** SHA returns nothing in either
consumer and the new count equals the old.

**That acceptance is currently UNPASSABLE in `macos-agent`, and the next protocol cut must know it -
found live 2026-08-29.** `backlog/tasks/bma-0059 - Blocking-process-detection-and-deferral-on-the-endpoint.md`
carries the pinned revision **twice**, as a historical BMP-0020 citation rather than as a pin. So the
repo-wide count for the current revision is **44 against a true 42 pins in 15 files**, and after a
repin the old SHA will still return two hits. It cannot be shortened to a prefix, because hand-editing
task markdown is forbidden - the section boundaries are HTML-comment markers, breaking one silently
drops the section, and there is no repair command.

**`control-plane` has the same offset**, two full old-revision hits in
`backlog/tasks/bmc-0095 - Upgrade-safety-policy-…md`. Neither is a pin; both are historical prose.

So the acceptance is: **the old SHA returns exactly those task-file hits and nothing else.** In
`macos-agent` that is the two in BMA-0059 with the new SHA at 42 across 14 files; in `control-plane`
it is the two in BMC-0095, with the new SHA at 11 full hits in `.github/workflows/ci.yml` and 3
12-character pseudo-versions across `go.mod` and `go.sum`. **Verified end to end on 2026-08-30**:
wave 80's revision-80 repin hit those numbers exactly on both consumers, so the corrected acceptance
is not theoretical. Confirm the residue is those two lines before calling a
repin complete, and do not "fix" BMA-0059 by rewriting its file. The counting rules are unchanged and
still load-bearing - `--hidden` (21 of the pins are in `.github/`), `-i`, and `-io … | wc -l` never
`-c`, because `BMA-0059` and two test files each carry the revision twice on one line.

**Never record a HISTORICAL revision citation in prose in a consumer repo - the counter counts
documentation.** Wave 45 wrote its measurement into `macos-agent/AGENTS.md` citing the incoming
revision in full. That made the file the 15th "pinning" file and the count 38 against a true 37.
Because acceptance is *the new count equals the old*, one such mention permanently offsets every later
repin by one, and the next wave either hunts a pin that does not exist or "fixes" one that was never
wrong. **Cite a revision by short prefix whenever the sentence is a record rather than a pin.**

**The distinguishing test is whether the repin procedure UPDATES the sentence, and the rule as first
written in wave 46 was too broad - corrected 2026-08-19.** `macos-agent/README.md` and
`macos-agent/docs/architecture.md` each carry the full SHA in an ordinary prose sentence ("consumes the
`BrewMDMProtocol` Swift product at exact commit …"), and both are **correct and must stay**: they are
rewritten by every repin, they are two of the 14 files, and they are already inside the baseline 37.
Deleting them to satisfy a literal reading of "never in prose" would itself change the count. So the
rule is not *no full SHA in prose*; it is **no full SHA in a sentence the repin does not maintain** - a
measurement, a changelog line, a note about what some earlier wave pinned. Those go stale and offset
the count forever; a maintained prose pin does neither.

**A repin proves both consumers compile against the new revision. It never proves either one reads a
changed field.** Say which contracts are proven *read* and which only proven *compiled*; a wave that
cut three contracts and repinned twice has usually proven the first and not the second.

Every numeric protocol bound lives in a `*-limits.v1.json` file and nowhere else. Window and view
dimensions are presentation, not protocol bounds, and never belong there.

---

## Standing constraints

True product invariants. Carry the ones a run can affect; an unrelated constraint is noise, not extra
safety.

- The root helper does **signing only**. No command execution, no Homebrew mutation, no new privilege
  path, no new mach service. Remote execution goes through the containment coordinator boundary.
- **Never attempt Secure Enclave.** No fallback path, no OS-version branch. **This is a correction,
  not an original design choice, and that is why it is absolute.** The earliest device-identity work
  shipped Secure-Enclave-preferred with an explicit software-Keychain fallback, reviewed and green.
  Wave 2 then found the real cause of blocked enrolment on macOS 27: *the service account has no
  unlockable keybag or default keychain under a non-login session, so CryptoKit key creation is
  denied before persistence.* The fallback is exactly what made the design look survivable while
  enrolment was failing, which is why the constraint forbids the branch as well as the primary path.
  A migrated `Done` task still describes the original SE-preferred design; it is history, and this
  supersedes it.
- The **companion is read-only**: no execution, no root helper, no new mach service.
- **Cask install and upgrade remain fail-closed.**
- Apple developer account, signing configuration and key custody: **touch nothing**.
- Secrets never in source, argv, logs, URLs or evidence. **Reference credentials by path only** - and
  mask by *key name*, never by matching inside a value, because a value-side mask fails open.
- `*-limits.v1.json` files are the only source of any numeric protocol bound.
- No backwards compatibility before v1. A developer database may be wiped and rebuilt at will. A
  staging or evidence-bearing database may not be, unless the run contract says so explicitly.
- Guard tests `TestDevelopmentAuthenticationRuntimeIsAbsentByDefault` and
  `TestDevelopmentAuthenticationRuntimeRefusesProductionIndicatorsBeforePublishing` must keep passing.
- **Never name a competing product** in code, comments, commits, docs, tests, fixtures, tasks or UI
  prose. One pre-existing exception stays and is **not extended**: external-manager detection keeps
  its concrete name in the protocol schema, the `workbrew_version` column, OpenAPI output and the
  device-detail badge.
  - **An integration point is not a competing product - Rob, 2026-08-19.** A vendor BrewMDM
    *integrates with* is named plainly, in the task, the code and the console: BMC-0007 is
    "the Intune/Graph external device-metadata provider seam" and stays that way. The constraint is
    about naming a **rival** in prose a reader is meant to compare BrewMDM against, not about
    refusing to name a system whose API you are calling. A provider seam that will not say which
    provider it is cannot be documented, configured or supported.
  - This is a **carve-out, not a widening of the pre-existing exception above.** The test is whether
    the name identifies something BrewMDM talks to, or something a reader is meant to weigh it
    against. A lane euphemising an API it calls has the rule backwards; a lane naming a rival to draw
    a comparison is still forbidden.
- The root commits and pushes **straight to `main`**. Never a PR, never rewritten history, never a
  force-push. Children do neither unless their lane delegates that exact action.
  - **`m7kni-github` rejects a push roughly every time, and it is release-please, not a conflict you
    caused.** The `release-please` bot lands a `chore(main): release x.y.z` commit on that repo's
    `main` between your read and your push; it has now happened on four consecutive waves. Fetch,
    **rebase**, push again. Never force-push it, and do not go looking for what you did wrong.
- **These checkouts may be live.** A wave edits them directly, so re-check `git status` immediately
  before any commit and **never `git add -A`, `git add .` or `git commit -a`** - stage explicit paths.
  A blanket add once swept three lanes' in-flight work into an unrelated commit.
- **Stage individual files, never a directory.** A directory path is still an "explicit path" and it
  picks up whatever happens to be in it. `git add backlog/tasks/` once swept a generated schema digest
  and four generated store files out of another lane's in-flight work, and broke CI for five commits -
  the digest then referenced a deliberately-untracked schema fragment.
- **Preserved WIP left in the index is a loaded gun.** When a wave parks work by staging it rather than
  leaving it unstaged, a bare `git commit -m '...'` lands that entire change set - no `-a`, no `git add`
  needed. Before committing anything unrelated in such a tree, unstage deliberately or use an explicit
  pathspec (`git commit -m '...' -- <path>`), then re-check `git status`. Prefer leaving parked WIP
  unstaged for exactly this reason, and say in the report which state you left it in.
- Host fence, **expressed as an allowlist of ssh aliases - corrected 2026-08-19**. Touch only
  `macos26`, `macos27`, the staging host, and `mbp14`. Any other host, including any other Mac, is
  out of scope; widening the fence takes an explicit authorisation naming the alias.
  - **`mbp14` is permitted and is three things at once**: the signing Mac, the `macos-mbp14`
    self-hosted CI runner host, and the UTM/Virtualization host for both lab VMs. The lab VMs live
    **only** on its internal network, so `ProxyJump mbp14` is the *only* route to them - the ssh
    config says so at the `macos26`/`macos27` blocks. A fence that reads as forbidding it makes the
    lab guests unreachable.
  - **`macmini` is the physical M1 ADE lab host, not a CI runner - Rob, 2026-09-30.** Rob erased it, registered it in Apple Business and assigned it to BrewMDM stage for BMC-0133 (prove ADE enrolment through repeated erase-and-enrol cycles). Its operating system and host identity are disposable during that work, so it cannot be treated as a stable runner, signing host or standing SSH target. The existing host allowlist is unchanged: any access to or mutation of `macmini` requires explicit task-local authority naming that alias and the permitted ADE operations. Its ADE role does not extend stage authority to runner configuration, Apple account administration, signing material or other Macs.
  - **`oli` is authorised for BME-0011 ONLY - Rob, 2026-08-30.** The environments runbook needs a
    genuinely new environment stood up from a clean checkout, and no in-fence host can provide one,
    so `oli` (the Proxmox host) is named in the fence for that task and nothing else. Build the
    scratch instance as an LXC, verify it before handover, and tear it down. **This is not a
    standing grant**: any other BrewMDM work on `oli` needs its own authorisation naming the alias.
  - **This bullet previously read "Never the operator's second Mac - it hosts nothing in this
    system", and that phrasing does not resolve to a host.** There are at least three Macs
    (`mbp16`, `mbp14`, `gfmbp`); `mbp14` is load-bearing as above, and `gfmbp` is the named subject
    of the `environments` task "Add two Tart macOS VM runner slots on gfmbp", so it does not host
    nothing either. The old wording therefore pointed at no verifiable alias while sitting next to a
    permitted host it could easily be mistaken for. An allowlist cannot have that failure mode,
    which is why the fence is now written as one. The doc's own reasoning already said a fence
    written as "the operator's other laptop" cannot be obeyed; the fix is to stop writing the
    prohibition and write the permission.
- **Never claim a result the run did not prove.** Separate proven from not proven, explicitly, every
  time.

## Rob-owned - do not attempt

A lane that tries these burns hours or builds something thrown away.

- **Production signed releases.** The protected release workflow builds, signs, notarises and staples
  on the self-hosted runner reading from the secret store. It is `workflow_dispatch` gated on the
  actor, so a codex lane can never trigger it; only the *assistant* can. A **production** dispatch -
  any `build_variant` other than `test`, or anything intended for real endpoints - stays Rob's
  ceremony and is asked for every time.

  **A `test`-variant release is standing-authorised, at most ONE per wave (Rob, 2026-08-20.)** A wave
  may opt into building, notarising and hand-installing one test-variant package on the lab endpoints
  whenever the assistant judges it useful - to prove a change on real hardware, to close a live-proof
  acceptance criterion, or to unblock a lane. No confirmation is needed and it is not conditional on
  something being blocked.

  **A mega-wave may declare TWO - Rob, 2026-08-20.** A wave carrying roughly a dozen lanes across both
  repositories is not the case the one-per-wave cap was written for; that cap exists to stop a
  per-commit reflex, not to ration a run that spans a whole night. Two is the ceiling and it is not
  negotiable upward mid-run. Both must be declared in the goal file before lanes start, each naming the
  task it proves, and a wave that has not declared two cannot acquire a second later.

  Two constraints make this workable rather than noisy. It is a **wave-level opt-in, declared in the
  goal file before lanes start** - never a per-commit or per-lane reflex, and never a second dispatch
  later in the same wave because the first one missed something. And each dispatch notarises a real
  package with Apple, so the wave picks its moment: dispatch once, at the point the wave's landed
  bytes are worth proving on hardware. A wave that does not need one simply does not opt in. Record
  the dispatch in `macos-agent/docs/endpoint-update-release.md` exactly as a production one would be.

  **An empty dispatch always returns HTTP 422 and creates no run, and that is not evidence the
  release inputs are unknowable - corrected 2026-08-19.** `release-package.yml` declares eight
  inputs and every one is `required: true`: `version`, `minimum_agent_version`,
  `maximum_agent_version`, `minimum_macos_version`, `maximum_macos_version`, `channel`,
  `rollback_floor`, `build_variant`. Seven are derivable from `macos-agent` with no operator input -
  the version convention is `X.Y.Z-waveN.<sha>` and `docs/endpoint-update-release.md` works the
  compatibility window through, including the trap that a bare `X.Y.Z` floor sorts **above** every
  prerelease build of that version. Wave 47 parked a lane on the 422 having read it as missing
  authority. The real reason this is assistant work is the `github.actor` gate, nothing else.

  **`rollback_floor` is the only genuinely operator-owned input, and until 2026-08-19 it had no
  durable record anywhere** - not on a board, not in either consumer, not in any doc. It is a
  monotonic counter whose only home was per-endpoint state that re-enrolment deletes, so the
  programme-wide value was reconstructible from nothing. It is now a table in
  `macos-agent/docs/endpoint-update-release.md`; **append every dispatched value to it.**
- **A GUI action on a lab Mac that peekaboo cannot perform.** **CORRECTION 2026-09-06: this bullet
  used to make every lab-Mac GUI click Rob's, and that is now WRONG.** peekaboo is installed on
  `macos26` and `macos27` and Rob granted it Accessibility, Input Monitoring and Screen Recording, so
  the root drives the guest GUI itself through the LaunchAgent daemon `boo.peekaboo.daemon`:
  `ssh macos26 '/usr/local/bin/peekaboo <verb> <args> --bridge-socket "/Users/rob/Library/Application
  Support/Peekaboo/daemon.sock"'`, flags after the leaf command. That daemon lives in `gui/501` and
  holds all three grants; a bare `peekaboo` over ssh, or the older `/usr/local/bin/pb` wrapper, can
  never capture the screen, and `/usr/local/bin` is not on the non-interactive PATH. After any TCC
  change, `sudo launchctl kickstart -k gui/501/boo.peekaboo.daemon`. Proven 2026-09-06 on both
  guests: `see --tree --no-screenshot --app X` for ids and bounds, `see --app X --path` for a real
  PNG, `press <key> --window-id <id>` (the titled window's `window_id` from `window list --app X
  --json`; `--app` fails when the app has several windows), and the clipboard paste path. `type`
  does not work: paste. On macOS 27.0 the System Settings sidebar rows are AXButtons and `click
  --on` reports success without navigating; use `click --at <centre> --global --foreground` from the
  element's bounds. On macOS 26 the rows are AXStaticText and `click --on <id> --snapshot <snap>`
  works. **MDM enrolment on a lab Mac is the standing case:** the root generates the profile, copies
  it to the guest, opens it, walks System Settings > General > Device Management through peekaboo,
  and supplies the guest password from `secret/brewmdm/lab/macos-vms` (field `guest_password`) by
  piping `bao kv get -field=guest_password` over ssh into `sudo -n launchctl asuser 501 sudo -n -u
  rob pbcopy`, then `press cmd+v --window-id <id>`, then `pbcopy < /dev/null`. The value never
  appears in argv, a terminal, a variable or a file on either side. Still
  never: guessing or looking up a password anywhere else, or enabling Remote Management. When
  peekaboo genuinely cannot perform the action (a prompt it cannot see, a grant it lacks), the root
  writes the exact steps into the report's questions section and pings Rob; that is the only click
  that is still his. Wave 92 reached the Screen Sharing prompt under the old rule and correctly
  stopped there; wave 94 onward does not stop there.
  - **A `SecurityAgent` admin-password prompt is the one field the clipboard route above can never
    fill, and installing a configuration profile always raises one.** Two independent walls, verified
    live on macos27 on 2026-09-07 and hit again by wave 101 on 2026-09-08. First, SecurityAgent holds
    Secure Input while its prompt is up - `ioreg -l | grep kCGSSessionSecureInputPID` reports its own
    pid - and macOS drops every synthetic keyboard event for the duration, so `press cmd+v
    --window-id <id>` is inert there and no receipt shape, retry or tool version changes that. The
    native context menu has no actionable **Paste** item in that field either; wave 101 proved that
    twice, by right-click and by focus/`AXShowMenu`, and burned its lane finding it. Second,
    `sudo profiles install -type configuration -path <file>` no longer exists: it exits 1 with
    `profiles tool no longer supports installs.  Use System Settings Profiles to add configuration
    profiles.` So the only two routes onto a guest are System Settings plus **one human keystroke
    from Rob**, or an MDM `InstallProfile` command - and that second route needs a working push
    channel, which macos27 does not have.
    **The consequence is a prohibition, and it covers EVERY lab guest, not just macos27: never
    remove a configuration profile or an MDM enrolment in an unattended run intending to reinstall
    it.** Wave 101 removed `io.m7kni.vm.optimise` from macos27 for an authorised diagnostic, could
    not put it back by any available route, and left the guest short a profile. Wave 103's goal then
    read the prohibition as macos27-specific, granted macos26 enrolment removal in a **fully
    unattended** run, and made restoration a "completion obligation" of that lane. The obligation was
    unsatisfiable by construction: re-enrolment raises the same SecurityAgent prompt, so the lab was
    left with no enrolled endpoint at all. **The MDM `InstallProfile` escape does not rescue this
    one** - the device channel that would carry the command is exactly what removal checks out, so
    removing an enrolment destroys the only route back that does not need Rob's keystroke.
    **Relaxed for `macos26` ONLY (Rob, 2026-09-12), because wave 106 proved a route back that needs
    no keystroke:** `just lab-snapshot macOS26` in `environments` stops the UTM guest, APFS-clones its
    raw disk and `AuxiliaryStorage` into `~/brewmdm-lab-snapshots/<guest>-<UTC>/` on `mbp14`, and
    restarts it (stop 0.7 s, clone 0.03 s, start 0.7 s, ssh-ready 2 s); `just lab-restore macOS26
    <snapshot>` clones the pair back and the guest returns User Approved with the same profile
    identity, daemon, peekaboo socket and unchanged server enrolment rows. So a wave may remove a
    profile or the enrolment from `macos26` **only** when all three hold: a `lab-snapshot` receipt
    taken in the same wave precedes the removal, `lab-restore` of that snapshot is the lane's
    mandated recovery whatever the outcome, and the lane's completion proof is the post-restore
    readback identical on every field above. A removal without the receipt is still the prohibition.
    `macos27` has no restore proof and stays under the absolute rule: a wave that wants a removal
    there schedules it against a window when Rob is at the keyboard, or does not remove the
    enrolment. The recipes never read `macOS27.utm`, never write `config.plist`, and refuse any
    guest name but `macOS26`; a 40 GB stopped-disk hash exceeds the 60 s bound, so the manifest
    records size plus mtime for the raw image and a mandatory SHA-256 for `AuxiliaryStorage`.
    **An enrolment profile's SCEP challenge is valid for FIFTEEN MINUTES** -
    `internal/mdm/enrol/postgres.go:48` inserts it with `time.Now().Add(15 * time.Minute)`. Mint the
    profile with the human already waiting, never in advance: one generated at the start of a lane is
    dead before the prompt is reached, and the failure then lands AFTER the password is typed rather
    than before. Wave 103 retained a profile for a later attempt that had expired four hours earlier.
    The working shape, proven 2026-09-09: pre-navigate System Settings to General > Device Management
    first, then mint, transfer and install inside one window. Two peekaboo mechanics from the same
    run: `app launch` on a not-running app is refused without `--foreground`, `see --no-screenshot` is
    refused without `--tree`, and element ids change between snapshots - resolve the element and click
    it from the SAME snapshot in one operation or the click fails `Snapshot is stale`. A stale prompt also
    holds Secure Input for the whole session and blocks all other GUI automation on that guest;
    `sudo kill -9` the SecurityAgent pid to release it, because a plain `kill` is ignored.
    **Three more, from wave 106 (2026-09-10):** peekaboo 4.3.0's `window list` records carry
    `pid`, `bundle_id` and `app_name` only, never `process_start_identity`, so a process-start identity
    for a window's owner comes from `app list` keyed by that pid and is inferred, never observed; a
    fixture that puts the field on a window record proves the parser and not the fix. Two
    `com.apple.appkit.xpc.openAndSavePanelService` processes coexist on `macos26` whenever another app
    has ever opened a file panel (TextEdit keeps one alive across restarts), so a picker producer that
    filters on that bundle id alone finds two candidates and fails closed with "could not resolve
    exactly one"; discriminate by the host app in `app_name`, which peekaboo renders as
    `Open and Save Panel Service (<sheet> (<host app>))`. And a picker left open is a pixels-only
    window that refuses Escape: release it with `sudo kill -9 <panel-service pid>` after re-reading
    the pid and identity together.
- **The OpenBao signing path.** Explicitly forbid building a self-hosted workaround, transporting a
  key through repository secrets, changing the production trust root, or signing manifests. All four
  would be thrown away. Vault writes need a short-lived admin token, and the root mints it itself:
  see "A successful `bao login` is Rob's approval" below. Keep the token out of the transcript.
- **Production endpoint-update keypairs**, and revoking superseded third-party keys.
- **Production host mutation and runner configuration.** **CORRECTION 2026-09-05: this bullet used
  to read "Host mutation and runner configuration", and the stage half is now WRONG.** Rob granted the
  wave root full authority over the **stage** hosts and the stage database, see "The wave root holds
  full stage authority" below. Before that it read "Deploys, host mutation and runner configuration",
  and the deploy half was corrected on 2026-08-14. Production hosts, production deploys and runner
  configuration remain his. Do not restore either old wording.
  - **Inventory the signing pool with `ps -o comm=`, never `ps -o args=`.** The self-hosted `Runner.Listener` processes run with `--jitconfig`, and that argument is a live registration credential carrying the runner's own RSA key, not an opaque handle - so an `args` probe prints working credentials into the transcript, where no later artifact redaction can reach them. Prefer read-only `gh api`; `orgs/m7kni/actions/runners` requires suitable org administration permission, and a 403 is not a reason to fall back to a wider host probe. **CORRECTED 2026-09-30: the signing pool is `mbp14-1` and `mbp14-2` only.** Rob removed `macmini-1` from GitHub after erasing the M1 for ADE lab use. `macmini` is not a signing fallback and is not added to the host fence by its former runner role. The same mbp14 host also carries the dedicated `mbp14-portie` runner under `/opt/portie-ci`; a release preflight does not authorise runner configuration changes.

**The root of a wave may mutate the stage hosts and the stage database without asking, for any
valid reason, and records every exercise of that authority in the report.** That covers, on
`brewmdm-app` and `brewmdm-db` only: restoring or recreating either VM from PBS or from
`environments/proxmox/create-vm.sh`, remounts and filesystem repair, package installs, Ansible
provisioning, schema drops and rebuilds, deploys, and re-enrolling the two lab agents afterwards. It
is the staging deploy authority above widened to the host and the database, and it carries the same
fix-forward obligation: a wave that breaks stage gets it working again before it stops.

It does not widen anything else. **Still never:** a production host, a production deploy, reading or
moving a private key at `secret/brewmdm/mdm-vendor-signing` or `secret/brewmdm/stage/mdm-scep-ca`,
any request-time touch of `secret/brewmdm/stage/mdm-scep-root`, a fabricated customer in the
signing registry, an Apple portal or enterprise-verification ceremony, a production release, or a
lab-Mac GUI action peekaboo cannot perform (see the corrected bullet above; the click itself is now
the root's). The stage push key at `secret/brewmdm/stage/mdm-push` has exactly one permitted
movement, the by-path import below, and it may be repeated once per stage rebuild under "A
custody-bearing stage rebuild" further down. Reversibility does not expand this list.

**macos27 (Rob, 2026-09-06):** its apsd cannot create the protected BAA reference key
(`errSecInteractionNotAllowed`), so it never receives a push token although its enrolment is
user-approved. One bounded diagnostic is authorised: remove the `io.m7kni.vm.optimise` restrictions
profile on macos27 only, retest apsd, and reinstall the profile afterwards whatever the outcome.
Nothing else on that guest changes, and a second reboot is not evidence. Until it works, macos26 is
the MDM lab Mac.

Why it exists: wave 92 delivered the whole MDM spine, custody, dispatcher and identity import, then
stopped at the deploy because `brewmdm-app`'s Btrfs root had gone read-only, and the old wording made
host mutation Rob's. The root ran three no-progress audits and parked the goal as blocked, which was
the correct reading of the rule and the wrong outcome for the project: the corruption predated the
wave by six days (a corrupt leaf at 2026-08-30T19:42Z, a `parent transid verify failed` on every boot
since) and the fix was a rebuild that needed nothing from Rob except the decision. The host was
recreated from scratch on 2026-09-05 with the reserved MAC, the old tailnet node deleted first so the
bare name could be reused, and the tailnet IPv4 set back to `100.69.4.26` through the device API
because Traefik, `app.brewmdm.uk` and the reconcile unit all bake it in. **That recreate path in
`environments/proxmox/README.md` is the reviewed recovery procedure a future root was waiting for.**

Two consequences for goal files. **Every goal's `## Authority` section carries
an explicit external-write line naming this grant**, because wave 92's goal had no
contract block at all and its done-when needed a host write its rules forbade, which is exactly the
intersection of success criteria and write authority the planner checks when it front-loads
authority. And **a stop on stage state is not a park**: the
root exhausts this authority first, and only a stop that lands on the still-never list above is a
real boundary.

#### A successful `bao login` is Rob's approval (Rob, 2026-09-05)

**The root runs `bao login -method=oidc -no-print` itself, whenever it needs an admin token.** It
opens Rob's browser; he approves there or he does not. **A login that succeeds is his approval for
the commands that follow it**, so the root does not ask again and does not park on "needs an admin
token". Never omit `-no-print`, never echo `bao print token`; use `BAO_TOKEN=$(bao print token)
<command>` inline. The token's own policies read `default` and the admin authority sits in
`identity_policies`, so `bao token lookup` showing only `default` is not a failed login. It lasts an
hour; log in again rather than caching it.

That covers, concretely: `environments/openbao/bootstrap-approles.sh <role>` for a recreated host
(four roles for `brewmdm-app`: `brewmdm-app-host`, `brewmdm-stage-app`, `brewmdm-prod-app`,
`brewmdm-alloy`; the alloy run re-mints `brewmdm-db`'s file too, harmlessly), and **the one
permitted movement of the stage push private key** for `mdm-import-push`: read it from
`secret/brewmdm/stage/mdm-push` with `bao kv get -field=<field>` and pipe it straight over SSH into
`sudo install -m 0600 /dev/stdin <root-only tmpfs path>` on `brewmdm-app`, the certificate likewise,
then the import inside the container, then `shred -u` both files. The value never touches a
terminal, a shell variable, argv or a local file; field names come from `bao kv metadata get`, never
from printing the secret. Everything else "never read, print, copy or move a private key" forbids
stays forbidden, and the vendor signing key and the offline SCEP root are outside this paragraph
entirely.

## The same goal defect recurred in wave 39 - the rule below was not enough (2026-08-17)

The section that follows was written after wave 37 and says to read every prohibition against the
wave's own headline. **Wave 39 obeyed that and lost a tier anyway**, because the defect was not in the
headline. Its goal forbade protocol cuts - correct for the headline - while tier 4 commissioned
BMC-0009.01, **whose first acceptance criterion is "a security-reviewed protocol revision … with both
consumers repinned"**. Both mirror tasks parked without starting a line of work.

So the rule is now stronger, and the planner applies it when it front-loads authority and decisions:

> **Check every prohibition against every lane you are commissioning, not just the headline. Read the
> acceptance criteria of every task you commission before writing the constraints.** The requirement
> lives on the task, not in your memory of it. Opening the task would have caught both losses.

**A prohibition that contradicts a commissioned lane is a defect in the goal, never a finding about
the lane.** Fix it before launch by narrowing the prohibition to the surface you actually mean to
protect, or by authorising the exception with its review gate.

Three smaller wave 39 defects, all in the same family of "written once and inherited unexamined":

- **Resolve child routes against the selected protocol revision.** State each child role and
  depth and let `harness-codex.md` resolve it; do not copy a model/effort from an older goal. The receiving
  session remains root; omit root model declarations and self-route checks from generated artifacts.
  Record explicit operator exceptions and amendments rather than silently changing an active run.
- **Goals told the root to re-read the goal before every lane**, which contradicts the context-cost
  rules the re-imported doc-0001 now carries: re-reading once per lane leaves one copy per lane in the
  root's context. After a context transition use the current-state record and retrieve missing or
  changed binding sections under the canonical recovery contract.
- **A task inherited a control-plane definition of done for environments-only work.** Do not carry an
  acceptance criterion or DoD across repository conventions.

**"Proven by a test" is not enough for an authorisation boundary.** Wave 39's BMA-0003 review found the
IDOR criterion satisfied against a service mock returning `ErrRefused`. The criterion said "proven by a
test per route rather than by inspection", and a mock satisfies that literally. **Say the test must
exercise the real service and repository over real authenticated transport**, or a mock will meet the
words and not the intent.

**Prefer the `--append-*` form of every Backlog field that has one, not just the two named.** The
standing rule named `--notes` and `--plan`; an agent read that enumeration as exhaustive and a
finalisation guide recommended the destructive `--final-summary`, which the hook correctly refused.
`--final-summary` → `--append-final-summary`. Check `--help` for an append variant before using any
field-setting flag.

## Goal files are the most likely thing in the room to be wrong (wave 37, 2026-08-16)

Wave 37 produced nothing. Not because a lane failed - because its goal file carried three authoring
defects, and the wave obeyed all three correctly. The whole run cost, including a tier 2 whose test
environment had been purpose-built for it, came from prose written by the previous session.

**1. A prohibition copied forward from the last goal outlived its reason.** Waves 35 and 36 said "no
signing or verification code is modified", which was right for them because neither went near
signing. Wave 37's headline feature needed a signing purpose that had been in the pinned protocol
since the wave 33 cut. The goal forbade the thing it was commissioning.

> **When writing a goal, read every prohibition against that wave's own headline.** A constraint
> inherited from a previous wave is the single likeliest defect in a new one, because it looks
> load-bearing and reads as settled. Copying the constraint block forward is the failure mode.

**2. A stop rule was written as a run stop when it should have been a lane park.** One bad
constraint should cost one lane. Wave 37's §8 made "touches signing" halt everything, so it cost the
run.

> **Stop rules park a lane and descend. Only a genuine catastrophe stops a run** - staging broken
> beyond fix-forward, or something irreversible or production-touching. Everything else is a park
> with a resume boundary. Write stop rules that way and a wrong constraint stays cheap.

**3. The goal asserted a gate had been passed when the task said otherwise.** It claimed three
approved designs; BMC-0014's AC #1, "design written and adversarially reviewed before
implementation", was unticked. The worker spotted the contradiction, decided the newer goal outranked
the older task, recorded doing so, and was wrong.

> **Where a goal and a task disagree about whether a GATE has been passed - a design review, a
> security review, an acceptance criterion - the TASK wins. A gate is a record of evidence; a goal is
> a statement of intent, and intent cannot retroactively supply evidence.** Where they disagree about
> scope, priority or sequencing, the goal wins. Say which kind of disagreement it is before choosing.

The wave was right to notice all of this and right to stop before editing. **A worker that surfaces a
contradiction in its own instructions is doing the job**; the fix belongs in the next goal, not in a
worker that argues less.

## Corrections - kept with their framing

A bare corrected fact loses the warning that the old belief was *attractive*, and the next session
re-derives the dead end. Each of these cost real investigation.

**A rescope that relaxes a guarantee must be applied at every level the guarantee appears, not just
the headline object.** This one cost four waves. Rob retired conservation for containment log
*records* and the criteria were rewritten accordingly - but criterion #9 still required "the loss
marker cannot itself be lost" and #2 still required a *durable* marker on every discard path. That is
the same conservation guarantee, one level up. Making a marker un-losable on a one-shot executor needs
a synchronous durable write before exit or a ledger drained later, which is exactly-once machinery
under another name and is precisely what the two earlier reviews had blocked. So the implementation
*grew* - +1678/-77 under a scope change meant to shrink it - and four consecutive adversarial reviews
BLOCKed it with Highs going 3 → 4 → 5, because every round's repairs became the next round's findings.

**The tell is an implementation getting bigger after a simplifying rescope.** Treat that as evidence
the rescope did not reach far enough, and re-read the criteria before authorising another repair
round. **Four of those five Highs lived in machinery the corrected contract deletes**, so opening them
one at a time would have lost a fifth wave.

**When repeated repairs create new findings, reassess the design, implementation, environment and
acceptance against evidence under the canonical attempt limits.** Repeated failure alone proves none
of them wrong; the root cannot weaken a commissioned outcome to obtain a pass.
Corrected 2026-08-19 with Rob's authorisation: the marker
is now best-effort and loss must be **detectable** - records carry a monotonic `sequence` and the code
already reserves the range as a structured loss, so a discard is attributable from the gap without the
marker surviving.

- "The catalogue identity bug caused the missing inventory" - **WRONG**; the daemon never reached that
  code.
- "The endpoint enrolled before the signing root existed" - **WRONG**; the root was created 10 ms
  earlier.
- "Admission fencing caused the 401 storm" - **WRONG**; the fence had one failure and had expired.
- "The 60 s cadence is the daemon" - **WRONG**; it was the crash-looping containment executor.
- "`ssh` to the lab VMs needs a nested ProxyJump because only the signing Mac holds their host keys" -
  **WRONG since 2026-08-10**; the ssh config now uses `ProxyJump` with `HostKeyAlias` and the real
  host keys were scanned in, so direct `ssh` works, and a wave runs on that same machine. The nested
  form still works and remains the fallback for a host whose `known_hosts` lacks the VM keys.
- "`rg -r` means recursive" - **WRONG**; it is `--replace`, and `rg -rn pattern` silently rewrites
  every match to the literal text, producing mangled output that reads as real source.
- "Endpoint logs are not persisted" - **WRONG**; `log` is a **zsh builtin**, so a bare `log show` over
  ssh hits the builtin and errors. Use `/usr/bin/log`.
- "A literal `nm | grep <TypeName>` proves a binary does not use that type" - **WRONG**; Swift symbols
  are mangled, so demangle before concluding anything.

## False-pass traps in this codebase

Naming these is the highest-value thing any goal does. Every one has already bitten.

- **`GOFLAGS=-count=1 just <recipe>` does nothing, and the run still says `ok`.** The control-plane
  justfile exports `GOFLAGS` to carry the mandatory `-tags=http2legacy`, and a `just` `export X := "…"`
  assigns unconditionally - it discards whatever the caller set. So the `-count=1` never reaches
  `go test`, Go's test cache serves every invocation after the first, and a loop of 150 iterations
  reports 150 passes having run the test once. Wave 103's Lane E claimed exactly that. Fixed on main
  at `1258fdb` by appending to `env('GOFLAGS', '')` and refusing a caller-supplied `-tags` outright,
  but the general trap outlives the fix: **check `just --evaluate | grep '^GOFLAGS'` before trusting
  any repetition count, and read the run output for `(cached)`.** A repetition count is not evidence;
  a repetition count with no `(cached)` line in it is.
- **A lane that changes a global build or environment variable can silently invalidate another
  lane's verification method, and one-file-one-owner does not catch it.** Wave 103 had Lane D own the
  justfile and Lane E own a test. Lane D's `export GOFLAGS` landed in the same commit as Lane E's
  change and destroyed Lane E's ability to defeat the test cache - neither lane touched the other's
  file and neither could have noticed. **When a lane's brief changes a variable every recipe reads,
  say so in the goal and name which other lanes' evidence depends on it.**

- **RESTART THE DAEMON BEFORE MEASURING ANY CONVERGENCE OR RUNTIME-SURFACE BEHAVIOUR.** A daemon that
  failed closed at startup keeps polling and keeps updating `last_seen_at` while having started none
  of its runtime surfaces, and it never re-attempts (BMA-0071). So a socket, an inventory submission
  or a device fact that is missing on a long-lived daemon is measuring THAT bug, not yours. On
  2026-08-29 this masked BMA-0069's real result for most of an hour. `sudo launchctl kickstart -k
  system/uk.brewmdm.daemon`, then measure.
- **And then measure AGAIN. A convergence install takes minutes, and one reading is not a result.**
  Wave 79 assigned a one-formula policy to macos26, read the inventory at two observations timestamped
  18:20:59Z and 18:21:18Z, found no `hello` and no row in
  `device_homebrew_inventory_package_changes`, and wrote up a live negative result that parked
  BMC-0113 and BMC-0142. The install landed in the very next observation, `baf88364` at **18:23:32Z** -
  two minutes and fourteen seconds later - and another observation arrived at 18:39:57Z. The report was
  written after 19:41Z, so the evidence was sitting in the database the whole time it was being
  described as absent. Inventory publication is **change-triggered**, not per-poll, so an empty table
  right after an assignment means *not yet*, never *no*. Poll until `projection_outcome` advances, or
  re-read before writing the finding up. **An empty table is the single most expensive false negative
  on this project** - it is also what the post-drop no-policy trap below produces.
- **`Permission denied (publickey)` on a private-dependency checkout is an ORPHANED DEPLOY KEY, and it
  breaks every consumer at once.** On 2026-08-29 the public halves of three read-only deploy keys were
  deleted from `brewmdm-protocol` and `brewmdm-agent-core` while the private halves stayed in the
  consumers' repository secrets, so each checkout kept offering a key the target no longer knew.
  control-plane, macos-agent and agent-core all broke inside one hour. Someone re-minted
  control-plane's and stopped, which is the shape that makes this hard to see: **one consumer goes
  green again and the rest look like they have a workflow regression.** Read
  `gh api repos/m7kni/<repo>/keys` on the TARGET, not the consumer - a repository secret proves
  nothing, because the half that gets deleted is the half you cannot list from the consumer side. The
  org audit log is Enterprise-only and 404s, so the deletion mechanism is not recoverable after the
  fact. Tracked as BMA-0073.
- **A release dispatch that dies before the release gate consumes no `rollback_floor` and produces no
  artifact.** Wave 79's authorised dispatch failed at step 4 of the signing job; every signing,
  notarisation and upload step reads `skipped` and the artifacts list is empty. So the wave's one
  authorised dispatch was **not** spent and the floor it declared is still available. Check
  `gh api repos/.../actions/runs/<id>/artifacts` before recording a dispatch as consumed. The ledger
  in `docs/endpoint-update-release.md` **does** get a row either way - several already read
  "NO PACKAGE" with the reason - because the value of the row is that the floor was declared and not
  delivered. What it must never do is record a package digest for a run that produced no package.
- **"A second schema rebuild was not authorised" is never a valid park.** A full stage drop and load is
  standing-authorised - the staging section says do it and report it, never ask. Wave 79 parked
  BMC-0171's live proof and BMA-0071's migration on this, costing two lanes. The goal file said the
  schema batch runs "once at start", which meant *do it as one uninterleaved batch before lanes*, and
  was read as *at most one, ever*. **That is a goal defect, not a lane defect.** When a goal orders a
  destructive step, say explicitly whether the count is a cap or just the ordering.
- **A released package built before macos-agent `e233946` PERMANENTLY WEDGES a host it fails on.**
  `removeEndpointLogStatusArtifacts` resolved the `brewmdm` user and group before checking whether
  the directory existed, so once a rollback removed the accounts, every later uninstall threw
  `.metadata` at `stage=endpoint-log-status-removal` and could never proceed. Recovery is a plain
  `sudo "/Library/Application Support/BrewMDM/brewmdm-install-lifecycle" install`, which succeeds and
  restores accounts, prefix ownership and the state directory.
- **Two different faults wear exit 70.** `service-account-removal/readbackFailed` is the impatient
  verification wave 76 diagnosed, and it is convergent. `endpoint-log-status-removal/metadata` is the
  wedge above, and it is not. Read the stage, never just the exit code.
- **A backtick inside a `--append-notes` argument is executed by the shell.** A note containing
  `` `log show ...` `` ran zsh's `log` builtin, errored, and silently wrote the note with an empty
  substitution. Quote note bodies so no command substitution survives, and read the task back.

- **A unix socket FILE proves nothing; only `sudo lsof -U` proves a listener.** The file survives the
  process that bound it. Three consecutive waves concluded the observation socket mattered because
  macos27 had the file at `/private/var/db/brewmdm-runtime/command-observation.v1.sock` - dated a day
  before its running daemon - with nothing bound to it. `ls -l` is not evidence of a listener.
- **The observation socket is NOT the cause of `containment-endpoint-log-loss`; that was disproven on
  2026-08-28.** One ten-minute window: macos26 with a live bound listener lost 20 records, macos27
  with no listener lost 18. Binding a real listener changed the rate by nothing. The defect is
  downstream and belongs to BMA-0003.02.
- **The lab Macs run SEVEN HOURS BEHIND UTC, and `log show --start` parses its argument in the host's
  LOCAL time.** A UTC start stamp therefore asks for a window in the future and returns zero lines
  with exit status 0 - a clean-looking false pass that reads as "the defect is fixed". Use
  `log show --last 10m`, which carries no timezone.
- **The control-plane container is distroless: `docker exec … cat` fails with an OCI error.** Capture
  that in a shell variable and you are holding a 121-byte error string, not a credential - it then
  401s and reads like a rotated secret. Read host-side files from the bind mount, not through
  `docker exec`.
- **The check that a socket, file or service is "absent" must name the real path first.** Waves 75-77
  checked `/var/run/brewmdm/`, which exists on neither host. The conclusion was right by luck; the
  evidence was worthless. Take the path from the source constant, not from a previous report.

- **The console rejects UNKNOWN response keys, so any new Owner API field breaks its page - and
  every fixture is hand-written, so nothing catches it.** `responseRecord` in `web/src/admin-api.ts`
  throws `invalidResponse` on any key outside its allowlist. Wave 80 added `runtimeSurfaceStatus` to
  the Owner device projection with a plain JSON tag; every device-list parse then threw and `/fleet` -
  the primary operator surface - showed "The fleet could not be loaded" while `GET /api/v1/devices`
  returned 200 with correct data. **The full gate, exact-head CI and CodeRabbit all passed on the
  commit that broke it**, because a fixture assembled from the fields the parser already reads agrees
  with the parser by construction while both disagree with the server. One field needed hand edits in
  **four** places: the parser allowlist, `web/test/admin-api.test.ts`, and the device fixtures in
  `e2e/console-accessibility.spec.ts` and `e2e/role-matrix.spec.ts`. Tracked as BMC-0173. **Capture
  the fixture from a live response, not by hand** - that is the only reason the regression for this
  would have failed before the fix.
- **A green local `just check` does not cover what CI covers.** Plain `just check` ran 619 Playwright
  cases green while the SPA accessibility job went red in CI on the same tree, because that job runs
  a project the local invocation does not. Never write a local pass up as CI-green, and put any
  contract test where the gate actually runs.
- **The defect class behind four consecutive tap review blocks:** a test exercises a double that is
  more permissive than its production counterpart. The question to carry into every lane is *for each
  test double, what rule does the real counterpart enforce that this double does not?*
- **Byte equality of a fixture is not agreement between decoders.** Two fixtures hashing identically
  proved only that two tests read the same *incomplete* vectors; the production decoder was never in
  the path.
- `catalogue_metadata` containing a package name means policy **permits** it, not that it is
  installed. Asserting on it passes trivially. Assert on the observation id, `collected_at`, and a
  `device_homebrew_inventory_package_changes` row.
- **A daemon restart publishes inventory by itself** (the start trigger). An observation timestamped
  near a deploy proves nothing about a change trigger - which is why baseline observation ids must be
  recorded *before* any restart.
- **Installing a package that is already installed** proves nothing about an install path.
- **A schema that validates proves nothing about the bound being enforced.** Assert that the limits
  file's value is the value all three languages actually apply.
- **Correctness and reachability are different claims.** A lane can build a console surface, prove it
  against real data, pass every test and commit it green while nothing links to it. Where a lane
  builds something a user reaches, the acceptance check must name the entry point and require
  evidence that it resolves. A test navigating directly to a route proves the page exists, not that
  it is reachable.
- **A test built from the fields your handler reads never represents the third party's real response.**
  The OIDC callback required exactly two query parameters, `state` and `code`. Every unit test built its
  request as `?state=…&code=…` - the two the handler reads - and passed. A real Microsoft Entra
  authorization response carries a third, `session_state`, always. So the handler returned
  400 `invalid-request` for **every live sign-in ever attempted**, and the acceptance criterion sat
  unmet for four waves while the suite stayed green. There was even a test asserting an extra parameter
  is refused, so the strictness was deliberate and covered; what was never represented was the real
  shape. **When code validates something a third party sends, the fixture comes from that third party's
  actual response, not from the fields you happen to consume.** Capture one and commit it.
- **Count occurrences with `-o`/`-io`, never `-c`.** `grep -c` and `rg -c` count matching **lines**, not
  matches. Auditing the protocol pin in `macos-agent` with `-c` returned 36 against a true 38, because
  `Tests/BrewMDMLoggingTests/BrewMDMEndpointLogTests.swift` carries the revision **twice on one line** -
  once as a `protocolRevision:` argument and once inside the expected log string. A line holding two
  references is exactly the shape that survives a repin, because fixing "the line" reads as done while
  leaving a dead revision behind. Use `rg --hidden -io -F <sha> … | wc -l`, and treat any per-file total
  that came from `-c` as unverified.
- **A workflow that never runs on push is not covered by a green CI run.** `release-package.yml` in
  `macos-agent` is `workflow_dispatch:` only and holds 10 of the 38 protocol-pin occurrences. A repin can
  be genuinely incomplete with CI fully green.
- **A `404` from a degraded GitHub API is not proof of absence.** During the 2026-08-17 outage
  `gh run list -R brewmdm/control-plane` returned `404 Not Found` while `gh api
  repos/brewmdm/control-plane` succeeded on the same token, and `gh api user` returned `503`. An
  absence inferred from one `404` reads exactly like a real absence. Check
  `https://www.githubstatus.com/api/v2/status.json` and retry before concluding a run, repo or
  artefact does not exist. The private-repo version of the same trap: an unauthenticated search
  returning nothing is an auth artefact, not evidence.
- **A CI failure before checkout is not a verdict on the commit.** A pre-checkout `HTTP 429` from
  codeload leaves the head **unproven**, not failing. Never bank it as either - and never let a local
  gate pass be written up as CI-green while it stands in for one.
- **And the inverse: a red local gate is not a red `main`.** `control-plane`'s `make check` had three
  ways to fail on a tree that was fine. **All three were fixed on 2026-08-19 in `e00bb8c`; the
  behaviour below is what the gate does NOW.**
  - **The gate resolves `protocol` itself. Run plain `make check` and pass nothing.** It reads the
    pinned revision from `go.mod` and materialises exactly that tree with `git archive`. It previously
    asserted that a sibling checkout's `HEAD` equalled the pin, which broke in *every* checkout the
    moment `protocol`'s `main` moved past it - **including for a tracker-only commit** - while CI
    stayed green, because CI checks `protocol` out AT the pin. All 34 task DoDs said
    `make check PROTOCOL_CONTEXT=../protocol` and none of them could pass; they now say `make check`,
    and so does `backlog/config.yml`'s `definition_of_done`, which was seeding every new task with the
    broken form. If you see a `PROTOCOL_CONTEXT=` anywhere outside an implementation note recording
    what some past wave ran, it is stale.
  - **`check-generated` now refuses BEFORE generating if `db/schema/` holds an untracked or ignored
    `.sql`.** It used to run `go generate` first, so the digest silently started describing
    unversioned content and, on failure, **the mutation was left behind in the working tree** - the
    thing that once broke CI for five commits, and it recurred on 2026-08-19. Ignored files are
    checked too, because an ignored `.sql` is invisible to `git status` and corrupts the digest just
    the same.
  - **`make test` bounds package parallelism via `GATE_TEST_P` (default 4), which bounds concurrent
    PostgreSQL containers.** Two `internal/command` tests failed in a full suite and both passed in
    isolation, the whole package green on its own. **Do not "optimise" this by sharing one container
    across packages.** `internal/testdb` boots one per test binary and serialises within it using
    `testing.T.Setenv`, which panics in a parallel test - that is the interlock. It only holds inside
    a process, so two package binaries would `Reset` the same cluster at the same moment. CI runs
    `go test` directly and is unaffected.

- **`git stash show` printing nothing does not mean the stash is empty.** Wave 74 parked five lanes'
  returned source in one control-plane stash. Its tracked diff and its index diff were both empty and
  every one of the 47 files lived solely in the stash's **third (untracked) parent**, so
  `git stash show` and `git stash show --name-only` printed nothing at all. A `git stash drop` - or a
  `gc` after one - would have destroyed the lot silently, with no diff to warn anyone. A stash commit
  has up to three parents; read all of them (`git log -1 --format=%P`, then
  `git ls-tree -r --name-only <third parent>`) before believing a stash is empty or safe to discard.
  **Anything a wave parks and a later wave must integrate belongs on a pushed branch, not a stash** -
  a stash is one reflog expiry from gone and lives on one machine.
- **A forward-migration ledger exists, so a schema change no longer forces a stage drop.**
  `internal/schema/apply.go` still concatenates every `db/schema` fragment and hashes it, and the
  whole-schema digest in `brewmdm_schema_state` is still the identity guard. What changed is what
  happens when the recorded digest differs from `db/schema/schema.sha256`: `Apply` walks the
  immutable chain in `db/migrations` from the recorded digest to the source digest, applies each
  step transactionally, and records it in `brewmdm_schema_migrations`. A database at an **unknown**
  digest, a gap or fork in the chain, or an altered prior step is still refused.
  **A lane carrying a schema change writes a `db/migrations/NNN_*.sql` step** with its
  `from-digest`/`to-digest` header and the gzipped prior-shape snapshot under
  `db/migrations/snapshots/`, and never plans a drop. `db/schema` numbered prefixes remain
  concatenation order, not versions (gaps are harmless; ordering is numeric prefix with a
  lexicographic tiebreak, so even a duplicate prefix is deterministic). The `db/migrations` ids are
  the versions, and they are append-only and immutable once pushed.
  **Before planning any deploy, still compare `db/schema/schema.sha256` on `main` against
  `SELECT digest FROM brewmdm_schema_state` on the target** - but a difference now names the steps
  that will run, not the data that will be lost. When the digests MATCH the deploy carries no schema
  change at all. It is still an ordinary deploy - reconcile it, run `just verify stage` and re-check
  the endpoint rows, because plenty else can fail. Wave 75 integrated a large control-plane slice,
  correctly recorded that existing stage health did not prove the new source was deployed, and then
  left it undeployed - so six tasks stayed unprovable. Check the digests before deciding *either*
  way.
  **Standing authorisation to drop and reload stage is NOT withdrawn.** It is simply no longer what a
  schema change means. Reach for it only when the chain genuinely cannot carry the database forward,
  and say in the report why it could not.
- **A release-signing failure names the stage it stopped at, not the thing that is broken.** Every
  release makes **eleven** baseline network calls to Apple's secure timestamp server, plus whatever
  the bounded retries add - two bundle signings in
  `Packaging/sign-daemon-bundle.sh`, and six `sign_payload`, one `sign_app_bundle`, `pkgbuild` and
  `productbuild` in `Packaging/build-package.sh` - and signing happens only *after* the complete
  repository gate. Wave 75 lost its only authorised dispatch when two attempts died at that server
  (-67882, "A timestamp was expected but was not found"), one in `pkgbuild` and one on
  `brewmdm-command-observer`. BMA-0068 added a bounded retry on that specific failure and nothing
  else; a missing identity or rejected entitlement must still fail on attempt one. **Read the actual
  error before attributing a release failure to the code being released** - and note this is the
  second dependency of this shape, after BMA-0066's OpenBao reachability, so suspect the pipeline's
  network dependencies first.
- **Six control-plane stashes carry real work behind an empty-looking `git stash show`.** Named by
  object id, because a `stash@{N}` position is not an identity - it shifts the moment any stash is
  pushed or dropped, so resolve the id and confirm it before you act on it: `eaceade2` (46 untracked
  files - also preserved as the pushed branch `wave74-parked-slices`), and `d255b7a4`, `32e79de2`,
  `49060d7d`, `91022590`, `067cc2a9` from wave 20, carrying 3 to 11 files each. Only `eaceade2` is
  protected by a branch; the rest exist solely as `refs/stash` reflog entries, so one
  `git stash clear` destroys all of them at once. Inspect every parent before concluding a stash is
  empty, and never drop one to tidy up.
- **After a stage drop the fleet has NO POLICY, so every package-facing surface is legitimately
  empty - and looks broken.** Verified end to end on 2026-08-28. The drop leaves `brewfiles` at zero
  rows; with no Brewfile there is no effective policy; so `GET /agent/v1/policy/effective` returns
  **404 on every poll**; so the agents never progress past policy resolution. Over one container's
  whole life both endpoints had called exactly three routes - `authentication/challenges`,
  `authentication/session`, `policy/effective`, 462 times each - and had **never once submitted
  inventory**. `homebrew_inventory_observations`, `device_homebrew_inventory_heads` and
  `device_homebrew_inventory_current_packages` were all 0, `/packages` said "No packages found" and
  `/version-locks` said "There is no attributable current inventory to compare yet". **Restore a
  Brewfile and an assignment before judging any package, taxonomy, drift, effective-policy or
  lifecycle-deadline surface**, and never record one of them as unbuilt or broken on the strength of
  an empty table. Inventory is not operator-triggerable from Operations, which offers only install,
  upgrade and uninstall.
- **macos27 is NOT a clean control for BMA-0041.** Measured on both hosts over the same 10-minute
  window on 2026-08-28: `containment-endpoint-log-loss` fired **20 times on macos26 and 20 times on
  macos27**, two per roughly 60-second cycle with `record_count=1`. macos27 HAS its observation
  socket and macos26 does not, so **the socket is not the discriminator** and the wave 75 framing of
  macos26-as-reproduction against macos27-as-control is wrong for this defect. It remains a valid
  control for install state. The consequence for the live proof: seeing the socket appear after a
  reinstall proves nothing about log loss. Compare before-and-after occurrence counts on the SAME
  host over comparable windows.
- **The uninstaller is CONVERGENT but reports failure on every run that does work.** Measured on
  macos26 on 2026-08-28 across three consecutive runs: run 1 deleted the service user and exited
  **70 silently**; run 2 deleted the group and exited **70 silently** with an identical log line;
  run 3 had nothing left to do and exited **0**. Each 70 came from `verifyAbsent` giving up before
  the deletion became visible across the independent POSIX and OpenDirectory paths - moments later
  both records read as absent. So "exits 70 mid-way and silently no-ops the next install" describes
  an impatient *verification*, not a failed removal. **Do not park a half-uninstalled host as
  unrecoverable: run the uninstaller again.** A fresh install then succeeds first time. BMA-0056's
  AC3 fails on loudness, not safety.
- **A reinstall creates a SECOND active endpoint row.** Uninstall, reinstall and re-enrol leaves the
  old `managed_endpoints` row `active` and adds a new one, so the fleet count drifts upward with
  every lab cycle and an operator picking a hostname cannot tell which row is live. BMC-0168.
- **A freshly installed endpoint never converges while stage has no Brewfile, so it never creates
  its observation socket.** The chain: no Brewfile → `GET /agent/v1/policy/effective` 404s on every
  poll → the daemon maps that to `policyTrustUnavailable` and retries forever →
  `event=convergence-blocked` → no `command-observation.v1.sock` → containment logs have nowhere to
  go and `containment-endpoint-log-loss` fires ~2 per 60s cycle. **This makes BMA-0041's
  installed-runtime proof impossible, and a measured "no improvement" there is NOT evidence the
  repair failed** - a clean 0.3.44 install measured 20 occurrences against the unchanged reference
  host's 20. Whether no-policy is an error or a legitimate converged state is BMA-0069.
- **Take a package digest from the build's own `.sha256` sidecar, never from the upload step's log.**
  A release run logs `SHA256 digest of uploaded artifact`, which is the digest of the whole uploaded
  BUNDLE - the pkg plus its sidecar, provenance and three manifests - not of the `.pkg`. Recording
  it as the package digest makes every later verification of a downloaded package fail and read like
  tampering. This happened to 0.3.44 and reached the ledger, a task and two waves before it was
  caught.
- **"No remaining local delta, so no landing claim" is usually the opposite of what it sounds like.**
  Wave 74's Lane N reported its files had no delta to stash, declined to claim a landing, and asked
  whether to reconstruct the slice. The files had no delta because they were **already committed and
  pushed** - the preflight was on `main` and had already run and passed as the first step of a live
  release dispatch. When a lane reports missing work, `git log -- <path>` and
  `git merge-base --is-ancestor` against the final head **before** anyone rebuilds it. Re-landing work
  that already landed is how a repaired defect gets reverted.

---

## The wave cycle - the assistant's side

The programme runs as waves. Each wave gets a goal file and a launch message, **both written as
files** in this repo's gitignored `codex/`, and returns a run report. "Do the usual", "what's next", a
pasted report or a path to one all mean the same cycle.

**1. Verify every claim. Do not trust the report.** Reports here are reliable on lane outcomes and
have a consistent blind spot on **side effects and scope**. Four checks, every cycle, because each has
already been wrong:

- **Branches and worktrees.** Run the patch-identity sweep yourself rather than accepting the
  adjective. One wave called twelve branches "preserved" when nine were byte-identical duplicates of
  `main`, and never mentioned worktrees at all.
- **Every red CI run on `main` during the wave**, not the one the report names. One wave disclosed
  one; six commits had failed.

  **Verify concurrency at the affected workflow revision before classifying a cancellation.** The
  2026-09-04 Wave 88 investigation found three control-plane cancellations while `ci.yml` used
  `group: ci-${{ github.ref }}` with `cancel-in-progress: true`; later pushes overlapped those runs.
  That is historical evidence, not a permanent description of the current workflow. Inspect the
  actual group, cancellation expression and run chronology. A later push alone does not prove
  cancellation when groups differ or cancellation is disabled. Where the API exposes no cause,
  distinguish a concurrency-supported explanation from an independently confirmed cause and keep
  unresolved cases explicit. Report cancelled runs separately from failures and passes; a cancelled
  affected check still leaves an unresolved proof obligation under the canonical CI rules.
- **Side effects counted, not recalled.** Query live state. A run reports what it *meant* to create.
- **Blockers re-derived against source.** A blocker can be real as stated and still wrong: one wave
  correctly proved a test could not be constructed under the pinned protocol, but the acceptance
  criterion it had been given was the defect, not the protocol. Read the schema, not a summary of it.

  **A blocker citing a fence is the specific case to re-derive every time.** One wave parked work
  reporting the log site was inside a fenced file. True of the *existing* nearby event; false of the
  work itself, which happens in an unfenced file whose initialiser already ended in defaulted
  parameters - so the change would have touched no call site at all. **The lane searched for where
  the nearest similar thing already is, not for where the work belongs**, which is the natural search
  and the wrong one. Ask whether the *work site* is fenced or merely a site that resembles it, and
  check whether a defaulted parameter, a new file or a second construction site routes around it. A
  fence on one file rarely fences a behaviour.

**2. Unblock what only the assistant can** - chiefly building, signing, notarising and deploying
packages. Deploying restarts daemons, which publishes inventory, so record the baseline observation
ids **before** handing over or no change-trigger proof can be distinguished from a restart-trigger
one.

**3. Capture findings durably.** The bar: a future session with no memory of this one reconstructs
everything from the tracker alone.

**4. Correct the assistant's own wrong claims in the durable store**, not just in chat.

**5. Look at screenshots - and check their mtime against the head you are reviewing.** Layout
defects have been found only this way; no gate catches them. But `web/screenshots/` is gitignored and
only rewritten when the capture suite runs, so the images on disk routinely predate the last commits of
the wave that produced them. In wave 43 they were captured two minutes *before* the commit that fixed
the defect they were being used to check, and reading them showed the defect still present. **A
screenshot older than the commit you are assessing is evidence about a tree that no longer exists.**
Compare the file mtime with `git log -1 --format=%cI <sha>` before drawing any conclusion, and regenerate
rather than reasoning from a stale capture. The same staleness is why a lane must regenerate and *look*
after its final commit, not before it.

**Writing that as an acceptance criterion does not work, and this has now failed twice.** Wave 44
carried an explicit AC - "regenerated screenshots are inspected after the final commit" - and ticked
it while the captures on disk predated the final product commit by 23 minutes. An AC phrased as an
*action* is ticked from memory of intending to do it. **Phrase it as a check with an observable
artefact:** "the newest file in `web/screenshots/` has an mtime later than the final product commit,
and the images were inspected". A reviewer can run that; "was inspected" they cannot.

**6. Deliver both artefacts as FILES, always.** Two files, named by the layout in the fan-out
protocol, in the same reply:

```
codex/goal-<date>-wave<N>.md      the goal file
codex/launch-<date>-wave<N>.txt   the launch message, referencing the goal by absolute path
```

Reply with the two absolute paths and a short summary of what changed. **Write the launch message to
its file instead of pasting it into chat, not as well as.** The operator opens the file and copies
from there.

A goal file alone is not the deliverable, and neither is a launch message pasted into chat. The goal
is what survives compaction; the launch message is the pointer to it, and it survives compaction too
only if it is on disk. Never make the operator ask twice.

**This said "the goal file and a launch prompt ... in the same reply, both copy-paste ready" until
2026-09-05, and that wording cost 45 waves.** The nouns were asymmetric, one a file and one a prompt,
and "in the same reply" and "copy-paste ready" both read as chat. `brewmdm-control-plane/codex/`
holds 85 goal files and 32 launch files, and the last launch file written is
`launch-2026-08-19-wave47.txt`. Every wave from 48 onwards shipped a goal file and a chat block.
The assistant-side rule that competed with this one loaded on every turn while this document has to
be opened deliberately, so the ambiguity here resolved the wrong way every single time and nobody
noticed for six weeks.

## Staging rebuild - proven end to end, and the traps in it

**Owner mutations on stage do NOT need a browser.** Every fresh-gated Owner route is reachable from
`brewmdm-app` with a dev-auth session, which removed the browser bottleneck that parked four tasks:

```sh
CRED=$(sudo cat /var/lib/brewmdm/stage/dev-auth/credential)   # host bind mount, never docker exec
curl -c "$JAR" -X POST "$ORIGIN/api/v1/development/session" \
  -H "Authorization: BrewMDM-Dev $CRED" -H 'Content-Type: application/json' \
  -H "Origin: $ORIGIN" -H 'Sec-Fetch-Site: same-origin' -H 'Sec-Fetch-Mode: cors' --data '{}'
CSRF=$(awk '$6=="__Host-brewmdm-csrf"{print $7}' "$JAR")
```

Then send `-b "$JAR"`, `X-CSRF-Token: $CSRF`, `Origin`, `Sec-Fetch-Site: same-origin`,
`Sec-Fetch-Mode: cors` and `Content-Type: application/json`. Never echo the credential.
Per-route quirks that each return a bare 400: `GET /api/v1/brewfiles` refuses ANY `Content-Type`
header; `POST /api/v1/brewfiles/{id}/activate` REQUIRES an `Idempotency-Key` of >=16 visible
characters; `POST /api/v1/device-retirements` requires one too.

**The no-op Brewfile is the standard way to give an endpoint a policy without touching packages.**
An empty fleet policy is what blocks half the board: `brewfiles` empty means
`GET /agent/v1/policy/effective` 404s, the daemon fails closed at `main.swift:246` before it reaches
the observation runtime at line 267, and no inventory is ever submitted. Create a Brewfile whose
`source` is comment lines only, `authoritative:false`, with `targetDeviceId` set to ONE endpoint so
the other stays an untouched reference. A comment-only source parses to zero entries
(`internal/brewfile/brewfile.go:34-52`) and `Compile(false)` yields `admission:open` with empty
`required`/`allowed`, so nothing is installed or removed. Setting `authoritative:true` switches
admission to `allowlist` and would let the agent REMOVE packages - do not use it for an unblock.

**Retire, then re-enrol, is the supported recovery for a host whose name is taken.** Proven end to
end on macos27, 2026-08-29. A reinstalled endpoint enrols fresh (its state directory carries no
binding), the claim is approved normally - the conflict check lives in claim COMPLETION, not approval -
and `POST /agent/v1/enrollment/complete` is then refused with no new row created. Retire the stale
row through `POST /api/v1/device-retirements`, and the next claim completes. The endpoint loops
`enrollment-refused cause=enrollment-retryable-completion` every ~5s in the meantime and NOTHING says
the name is the problem (BMC-0171), so recognise the symptom from this paragraph rather than expecting
a diagnostic.

**Assigning the policy is not enough on its own: the daemon must be restarted.** The startup failure
is terminal - `main.swift:246` sets `.failedClosed` and returns, so nothing re-attempts. macos26 sat
on 200 responses for six minutes and changed nothing; `sudo launchctl kickstart -k
system/uk.brewmdm.daemon` bound the socket within 45 seconds.

Deploying a schema-bearing commit is an ordinary deploy: the new image walks its migration steps at
startup, keeps custody and both enrolments, and costs no re-enrolment. Verify the ledger and the
retained identities afterwards instead of budgeting forty minutes for a rebuild. **A full drop and
load remains standing authorised - do it and report it; never ask, and never flag it as a risk - but
it is no longer what a schema change means.**

### A custody-bearing stage rebuild (Rob, 2026-09-06)

Stage now holds an Apple-issued push identity in `mdm_push_custody` and real MDM enrolments, and the
pre-v1 schema guard still refuses anything but an empty database or the exact digest. Rob's
decision: **a wave batches every schema change it carries and rebuilds stage once, at the end of its
source work, not per lane.** The rebuild is: stop the app container, count `mdm_push_custody` and
record it, drop and recreate `brewmdm`, restore CONNECT to both application roles, deploy, then move
the stage push key by path exactly as "A successful `bao login` is Rob's approval" shapes it and run
`mdm-import-push`, then re-enrol the two lab agents, then re-enrol the lab Mac into MDM through
peekaboo (the corrected GUI bullet above). For stage, the OpenBao escrow at
`secret/brewmdm/stage/mdm-push` IS the custody export and a successful `mdm-import-push` replay that
loads the same certificate and topic IS the verification the custody runbook asks for; the
environments runbook and `docs/mdm-push-custody.md` say so. **Every goal and every report names the
rebuild and the MDM re-enrolment as a line item**, because each one costs a real device enrolment
and Rob asked to be reminded of that on main every time. **Wave 98 landed the forward-migration
ledger, so this whole procedure is now the exception rather than the schema-change route** - it
applies to a deliberate rebuild, not to carrying a schema change to stage.

**STOP THE CONTROL PLANE BEFORE YOU DROP, or the drop silently undoes itself - 2026-08-24.** The
running container reconnects to the recreated database and re-applies *its own* schema within
seconds. Wave 63's rebuild dropped while the old image was still up, and the new deploy then failed
`pre-v1 schema digest mismatch` against a database that had just been repopulated at the OLD digest,
which reads exactly like a bad image or a bad drop. `docker stop brewmdm-<env>-control-plane` first,
then drop and recreate, then deploy. Confirm the row afterwards: `public.brewmdm_schema_state` must
hold the digest in `db/schema/schema.sha256`, not merely be non-empty.

**The object names, verified live rather than recited.** There is no `brewmdm_internal`. It is the
database **`brewmdm`**, schema `public` only, on container `brewmdm-stage-postgres-1` on host
`brewmdm-db`; the app host is `brewmdm-app`. **There is no `postgres` role** - both `sudo -u postgres`
and `psql -U postgres` fail. The owner and superuser role is `brewmdm`; `brewmdm_app` and
`brewmdm_delivery` are the application roles. **`DROP DATABASE` destroys the per-database `CONNECT`
grants and roles are cluster-level, so re-`GRANT CONNECT ON DATABASE brewmdm` to `brewmdm_app` and
`brewmdm_delivery` after recreating** - `deploy/postgres/init/00-application-role.sh` is the
authority on what the app expects, and it only runs on a first-time bootstrap.

### Deploying to staging is standing authorised, and so is breaking it (Rob, 2026-08-14)

**Deploy to staging at any time, for any valid reason, without asking.** Staging is destroyable by
design; that is what it is for. A wave does not need deploy authority written into its goal, and an
overnight run does not need to wait until morning to prove live behaviour.

**The obligation attached to that authority is fix-forward, and it is the whole point of it.** If a
deploy breaks staging, you own getting it working again before you stop, because a broken staging
blocks every later run - including work nobody has queued yet. Do not leave it broken and report it
as a finding; that converts your problem into everyone else's.

**Rollback or restore-from-backup only when you have exhausted every fix-forward avenue.** Not when
fixing forward looks slow, not when the cause is unclear - exhausted. Reverting is the last resort
here, not the safe default, and reaching for it early is how a fixable stage stays broken.

The normal route is the reconcile model in `brewmdm/environments`: edit
`deploy/control-plane/releases/<env>.env`, commit it, `just deploy stage`, `just verify stage`.
**Those are `just` recipes, not `make` targets - corrected 2026-08-30**; the repo completed its
task-surface migration and `make deploy ENV=stage` no longer exists. `just latest` prints the newest
candidate the registry actually has, and only a commit CI has published an image for is accepted.
The release file takes a full 40-character SHA - a short SHA, tag or branch name is refused, because
the coordinate is pinned to a registry digest. There is deliberately no way to pass a commit on the
command line. **Never build locally and pipe an image over ssh - that path is deleted.** **Never
hand-edit `/etc/brewmdm/stage/runtime.env`.**

**`just deploy stage` is a `[confirm]` recipe and `environments/AGENTS.md` forbids `--yes` and
`JUST_YES=1`.** Without a TTY it refuses with `error: recipe 'apply' was not confirmed` - so a
harness that cannot answer the prompt can commit the pin and then *cannot* reconcile, which leaves
the declared and running commits disagreeing and `just verify stage` reporting DRIFT. That is worse
than not having started, because the repository now claims a state the host does not have. **Confirm
you can actually satisfy the prompt before you commit the pin**; if you cannot, say so in the report
with the exact command left to run, and do not leave the drift unmentioned.

**A tool-calling harness CAN satisfy it, via `expect` - verified 2026-09-03, and this closes a gap
that had waves treating a stage deploy as unreachable.** `expect` allocates a real pty and answers
the prompt the way an operator does, so it is neither `--yes` nor `JUST_YES=1` and does not touch the
prohibition on those two:

```
expect -c 'set timeout 900
spawn just deploy stage
expect "Continue?"
send "y\r"
expect eof'
```

Redirecting stdin does not work, and neither does `script`: `just` reads the confirmation from the
terminal, so `echo y | just deploy stage` and `printf 'y\n' | script -q /dev/null just deploy stage`
both still fail with `recipe 'apply' was not confirmed`. Only the pty-plus-send form works. Prove it
against a throwaway `[confirm]` recipe in a scratch justfile before relying on it, never against the
real deploy.

**A commit is only deployed if the image label says so.** `just verify stage` compares the pin
against the running host and is the check that matters; `release.coordinate` has named a commit five
behind the running container.

**Getting the image onto the host.** CI publishes to GHCR as `main-<7char>`, so building locally is
usually wasted work - but the fetch script **cannot pull from the staging host**: verified, neither
account there has any Docker registry auth at all, so it fails `unauthorized`. Route it through the
Mac, which is already authenticated, and **do not provision a registry credential onto the staging
host to avoid this**.

**The multi-arch index trap applies on the Mac too.** `docker pull --platform` and `docker tag` both
leave you holding the *index*, whose `docker image inspect` reports empty `.Os`, empty `.Architecture`
and no labels - and the deploy script reads exactly those three fields and refuses. **Resolve the
`linux/amd64` child manifest and pull it BY DIGEST**; that is what materialises a real
single-platform image. Verify before shipping: `.Os`/`.Architecture` must read `linux amd64`, and the
`org.opencontainers.image.revision` label must equal the commit.

**`release.coordinate` LIES about what is deployed.** It once named a commit five behind the running
container. It is written by the deploy script and does not self-heal when a deploy takes another
route. **The image label is authoritative**, not the coordinate file.

**The `unavailable` crash loop is a stale credential, not a code fault.** A dev-auth credential file
opened `O_EXCL` that no shutdown path removed. **Pre-empt it: after dropping the database and BEFORE
deploying, move the credential aside.** Once the database is gone the credential is stale by
definition, so waiting for the crash loop to tell you costs a whole deploy cycle for nothing. The
error is deliberately opaque; a one-line patched diagnostic image is how you read it. The
`credential.orphaned-*` siblings accumulating beside it are inert residue.

**Re-enrolment specifics.** Bootout the daemon, remove the enrolment binding and policy trust state
plus their `.tmp`/`.lock` siblings, bootstrap, approve the claim. A daemon whose binding points at
dropped rows parks **forever** at `enrollment-refused cause=session-terminal` - the custodian only
mints sessions against the stored binding and enrols fresh solely when the binding file is absent, so
no amount of waiting or claim approval recovers it without removing the binding first. The PATH shim
re-activates without a release: `sudo "/Library/Application Support/BrewMDM/brewmdm-install-lifecycle"
install` runs reconcile and rewrites `paths.d/00-brewmdm` - do it **before** the daemon restart,
because user-origin status is read once at daemon startup. **Claims expire in 10 minutes and a
restart mints a new one, so always approve the newest claim by `createdAt`** - a stale claim sitting
in the queue is how you approve the wrong one. **Activate the policy BEFORE expecting convergence**:
enrolling into a policy-less instance wedges both endpoints on `policy-trust-unavailable` until the
daemon is restarted after a baseline exists. A drop orphans the previous endpoint IDs, so any endpoint
ID from an earlier wave's notes is stale.

**An abandoned re-enrolment leaves the endpoint worse than untouched, and "no new binding" is not the
same as "clean" - 2026-08-19.** Wave 47 dropped the stage database and did not finish re-enrolling,
reporting that neither guest had `enrollment-binding.v3`. True, and it read as a clean slate. What
both guests actually held was a **stale `enrollment-binding.v2` from before the drop**, with the
daemon still running (`runs = 1`, never exited) against a database that no longer knows either
endpoint, and `policy-trust-state.v2` already gone. Check for the *legacy* binding names as well as
the current one, and **read the version out of source rather than out of this paragraph** -
`BrewMDMEnrollmentBindingStore.swift` names it. As of 2026-08-24 it writes **`enrollment-binding.v4`**
with `.v3`, `.v2` and `.v1` as legacy, so an absent v3 says nothing about v4 or v2. That is the same
trap one version later: wave 63 found live `enrollment-binding.v4` on both guests while this document
still said v3 was current, and clearing only the documented set would have left a binding pointing at
dropped rows on an endpoint that reads as clean. If a run cannot
finish a re-enrolment, remove the binding and trust state anyway so the next run starts from nothing
rather than from a binding that points at dropped rows.

## Things already true here that get re-derived otherwise

- `device_homebrew_inventory_current_packages.facts` is jsonb holding the whole package record -
  including `installed[].installedOnRequest`, which is on the wire, already stored, and queried by
  nothing.
- **"No dependency edges exist anywhere" was WRONG - corrected 2026-08-17.**
  `db/schema/105_dependency_edges.sql` defines observation, head and current-projection tables, and
  `internal/dependencyedge/service.go` ingests the protocol document into them. These are endpoint
  observations of declared and installed edges; they are retention or demand evidence, not
  upstream-authoritative dependency closure for mirror materialisation.
- **"No device facts exist" was WRONG - corrected 2026-08-17.** The claim was attractive because
  `db/schema/81_device_metadata.sql` really *is* custodian assignments and operator notes only, and
  reading that file confirms the belief. But device facts are a **different** schema and they are
  fully wired: `db/schema/102_device_facts.sql` defines `device_fact_observations` and
  `device_fact_heads`, `internal/devicefacts/service.go` implements the service, and it is consumed by
  `internal/groups/dynamic.go`, `internal/ownerread/service.go` and `internal/export/export.go`. Facts
  are stored as `jsonb`, so there are no per-platform columns. A lane planning off the old wording
  budgets for building something already built. The enrolment half of the old claim stands: the
  enrolment schemas carry no facts.
- Schema is applied **whole** on an empty database and compared against a digest; an existing
  database at a known prior digest is walked forward through the immutable `db/migrations` chain
  instead. A changed `db/schema` file therefore needs a matching migration step. `db/schema` numbers
  are an append-only registry for concatenation order: pre-assign them in the goal, and a lane
  wanting a different one stops and says so. The same holds for `db/migrations` ids, which are
  additionally immutable once pushed.
- **Owner API header contracts**, each of which returns a bare 400 or 401 with no explanation: every
  owner route needs a double-submit `X-CSRF-Token` equal to the `__Host-brewmdm-csrf` cookie
  **including on GET**; the enrolment claim *list* route rejects any request carrying a
  `Content-Type` header at all; enrolment routes require `Idempotency-Key` of **≥16 characters** while
  owner endpoint-update routes **reject** it entirely.
  - **Two adjacent Owner mutation routes have OPPOSITE `Idempotency-Key` requirements, and both fail
    identically - found 2026-08-30.** `POST /api/v1/device-groups` **requires** it
    (`device_group_routes.go`, `exactNonEmptyVisibleHeader`); `POST /api/v1/endpoint-secrets`
    **rejects** it (`endpoint_secret_routes.go`, `validOwnerMutation`). Both return the same bare
    `{"error":"invalid-request"}` 400 naming neither the header nor the direction, so the failure is
    indistinguishable from a malformed body. **Read the route's own validator before composing any
    Owner mutation** - the pattern is not inferable from a sibling route, and guessing costs a
    round-trip each way.
- Policy activation requires the `required` array; omitting it returns a bare
  `{"error":"invalid-request"}`.
- Guessing a column name has cost time twice. Introspect `information_schema.columns` instead.
- **A stage 5xx's `cause` string is not its cause.** The owner routes map every error that is
  not Invalid/Forbidden to `unavailable` and write no log line - `notification_routes.failure()`
  is the pattern. Wave 68 diagnosed a sink-creation 503 as a cipher failure from source reading
  alone; the Postgres log on `brewmdm-db` held the truth (an SQL type error in the INSERT). Before
  writing any diagnosis of a stage 5xx: `docker logs brewmdm-stage-postgres-1 --since <window> |
  grep -E 'ERROR|STATEMENT'`, then source.
- **SSO-established Owners CAN approve and reject enrolment claims since BMC-0154 landed at
  control-plane `15e3429` (2026-08-27, SECURITY ALLOW, proven live as SSO Owner).** An OIDC-fresh
  session inside its freshness window steps up ONLY `ApproveDeviceEnrollment` for Owners
  (`authz.AllowsOIDCFreshAuthentication`); it is not a general passkey substitute. The
  development-session path remains the API route for scripts: mint it **on the staging host** -
  `POST /api/v1/development/session` with `Authorization: BrewMDM-Dev <credential>` as a header
  (the body form returns 401), the exact `Origin`, `Sec-Fetch-Site: same-origin`,
  `Sec-Fetch-Mode: cors`, `Content-Type: application/json` and body `{}`; then the csrf cookie
  value as `X-CSRF-Token` on every call. The credential never leaves the host and never appears in
  a note.
- **Rendered console proof does NOT need a human, and does not need the credential to move -
  solved 2026-08-30 after three waves parked on it.** The blocker was always stated as "transmitting
  the stage development credential needs action-time confirmation an unattended run cannot give".
  The resolution is that the credential never has to leave the staging host at all:

  1. Mint the dev-auth session **on `brewmdm-app`** with the recipe above, reading the credential
     from `/var/lib/brewmdm/stage/dev-auth/credential`.
  2. Take only the two `__Host-brewmdm-*` cookies out of the cookie jar, straight into a file -
     `awk '$6 ~ /^__Host-brewmdm-/ {print $6"="$7}'`. An expiring session token moves; the durable
     credential does not, and is never echoed.
  3. Drive headless Chromium from `control-plane/web` with `playwright` (already installed, with its
     browsers): `ctx.addCookies()` for domain `brewmdm-app.saga-turtle.ts.net`, path `/`,
     `secure: true`, then navigate and assert on `innerText`.

  **Import it by absolute path from `web/node_modules/playwright/index.js` and destructure the
  default export** - it is CommonJS, so `import { chromium }` fails, and a script outside `web/`
  cannot resolve the bare specifier. Screenshots are durable evidence a manual click-through does not
  produce. This closed BMC-0158 AC4 the day it was written.

  **A page that renders is not a page without errors.** Attach a `response` listener for any
  `/api/v1/` status >= 400 and a `pageerror` listener, and report both - several stage routes render
  a complete layout while one panel has failed. Sweeping all 35 routes from
  `web/src/app/route-manifest.ts` this way is cheap and has already found two live defects nobody
  had noticed.

  What still parks: anything needing a real form submission, a TCC prompt, or a human at the
  keyboard. Say so with the exact steps rather than approximating it.
- **An unattended run has at most ONE signed-in browser, and console lanes that do not share it
  park.** Wave 70's Lane J proved BMC-0154 through the signed-in Chrome integration while Lanes B
  and D ran in an unauthenticated browser instance where SSO could not complete, and parked every
  browser proof. Before commissioning console lanes, establish the Owner browser session once and
  route every browser proof through that one session (serialise them), or sign in inside the lane
  and prove it with a 200 on an owner GET before starting.
- **A signing slot's GitHub runner stays ONLINE without the tailnet, so it keeps taking release jobs it cannot finish.** Wave 72 burned both authorised Release A dispatches this way: macmini's Tailscale network extension had died (exit -9) while its runner registration stayed online, so each dispatch passed the full repository gate and then failed at `curl (7)` to `openbao.saga-turtle.ts.net:443`. OpenBao was up and unsealed throughout - **a curl 7 from a release job is a runner-side tailnet failure until proven otherwise; check `tailscale status` on the runner named in the job log before blaming OpenBao, within the run's host authority.** At the time, three slots carried `brewmdm-signing` (`mbp14-1`, `mbp14-2`, `macmini-1`), and macmini signing was legitimate and proven on 2026-08-23. **Present-state correction, 2026-09-30:** Rob erased macmini for the ADE lab and removed its GitHub registration; signing now uses `mbp14-1` and `mbp14-2` only. Do not restore macmini's runner or signing label to repair capacity. For an authorised tailnet repair on a current signing host, preserve existing preferences with `tailscale up` - **never `--reset`**, which discards `--accept-routes` and exit-node settings.
- **A schema-bearing deploy invalidates the established Owner browser session.** Wave 72 established the development-credential session correctly, then the standing-authorised rebuild regenerated the credential and signed the tab out, parking every console lane a second wave running. Order the run so schema work happens BEFORE the session is established, or budget an explicit re-establishment after it.
- **An SSO browser session cannot perform ANY fresh-gated mutation - by design, not a bug (wave 71,
  re-derived from source).** Every mutation behind `auth.RequireFreshSessionCapability` with a
  capability other than `ApproveDeviceEnrollment` - Brewfile create, operations create/cancel,
  commands, vetted commands, device revoke, access mutate, mirror-assignment policy activate -
  returns 403 to an OIDC session (`internal/authz/authz.go` `AllowsOIDCFreshAuthentication`).
  Wave 71 burned a park on this as a suspected authorization bug. **For mutation proofs, establish
  the ONE Owner browser session with the console's development-credential sign-in** (dev sessions
  retain full fresh-credential capability rules, `internal/auth/capability_authority.go`); the
  credential is read on the staging host and pasted via clipboard, never typed into a note. SSO
  remains correct for reads and claim approval.
- **`command_analytics_user_origin_statuses` is the live truth for the PATH shim's state**, per
  endpoint, refreshed every 300 s by the daemon. Read it before reasoning from the endpoint's
  marker file: wave 68's macos26 carried marker `available` while the daemon was reporting
  `shim-invalid`, because the daemon evaluates the marker and its assets once at startup.
- **On an unenrolled endpoint the observation socket is structurally unreachable - proven 2026-08-26.**
  `main.swift` creates the observation runtime only *after* policy convergence succeeds, so a daemon
  parked on enrolment failure never attempts the bind, emits no `command-observation-socket-bind-failed`
  event, and its socket absence proves nothing about the shim. Wave 69 read exactly this as a failed
  shim repair: the stage drop had orphaned macos26's endpoint, and once re-enrolled the same installed
  0.3.38 package bound the socket (0666 `brewmdm:brewmdm`), accepted a datagram, and flipped the stage
  status row to `available` with no code change. Sequence every daemon-dependent proof - socket,
  inventory, doctor - **after** enrolment is proven, and never diagnose agent code from an endpoint
  whose enrolment is refused.
- **APFS `st_dev` is not reboot-stable; the inode is (BMA-0056, wave 70).** `/opt/homebrew`'s
  device id changed across a reboot (`16777234`→`16777232`) while the root inode held, which is
  what makes the uninstaller exit 70. Do not fix it by matching inode alone - a different volume
  mounted at the same prefix can carry the same inode; the review BLOCKed that shape. Any identity
  check on an installed prefix needs a reboot-stable volume identity (`ATTR_VOL_UUID`), not
  `st_dev` or `statfs` `f_fsid`.
- **User-origin counters reach stage only after enrolment AND several 300 s cycles; `accepted_at`
  on the status row does not advance for an unchanged status.** Read
  `command_analytics_user_origin_counters`/`_windows` for delivery proof, never the timestamp.
- **Local checkout directories were renamed to match their GitHub repository names on 2026-08-19.**
  `~/repos/brewmdm/brewmdm-control-plane`, `-macos-agent`, `-protocol`, `-environments`, `-website`.
  The long-standing warning that the directory name is NOT the repository name is retired; the obvious
  inference is now correct. **`m7kni/.github` is the deliberate exception, and it sits at
  `~/repos/m7kni-github`, outside the `brewmdm/` tree** - it is an org-wide repository, not a BrewMDM
  one, and `.github/` locally would be hidden from `ls` and skipped by `rg`'s default dot-directory
  exclusion - so do not "finish the job". A stale path now fails loudly rather than silently
  redirecting, because the directory is simply absent.
- **A plain stop/start of a staging VM does NOT rotate its SSH host key - proven 2026-08-19**, twice
  in a row on VM 120. What rotates the key is `cc_ssh` deleting and regenerating `/etc/ssh/ssh_host_*`
  when cloud-init decides it is looking at a **new instance**; the restart was never the trigger. The
  key a tailnet client is offered is byte-identical to `/etc/ssh/ssh_host_ed25519_key.pub` and
  `tailscale status` reports `SSH_HostKeys: None`, so this is the **system sshd** key and Tailscale is
  only the transport - a fact worth holding because the task that chased it is named after Tailscale.
  The clean evidence is the **file mtime** on `/etc/ssh/ssh_host_*`: it survives anything written to
  the journal afterwards. The out-of-band rotation procedure is
  `control-plane/docs/runbooks/environment-host-key-rotation.md`.
- **`qm cloudinit dump <vmid> meta` does not report the instance-id the guest will adopt.** It read
  `a55c8f43…` before, between and after two restarts while the guest held `cb078dc1…` throughout. It
  looks exactly like a pending identity that the next boot will take, and a confident prediction was
  made from it and was wrong. Relatedly, Proxmox logs `generating cloud-init ISO` on every `qm start`;
  that is about the drive, not the guest, and does not mean cloud-init will rerun.
- **Do not grep a guest's boot journal for evidence over a Tailscale SSH session.** `tailscaled` logs
  the full remote command into that same journal, so a `grep` matches its own invocation and every
  count comes back inflated - including counts of the very lines you are trying to prove absent. Two
  readings were contaminated this way before switching to file mtimes. Writing the pattern as
  `cach[e] invalid` does not save you either, once an earlier uncloaked command is already in the log.

## Environment

- Staging is two aliases over direct SSH - `brewmdm-app` runs the control plane and Traefik,
  `brewmdm-db` runs PostgreSQL - both in containers, with the database **`brewmdm`** (there is no
  `brewmdm_internal`). Aliases are in the ssh config.
- **The lab VMs run US Pacific local time**, so log timestamps are UTC-7. Not a clock fault.
- **On `oli`, Proxmox shares ONE id space between containers and VMs.** A `pct create` for an id
  already held by a VM is refused before any mutation, and the refusal reads like a quota or
  template fault rather than a collision. Wave 47 lost a container slot to this: it tried CT 110
  while VM 110 (`opnsense-nightly-peer`) already existed. Take the next free id from **both**
  `pct list` and `qm list`, never from `pct list` alone.
- **Do not pin a lab guest's IP address anywhere.** They are DHCP-assigned on `mbp14`'s internal
  network and they move: `macos26`/`macos27` were `192.168.64.5`/`.4` and are now `.6`/`.7`. Four
  `control-plane` runbooks pinned the old pair and `docs/runbooks/device-smoke-loop.sh` was
  *actively broken* by it, dialling an address that is no longer the guest. Resolve the address with
  `ssh -G <alias>` - the ssh config is the source of truth - and let `HostKeyAlias` be the anchor,
  since it is the half of the pair that cannot rot and it makes a wrong host fail closed. Fixed in
  `control-plane` 7bc1b3c.
- Signing material and CI secrets are referenced **by path** only, and the secret store is
  tailnet-only. Policy and role always share a name; roles bind the self-hosted runner environment and
  `refs/heads/main`, so a GitHub-hosted job is rejected **at login**.
- **GitHub-hosted runners are not used in this org at all.** The self-hosted runners are org-scoped,
  and the signing keychain each release creates lives in `$RUNNER_TEMP`, so the cleanup step is
  load-bearing rather than hygiene - the hosts persist between jobs.
- **"THE self-hosted runner runs as a dedicated service account, so a signing keychain never touches a login keychain" WAS WRONG - corrected 2026-08-19.** That singular statement was only true of mbp14. The pool then included mbp14, macmini and gfmbp Tart VM runners; only mbp14 had the signing prerequisites described by that incident, including the dedicated service account and Apple G2 intermediate in its System keychain. On another member, `find-identity` could find the imported certificate while `codesign` still could not use it. Two releases failed that way on 2026-08-19. macmini later became a legitimate signing host, as proven on 2026-08-23; the August failure record is not a present-day host inventory.
  - **Present-state correction, 2026-09-30:** the shared `macos-pool` allocation is four slots - `mbp14-1`, `mbp14-2`, `mbp14-3` and `gfmbpvm1-1` - plus the separate dedicated `mbp14-portie` runner. Actual registered and online capacity must be observed at preflight; the allocation is not proof that all four slots are available. `release-package.yml` targets `brewmdm-signing`, carried by `mbp14-1` and `mbp14-2` only. `macos-mbp14` retains its historical group/pool name but no longer includes macmini. Rob erased macmini for repeated ADE testing and removed its GitHub registration; it is neither shared capacity nor a signing fallback.
  - **GitHub's OIDC claims carry no runner identity**, so OpenBao cannot tell one self-hosted host
    from another and never could. What it CAN bind is the workflow: the `brewmdm-macos-agent` and
    `brewmdm-macos-agent-production` roles on the `gha/` JWT mount now bind
    `workflow_ref` to `release-package.yml@refs/heads/main` alongside `ref`, `repository_id`,
    `repository_owner_id` and `runner_environment`. Before that, any workflow in the repo on `main`
    on any self-hosted runner could mint the signing material. **The mount is `gha/`, not `jwt/`** -
    a read against `auth/jwt/role/...` returns 404 and looks like a missing role.
- **The macos-agent gate needs a protocol tree AT the pin, and `protocol`'s `main` is past it.**
  `Scripts/check.sh` reads `BREWMDM_PROTOCOL_ROOT`; both callers resolve it through
  `Scripts/resolve-protocol-root.sh`, which accepts a git checkout only when its HEAD equals the
  pinned revision. The standard path is a detached worktree of `brewmdm-protocol` at the pin -
  `git -C ~/repos/brewmdm/brewmdm-protocol worktree add --detach /private/tmp/<name> <pin>` -
  exported as `BREWMDM_PROTOCOL_ROOT`; the sibling checkout's `main` never satisfies it. The
  ignored `.private-dependencies/protocol-<rev>` mirrors inside macos-agent belong to the release
  workflow: do not create, delete or tidy one during a wave.
- macOS `bash` is 3.2 and **caches hashed command paths**, returning 127 after a binary is deleted
  until `hash -r`; `zsh` re-resolves. Reproduced directly.

## What adopting the tracker changed, and what it did not

The loop contract is harness-generic and predates this board, so it describes a goal file that
enumerates the work. Three things changed when this project moved onto Backlog.md, and **only** these
three:

1. **The goal file stops enumerating the work.** The queue is a `backlog task list --plain` query per
   repository the wave touches, filtered by status. One source of truth for what is left, and it
   survives the run instead of sitting in a file nobody opens again.

   **Do NOT filter it with `-m <wave>`. That flag does closest-match fuzzy filtering, and no wave
   milestone exists.** This document said `-m <wave> -s "To Do"` for many waves and it could never
   have worked. Verified 2026-08-29 across all six boards: the `milestone:` field only ever holds
   `m-0`..`m-4` plus the historical `wave36`, `wave38`, `wave39`, `wave40`. Asking for `wave79`
   returns a **non-empty list of unrelated wave39 and wave40 tasks** rather than nothing, so the
   failure reads as a populated queue and a wave can commission the wrong work believing it read the
   board. Wave numbers live in task notes as free text and in `labels:`, never in `milestone:`.
   Filter on status, or on a real label, and confirm any `-m` result against
   `grep -h '^milestone:' backlog/tasks/*.md`.
2. **Acceptance criteria move into the task.** The goal stops restating them; a lane reads its own
   contract with `backlog task view <id> --plain`.
3. **The run-end report stops being a file.** Task state is the record. The run's closing message is
   a short covering note to the terminal.

**The goal file itself does not go away, and it is still a file rather than a chat message.** It
carries everything that is about *this run* rather than about a work item, none of which belongs on a
task: the run contract and mode, the independently verified starting state with exact heads and CI
run ids, the lane table with routing and **file ownership**, lane dependencies, seams frozen for this
run only, the cut order under time pressure, and the stop rules. The reason it must be a file is
unchanged by the tracker: the file is the binding source for targeted recovery through the current-state
record. A context transition does not require a whole-goal reread.

## Run-end against this tracker

The tracker is the record, so the run-end report is not a file any more.

- Landed work is `Done` with the SHA in its final summary. Finalize in **one call** -
  `backlog task edit <id> --check-ac 1 --check-ac 2 -s Done` - so an interrupted run cannot leave
  finished work looking unfinished.
- Parked work is `Parked` with a **concrete resume boundary**. "Blocked" without one is a stop
  condition wearing a safety label.
- Untouched work is self-evidently still `To Do`. Discovered work is a new task.
- The run's closing message is a covering note: **what did this run learn that no single task
  captures**. Nothing durable may live only there.
- **Never use bare `--notes` or `--plan`** - they silently replace the whole section and destroy
  another session's writes at exit 0. Use `--append-notes` and `--append-plan`. The `PreToolUse` hook
  in `.claude/hooks/` denies the unsafe forms rather than trusting anyone to remember.
- **Never hand-edit task, draft, doc, decision or milestone markdown.** Section boundaries are
  HTML-comment markers; break one and the section is silently dropped at exit 0, still in the file but
  invisible to the CLI, until the next write destroys it for real. There is no repair command.
  `backlog/config.yml` is the one file edited by hand.
- Waves span three repositories, so the queue is one `backlog task list --plain` per repo, not one
  query. **Not filtered by `-m <wave>`** - see the fuzzy-match trap above; there is no wave milestone.

### The decisions block has a required shape

Every decision the run needs from the operator gets: a number, the concrete options, **a
recommendation**, and **what happens if he does not answer**. Close the block with a single
copy-pasteable line so the whole set can be answered in one message:

```text
W3 park; W6 park; 63 park; 64 park; 67 materialized; 70 keep partial; 69 park remediation
```

Without that line he answers in prose and something gets missed. **A decision you were able to take
yourself is not a decision needed from him** - padding the block with choices the goal's design
authority already covered makes the two real ones harder to find.

### Three report rules that exist because reports got them wrong

- **Enumerate side effects by counting, not by recalling.** A run reports what it *meant* to create
  and silently omits what it actually created. One run reported two enrolled devices; the database
  held four.
- **Disclose every occurrence, not the notable one.** One report named a single red CI run on `main`;
  six commits had failed during that wave. Nothing was hidden deliberately and everything was fixed
  forward within minutes - but the operator finished reading believing something false, and had to
  re-derive the truth himself. State the full set and let its size speak for itself.
- **Cite a revision by the commit that carries the contract, never by the head at report time.** Wave
  81 told BMC-0141 that protocol `ee8c1bf` "contains the canonical v3 assignment and P-256 signed
  application-receipt path". It contains neither - it is BMP-0024's dependency-policy diagnostics fix
  and touches no schema. The contract is in `16a4bfb`, which both consumers were already correctly
  pinned to, with no protocol contract change between it and head. The report reached for whatever
  protocol head was when it wrote the sentence.

  This fails in the expensive direction. A citation that points at a *missing* commit fails loudly;
  one that points at a real but unrelated commit reads as authoritative, and the next wave opens it,
  finds no schema, and concludes the contract was never cut - then re-cuts a revision that already
  exists and repins away from a pin that was already correct. Before writing "revision X contains Y",
  run `git show --stat X` and see Y in the file list. If a repin is claimed, prove it from the
  consumer's own pin (`go.mod`, `Package.swift`, `Package.resolved`), not from the protocol log.

## A lane that stops must prove the stop is real

False-pass traps have their own section above. This is the opposite failure and it is currently more
expensive: a lane stops at a signal its own board already documents as benign, and a whole objective
is reported unprovable.

Wave 81 ran the macos27 lifecycle probe, hit `stage=service-account-removal error=readbackFailed`,
stopped, and reported that no new criterion could be checked across the five-task installed-host
conformance set. BMA-0056's own wave 80 closing proof records both consecutive uninstalls exiting 70
at exactly that stage, records that the deletion committed anyway, and concludes in as many words
that "the exit code remains an impatient verification signal, not a permanent lifecycle wedge". The
uninstaller is convergent and idempotent; it reports failure on every run that actually does work.

So the wave parked sixteen open criteria behind a known-benign exit code, and the queue then read as
though the conformance set were blocked on the release path. It was not. Only two of those sixteen
need a fresh package at all; the rest are read-only probes, reversible test-record round-trips and
controlled metadata-corruption-and-restore against the already-installed agent.

**Before a lane stops on a failure signature, grep the boards for that signature.** If a Done task
documents it as expected, it is not a stop. If the objective has other criteria that do not depend on
the thing that failed, exercise those and report the partial. A lane reporting "none of this was
provable" when most of it was is a worse outcome than a lane that fails one criterion loudly, because
the operator plans the next wave around a blocker that does not exist.

## Probe the thing you actually need, not the handshake in front of it

Wave 82 could not deploy: `just latest` reported no published image even though CI had published it
and `docker manifest inspect` could read it. The report recorded three status codes - two 403s and a
401 - and filed the blocker. The diagnosis was right, but the shape of the failure is worth keeping,
because the obvious probe returns success.

The operator token's scopes are `gist, read:org, repo`. There is no `read:packages`. Asking GHCR's
token endpoint for a pull-scoped bearer with that token returns **200** and issues a real 56-character
token. GHCR always issues one; it simply grants it no rights. Only fetching the manifest with that
bearer returns **403**.

So "can this credential reach the registry" answered at the token endpoint is a false green. The same
shape recurs everywhere in this project: a socket file that is not a listener, a `readyz` that returns
before a dependency is reachable, an `ON CONFLICT DO NOTHING` that reports success having written
nothing, a `kubeconform` run that validates nothing and passes.

**Probe the operation the work depends on, with the credential the work will use, and read the body -
not the handshake, the discovery call, or the presence of a file.** When you report a status code,
say which request produced it; "403 from GHCR" and "403 fetching the manifest with the issued bearer"
send the next wave to different places.
