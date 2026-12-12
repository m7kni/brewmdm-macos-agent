# Custom-attribute and admin script execution

## Status and boundary

This is the design for script-based custom attributes
([macos-agent#90](https://github.com/m7kni/brewmdm-macos-agent/issues/90)) and
admin scripts
([macos-agent#288](https://github.com/m7kni/brewmdm-macos-agent/issues/288)).
No script runs today. The agent-side runtime is built but nothing mounts it (see
"Runtime built so far"). Both features share one runtime, one authority and one
result model. They differ only in their limits and in where the result goes.

The protocol cut exists: script entries in the signed effective-policy document
(effective policy v6, managed script entry v2), the result record and the limits
manifest. It adds no new signing purpose. No script runs until the agent accepts
that policy version, which needs a repin and reader capability negotiation (see
"What mounting it needs"). This replaces the earlier design, which had a
dedicated script-signing authority and structural network denial; git history
holds it.

## One non-root runtime

- A script runs through the containment coordinator as the `brewmdm` service
  account. Attribute scripts and admin scripts take the same path.
- The signed entry names the context. An attribute script names the service
  account. An administrator script names root through the containment
  coordinator (the publisher's default) or the signed-in user. The coordinator
  runs as the service account and has no route to either, so both are refused
  and reported as `containment-unavailable`. Neither falls back to the service
  account or another session. A route to root or to the signed-in user is a new
  privilege path: it waits for the owner's decision in
  [control-plane#2938](https://github.com/m7kni/brewmdm-control-plane/issues/2938).
- Nothing runs as root. The root helper signs and does nothing else: it never
  verifies, launches or signs for a script, and execution never calls it.
- The feature adds no new privilege path and no new Mach service.

## Authority

- The script body, its interpreter, its schedule and, for an attribute, its
  result type travel in the signed effective-policy document. The agent already
  verifies that document. It runs only a script that is in its current
  verified policy.
- The interpreter is one of a fixed set: `zsh`, `bash`, or `python3` where
  present. The policy names one of them. It cannot name another executable,
  path or argument list.
- A script runs on a schedule or once, as its policy says.

## Network

Scripts may use the network, as agreed in macos-agent#288. Nothing in this
design blocks or filters network access.

## Bounds

Every run has a fixed timeout and output cap. The numbers live in the
protocol's limits manifest, not here. Attribute collection has its own
limits, separate from those for admin scripts (macos-agent#90). A timeout ends
the script and the processes it started before the result is recorded.

## Results

- An attribute script's output is parsed as the definition's result type. The
  parsed value becomes the device's attribute value and is usable in dynamic
  groups and export.
- Only a run that exits zero with its whole output has a value. Space around
  the output is trimmed. A string is the rest, within the protocol's value
  bound and with no control character except tab and line feed. An integer is
  one plain decimal number within the protocol's magnitude. A boolean is
  `true` or `false` in any case. A date-time is a whole-second RFC 3339 time
  with an offset, in 1583 or later, and is reported in UTC. Nothing is
  shortened, rounded or guessed.
- A string that holds U+FFFD has no value. The runner hands over masked text, in
  which that character stands for bytes that were not UTF-8.
- When the values together exceed the report's size bound, the longest strings
  are reported as missing until the rest fit.
- The script's signed result type and the delivered definition's type must be
  the same. Output collected under another type is not used.
- The collector discards output from an earlier script revision when the
  revision changes, so a value never outlives the script that produced it.
- An attribute value stays data. It never becomes a path, a command, an
  identifier or an input to policy, admission or trust decisions.
- An admin script's output, exit code and duration are captured within the
  limits and shown per device. Secrets are masked by key, not by value.
- Failures are recorded as what they are. A refused run (for example, a script
  that is not in the current verified policy or an interpreter that is not
  present) is reported as refused. A non-zero exit, a timeout and truncated
  output are each reported as such. Without a usable value, the values record
  carries JSON `null` for unknown. None of these outcomes becomes an empty or
  default value.

## Current reporter

Today the agent collects no attribute values. The reporter in
`Sources/BrewMDMReportingTransport/CustomAttributeReportClient.swift` accepts
run outputs, but the daemon passes it none. It therefore reports `null` for
every delivered definition and never evaluates its name, and
`Tests/BrewMDMReportingTransportTests/CustomAttributeDataOnlyValuesTests.swift`
pins that. JSON `null` means the attribute value is unknown. It does not say
whether a collector ran or why it has no usable value. In dynamic groups, an
unknown value matches neither `present` nor `absent` and is not compared as a
value such as boolean `false`.

`CustomAttributeRunOutput` and the reporter already apply the parsing, type and
size rules above. They know no script revision, so the revision rule is the
collector's. They are data only: they hold no script and start no process. These
must be settled before a collector feeds them:

- The values record has no room for the reason a value is missing, so the result
  record of the protocol cut must carry it: refused, failed, timed out,
  truncated, unparseable or dropped for size.
- The values record has one collection time, which the reporter sets when it
  publishes, and a run output carries no time. Output that is sent again would
  look fresh. Each value needs the time its run completed, which the protocol
  cut must carry.
- The reporter sends a value for every delivered definition each time it
  publishes. The collector must keep its newest output durably, or a daemon
  restart would replace a good value with `null` until the next run.

The current protocol cannot carry a script.
`protocol/schema/custom-attributes.v1.schema.json` defines only definitions
and values, with no executable field.

## Runtime built so far

These parts are in `Sources/BrewMDMMacOSProcess` and no shipped executable
constructs them:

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
- `ManagedScriptPolicyEntries` decodes the signed script list strictly. One
  entry outside the closed schema, the context rules or the limits manifest
  refuses the whole list. `ManagedScriptManifestLimits` reads every bound from
  the manifest's bytes and has no defaults.
- The runner holds each run to the signed timeout, to the millisecond, and to
  the signed per-stream output bound, never looser than its own limits.
- `ManagedScriptResultRecordV1` encodes the result record from the masked,
  capped streams and refuses a record outside the manifest bounds. It omits the
  attribute member. `ManagedScriptAttributeFeed` hands an attribute run's
  output to the values reporter only while the policy revision is current and
  that policy still authorises the same script revision, attribute and type.

A start counts whatever follows it, so a run that was interrupted, refused or
cancelled after it was recorded is not repeated by itself. A new script revision
makes the script due again. The ledger remembers the last start of every script
in the policy and of the 256 most recently started withdrawn ones, so a script
that is withdrawn for longer than that and returns can run once more.

A script runs as the service account, with no isolation from it:

- It can change the Homebrew prefix, outside the policy admission and the
  customer mirror boundary that package operations obey.
- It can read, replace or delete everything in the service-account home. That
  includes the policy trust state, the enrolment binding, the containment
  lock, report and operation journals, the managed
  Homebrew and mirror settings, the endpoint-update stage, the log stream and
  the script ledger itself. Where the agent verifies a record when it reads it,
  a forged one is refused, but a script can still delete one or put back an
  earlier one that was valid. The same is true of daemon-owned records in the
  separate pre-authorisation custody directory, but not of the root-owned
  helper records there.
- It can signal the agent's other processes of the same account, the daemon
  included.
- It cannot use the device identity key directly. The root helper holds it and
  accepts only code-signed agent clients.

Only an Owner may author a script for that reason.

## What mounting it needs

1. Repin the protocol to a revision with the managed script contexts. Agent core
   pins the same protocol package, so it must repin and tag first.
2. Accept effective policy v6 in the policy trust store, only after the device
   can advertise `managed-scripts-reader/v2`. The protocol's reader capability
   encoder accepts no such value yet. Then implement
   `ManagedScriptAuthorityReading` over the verified v6 payload with
   `ManagedScriptPolicyEntries`, and ship the limits manifest's bounds to the
   agent.
3. Construct the runner, ledger and adapter in the daemon, with the workspace
   and ledger in the service-account home. The ledger's files are already in
   `Installer/uninstall-owned-set.v1.tsv`; add the workspace directory. Allow
   the composition file in `runtimeStaysInTheContainmentLibrary`.
4. Keep each result record durably, with its run identifier, and report it over
   the authenticated device transport once the control plane has a result route.
5. Add the control-plane half: an Owner-only authoring page and its audit event,
   delivery in the signed policy, the result route and the per-device result
   view.

## Disposition

| Finding | Disposition |
| --- | --- |
| New privilege path | No. Scripts run as the non-root service account through the containment coordinator. A signed root or signed-in-user context is refused. The root helper stays signing-only. |
| Protocol change | Yes. Script fields in the signed effective-policy document, and the bounded result the agent reports. No new signing purpose. |
| New Mach service | No. |
