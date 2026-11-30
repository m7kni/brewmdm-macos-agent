# Custom-attribute and admin script execution

## Status and boundary

This is the design for script-based custom attributes
([macos-agent#90](https://github.com/m7kni/brewmdm-macos-agent/issues/90)) and
admin scripts
([macos-agent#288](https://github.com/m7kni/brewmdm-macos-agent/issues/288)).
No script runs today. The agent-side runtime is built but nothing mounts it (see
"Runtime built so far"). Both features share one runtime, one authority and one
result model. They differ only in their limits and in where the result goes.

The design needs one protocol cut that adds script fields to the existing
signed effective-policy document. It adds no new signing purpose. No script
runs until that cut exists and both consumers pin it. This replaces the
earlier design, which had a dedicated script-signing authority and structural
network denial; git history holds it.

## One non-root runtime

- A script runs through the containment coordinator as the `brewmdm` service
  account. Attribute scripts and admin scripts take the same path.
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
- An attribute value stays data. It never becomes a path, a command, an
  identifier or an input to policy, admission or trust decisions.
- An admin script's output, exit code and duration are captured within the
  limits and shown per device. Secrets are masked by key, not by value.
- Failures are recorded as what they are. A refused run (for example, a script
  that is not in the current verified policy or an interpreter that is not
  present) is reported as refused. A non-zero exit, a timeout and truncated
  output are each reported as such. Missing or unparseable output is reported
  as missing. None of these becomes an empty or default value.

## Current reporter

Today the agent collects no attribute values.
`Sources/BrewMDMReportingTransport/CustomAttributeReportClient.swift` reports
`null` for every delivered definition and never evaluates its name, and
`Tests/BrewMDMReportingTransportTests/CustomAttributeDataOnlyValuesTests.swift`
pins that. A `null` from this reporter means that no collector exists, not
that a script ran and produced nothing. That stays true until a collector
supplies values.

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
  on its search path. Both are removed afterwards. Its limits have no defaults.
- `ManagedScriptProcess` ends the run when the script exits, times out or is
  cancelled. It then ends the process group, and every descendant it saw while
  the script ran, including a job in its own process group. A process orphaned
  between two observations, 100 ms apart, can outlive the run.
- `ManagedScriptOutputMask` masks from a sensitive key to the end of its line,
  and the lines that continue that value. A secret printed with no key beside it
  is not recognised, so scripts must not print one.
- `HomebrewContainmentCoordinator.executeNextManagedScript` takes the same
  sole-operation gate as a package mutation, reads the verified policy inside it
  and records the start durably before launch.
  `ManagedScriptContainmentAdapter` adds the cross-process lease.

A start counts whatever follows it, so a run that was interrupted, refused or
cancelled after it was recorded is not repeated by itself. A new script revision
makes the script due again.

A script runs as the service account, so it can reach what that account can,
the Homebrew prefix included. It is outside the policy admission and the
customer mirror boundary that package operations obey. Only an Owner may author
one for that reason.

## What the protocol cut must add

- A list of scripts in the effective-policy payload. Each entry has an identity,
  a revision, an interpreter from the closed set, a schedule (once, or every so
  many seconds), a purpose (admin script or attribute, with the definition and
  result type) and the body. The cut also adds the reader capability that gates
  it. The canonical payload is bounded at 1 MiB in total today, so the body and
  count limits must fit inside that with the package rules.
- A result record: script identity and revision, the policy revision, the
  outcome (refused with a reason, exit status, signal, timed out, cancelled,
  output unavailable), both masked streams, a truncation flag for each, the
  duration, and the start time.
- A limits manifest with separate values for admin scripts and attribute
  scripts: scripts per policy, body bytes, output bytes per stream, timeout,
  shortest interval, and the result's ingress bytes.

## What mounting it needs

1. Implement `ManagedScriptAuthorityReading` over the verified payload, and
   build `ManagedScriptLimits` from the generated limits.
2. Construct the runner, ledger and adapter in the daemon, with the workspace
   and ledger in the service-account home, and add both paths to
   `Installer/uninstall-owned-set.v1.tsv`.
3. Report each result durably over the authenticated device transport.
4. Add the control-plane half: an Owner-only authoring page and its audit event,
   delivery in the signed policy, and the per-device result view.

## Disposition

| Finding | Disposition |
| --- | --- |
| New privilege path | No. Scripts run as the non-root service account through the containment coordinator. The root helper stays signing-only. |
| Protocol change | Yes. Script fields in the signed effective-policy document, and the bounded result the agent reports. No new signing purpose. |
| New Mach service | No. |
