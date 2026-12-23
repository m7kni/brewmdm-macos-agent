# Custom-attribute and admin script execution

## Status and boundary

This is the design for script-based custom attributes
([macos-agent#90](https://github.com/m7kni/brewmdm-macos-agent/issues/90)) and
admin scripts
([macos-agent#288](https://github.com/m7kni/brewmdm-macos-agent/issues/288)).
The daemon on `main` runs both purposes, each as the service account. The two
purposes share a runtime and an authority, not a destination for their results.
The whole path has not yet been proved on a Mac against a server: see
[Evidence before release](#evidence-before-release).

The agent reads the [script authority contract](https://github.com/m7kni/brewmdm-protocol/blob/main/docs/protocol-batch-2026-12-16-script-authority.md):
managed script v3 entries in signed effective policy v11 or v12, negotiated
with `managed-scripts-reader/v3`. There is no new signing purpose. On its device
session the daemon offers the v10 reader set, whose policy is v12, and falls
back to the v9 set, whose policy is v11, when the server cannot use v10. Only
the daemon's periodic convergence refresh runs due entries, after script
readiness and the delivery of any pending result have succeeded. It reads the
original signed bytes of that online policy response, runs the due entries
through the containment coordinator and reports each run on the authenticated
result route.

## One non-root runtime

- A script runs through the containment coordinator as the `brewmdm` service
  account. Attribute scripts and admin scripts take the same path.
- The current signed contract names the service account. The coordinator has
  no route to root or to the signed-in user.
- Nothing runs as root. The root helper signs and does nothing else: it never
  verifies, launches or signs for a script, and execution never calls it.
- The feature adds no new privilege path and no new Mach service.

## The root script job

A separate root job, `brewmdm-script-runner`, is in the source. It acts only when a server offers
signed script work, and no Mac has it until a signed release carries it. Until then, the section
above describes the whole runtime.

- launchd starts it when its work file changes, at start-up and on an interval. It has no Mach
  service and takes no work from its arguments or environment.
- It checks the server's signature, this Mac's key and the document's age itself. The daemon only
  carries the document and the results. Nothing that the `brewmdm` account can write is trusted.
- It trusts a policy key from a managed profile, from a root-owned file, or from its own first TLS
  connection to the managed server address. It never takes one from the daemon. A profile or file
  that names another server than the managed address blocks scripts. The job reports which key it
  trusts.
- It cannot yet follow a planned change of the policy key by itself. A Mac with the managed trust
  profile gets the new key from that profile. A Mac without device management runs no scripts under
  the new key until an administrator places the pin file
  `/private/etc/brewmdm/policy-trust.v1.json`, or runs `brewmdm-script-runner reset-trust` as root.
  Until then it still trusts the old key, so do not count a leaked key as retired on such a Mac.
- What the server signed holds for good. What the Mac's own clock said holds only until the server
  signs something newer or, before the first document, until the clock goes back. So setting the
  clock back stops scripts and does not prolong old work.
- It runs only `/bin/zsh`, `/bin/bash` and the Command Line Tools `python3`, and only while root
  alone can change them. It runs no Homebrew command. Python may load packages that an administrator
  installed for everyone. If another account can change any file there, no Python script runs.
- It closes the ways by which a shell loads other code before the script or on its behalf. The
  environment is a fixed list plus the script's own data, whose names cannot be `FPATH`, `ZDOTDIR`,
  `BASH_ENV`, `ENV`, `SHELLOPTS` or an exported function. No start-up file runs except the agent's
  own `/etc/zshenv`. zsh looks for functions only in `/usr/share/zsh`, and so does a zsh that any
  script starts, unless the script changes `FPATH`.
- Its records are in a directory that only root can open. A second name for one of root's files, such
  as a hard link, changes nothing. Only the work file, which the `brewmdm` account writes, must have
  one name.
- `reset-trust` says what it removed. It works when the history of runs cannot be read, and says
  that scripts may then run again.
- The rest is the script author's duty. A root script must not run, source or load anything from a
  place that another account can change, such as `/opt/homebrew`, `/usr/local` or a home folder. That
  includes every module path that a script adds for Perl, Ruby or another language.
- A script runs as root, or as the person whose session is on the screen when an administrator
  chooses that. The job joins that session, gives root up and checks that it cannot get it back
  before the script starts. Such a script waits while nobody is signed in. If that person signs
  out before the script begins, it waits again. That person can read the script's file and cannot
  change it, but can still stop the script or alter its output. If it cannot start while they are signed in, the
  result says so and is not taken for the script's own exit status.
- It writes each start to disk before the script runs, so a crash can lose a result but cannot
  repeat a script. If its record cannot be read for a moment, nothing starts and the next pass tries
  again. A damaged record is replaced, and then only newer work is accepted.
- It keeps a result until the server would no longer take it, and counts the ones it drops.
- When the server answers that it has no work for this Mac, the daemon removes the work it holds.
  That happens when the server may no longer sign with the key that the job trusts. The job then
  starts nothing more. A script that has begun goes on, every result is kept, and work that comes
  back runs nothing twice. If the server gives no answer, or refuses for now, the work stays and
  ends within a day.
- While the server offers signed script work, the daemon runs no script from the policy. A server
  without that route keeps the behaviour above. If a server had the route and loses it, work that
  the Mac holds stays good until it ends, within a day. The daemon then removes it, waits until the
  job has finished what it is doing, and only then runs scripts from the policy.
- The job and the policy keep separate histories. So after a return to a server without the route, a
  run-once script that the job already ran can run once more, and a repeating script can run early.

## Authority

- The script body, its interpreter, its schedule and, for an attribute, its
  result type travel in the signed effective-policy document. The agent already
  verifies that document. It runs only a script that is in its current
  verified policy.
- The interpreter is one of a fixed set: `zsh`, `bash` or `python3`. The policy
  names one of them. It cannot name another executable, path or argument list.
  Python needs the Command Line Tools: see
  [what a Python script needs](command-line-tools.md#what-a-python-script-needs).
- A script runs on a schedule or once, as its policy says. An attribute
  assignment always recurs. An administrator `run-now` or `retry` runs once.
- Each entry carries an exclusive `expiresAt`, at most a day after the
  policy's `issuedAt`. The agent runs an entry only while
  `issuedAt <= now < expiresAt` holds, both when it reserves the start and
  again just before launch, and only while the policy it read is still the
  accepted head.
- One pass over the due entries starts nothing once it is five minutes old. The
  next convergence reads the policy again and takes up the rest, the longest
  waiting first.
- The signature covers the instance and device. A policy for another device,
  another instance or another signing epoch is refused before any entry is
  read.

## Network

Scripts may use the network, as agreed in macos-agent#288. Nothing in this
design blocks or filters network access.

## Bounds

Every run has a fixed timeout and output cap. The numbers live in the
protocol's limits manifest, not here. Attribute collection has its own
limits, separate from those for admin scripts (macos-agent#90). A timeout ends
the script and the processes it started before the result is recorded, except
one that detached within an observation interval (see [Runtime](#runtime)).

## Results

- The agent parses masked stdout into the signed definition's result type. The
  receiver reads the typed scalar, not the captured streams.
- Only a run that exits zero with neither stream truncated has a value. Space
  around the output is trimmed. A string is the rest, within the protocol's value
  bound and with no control character except tab and line feed. An integer is
  one plain decimal number within the protocol's magnitude. A boolean is
  `true` or `false` in any case. A date-time is a whole-second RFC 3339 time
  with an offset, in 1583 or later, and is reported in UTC. No value is
  shortened, rounded or guessed.
- The parser reads masked text, not raw output. Terminal escape sequences are
  dropped and CR and CRLF line ends become line feeds. A masked value carries
  `[REDACTED]`, and the server records it as a failure.
- A string that holds U+FFFD has no value. In that text the character stands for
  bytes that were not UTF-8 and for other control characters.
- An admin result stays separate per-device evidence. It never supplies an
  attribute attempt, even if its output would parse as the right type.
- Current values can be used as data in dynamic groups and export. A group rule
  on a value also decides what is assigned to the group's members. Among profile
  variables, a script value fills only a profile's display name. Values never
  become paths, commands or executable identifiers.

## Replay

The agent records each start durably before launch, keyed by purpose and script
ID. The record holds the latest revision started. A new revision is due at once.
For the recorded revision, a once-only start is never reopened by renewal,
withdrawal, restart or a schedule edit, and a recurring start is due again only
after the signed interval has passed since the recorded start. A clock moved
backwards cannot lower a recorded start; it holds the script until the clock
passes that start again. Because an entry expires within a day of issue, a
clock moved forwards cannot record a start more than a day ahead.

The agent keeps one pending result at a time and resends the exact bytes with
the same run ID until the server returns a receipt. When the server refuses the
record itself as invalid or conflicting, the agent drops it rather than resend
it for ever. Only the start has to come before the entry's expiry: the server
accepts a result that arrives later. The recorded start stays, so the run does
not repeat. A session, availability or transport failure keeps the record
pending.

## Observation replay and revocation

A script-backed attempt belongs to the authenticated device result channel,
not the standalone values channel. The result's original `startedAt` is the
attempt time, not its receipt time. A retry with the same run ID and identical
bytes returns the original receipt without applying the result again. A
conflicting result for that run ID is rejected.

A new attempt updates inventory only if it matches the signed policy it started
under and the script's current revision, definition and type. A newer policy
head or the entry's expiry does not make it ineligible. A replaced or withdrawn
script, a changed definition, a start outside the entry's lifetime or an attempt
older than one already recorded does. Rejected or older results cannot replace a
value or mark it stale. Publishing a new script revision or retiring a script
marks its previous values stale without waiting for a result.

A newly accepted failed attempt records the reason, such as a non-zero exit,
timeout or truncation. It marks any last good value stale without changing its
original observation time. Without a last good value, the value is unknown.
Neither stale nor unknown is a current value for group or profile evaluation.
See the [observation contract](https://github.com/m7kni/brewmdm-protocol/blob/main/docs/protocol-batch-2026-12-14-custom-attribute-observations.md)
for the result-v1 vocabulary. Its policy projection is v6-only; the current
server checks policy v11 or v12 without converting it to v6.

## Standalone values

The [standalone reporter](https://github.com/m7kni/brewmdm-macos-agent/blob/main/Sources/BrewMDMReportingTransport/CustomAttributeReportClient.swift)
still reports `null` for delivered definitions because the daemon supplies no
outputs to it. This is an unknown value, not a script failure or a new scripted
observation. It never evaluates a definition's name. Do not publish a scripted
attempt a second time through this channel.

## Runtime

These parts are in `Sources/BrewMDMMacOSProcess`. The daemon composes them
only through `ScriptPolicyAdmission`:

- `MacOSManagedScriptRunner` runs one script. It refuses a real or effective
  root identity, an empty or oversized body and an absent interpreter. The body
  goes into a private file for the run, never into arguments. The child gets a
  closed environment with its own home and temporary directory and no Homebrew
  on its search path. Both are removed afterwards. A directory that cannot be
  removed is logged, and the next run tries again. Its limits have no defaults.
- `ManagedScriptProcess` ends the run when the script exits, times out or is
  cancelled. The script leads its own session. The run then asks every process of
  that session, its process group and the descendants it saw to stop, and kills
  what remains after five seconds. A process that left the session, the group and
  its parent within one 100 ms observation can outlive the run.
- `ManagedScriptOutputMask` masks from a sensitive key to the end of its line,
  the lines that visibly continue that value, private key blocks and the user
  part of a URL. It is not a guarantee: a secret printed with no key beside it,
  or spread over lines with nothing to show they continue, is not recognised.
  Scripts must not print one.
- `HomebrewContainmentCoordinator.executeNextManagedScript` takes the same
  sole-operation gate as a package mutation, reads the verified policy inside it
  and records the start durably before launch. It runs only a service-account
  script; any other signed context is refused without a launch. Each run is
  bound to the pinned instance and device, the policy revision it started under,
  its start time and a run identifier.
  `ManagedScriptContainmentAdapter` adds the cross-process lease.
- `ManagedScriptOnlineAuthority` authenticates the original v11 or v12 bytes
  against the pinned key, device and current time, checks that they are the
  accepted head, and reads each entry for its signed purpose. One entry outside
  the closed schema, the context rules or the limits manifest refuses the whole
  list. `ManagedScriptManifestLimits` reads every bound from the protocol's
  limits manifest and has no defaults. There is no reader for the older v6
  entries, which carry no expiry.
- The runner holds each run to the signed timeout, to the millisecond, and to
  the signed per-stream output bound, never looser than its own limits.
- `ManagedScriptResultRecordV1` encodes bounded evidence. A complete successful
  attribute run can carry a typed scalar or an unparseable reason. Other runs
  carry outcome evidence but no attribute member. `ManagedScriptAttributeFeed`
  is an unmounted helper, not a path from script results to the standalone
  reporter. Attribute results go only to the authenticated result route.

A recorded start is distinct from a result receipt. Withdrawing a script does
not erase its recorded start. The local ledger refuses new starts rather than
freeing space by discarding replay history.

A script runs as the service account, with no isolation from it:

- It can change the Homebrew prefix, outside the policy admission and the
  customer mirror boundary that package operations obey.
- It can read, replace or delete everything in the service-account home. That
  includes the policy trust state, the enrolment binding, the containment
  lock, report and operation journals, the managed
  Homebrew and mirror settings, the endpoint-update stage, the log stream and
  the script ledger itself. Where the agent verifies a record when it reads it,
  a forged one is refused, but a script can still delete one or put back an
  earlier one that was valid. The same is true of a staged enrolment token in
  the separate pre-authorisation custody directory.
- It can signal the agent's other processes of the same account, the daemon
  included.
- It cannot use the device identity key directly. The root helper holds it and
  accepts only code-signed agent clients.

For that reason the server limits who may author one. An Owner or Admin writes
and approves admin scripts and writes attribute scripts. An agent credential can
write an attribute script when its issuing Owner holds that authority.

## Evidence before release

The library encoder and the control-plane receipt route can be checked
separately. Neither proves that a shipped agent reads a signed policy and
reports the resulting observation. Before claiming end-to-end support, check
that exchange with a released test agent, including a failed run, an identical
retry and a late result after the script changes or is withdrawn.

## Disposition

| Finding | Disposition |
| --- | --- |
| New privilege path | No. Scripts run as the non-root service account through the containment coordinator. A signed root or signed-in-user context is refused. The root helper stays signing-only. |
| Protocol change | Yes. Script fields in the signed effective-policy document, and the bounded result the agent reports. No new signing purpose. |
| New Mach service | No. |
