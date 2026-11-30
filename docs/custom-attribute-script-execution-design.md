# Custom-attribute and admin script execution

## Status and boundary

This is the design for script-based custom attributes
([macos-agent#90](https://github.com/m7kni/brewmdm-macos-agent/issues/90)) and
admin scripts
([macos-agent#288](https://github.com/m7kni/brewmdm-macos-agent/issues/288)).
It is not implemented. Both features share one runtime, one authority and one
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
the script and every process it started before the result is recorded.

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
  output are each reported as such. Missing or unparseable output is reported
  as missing. None of these becomes an empty or default value.

## Current reporter

Today the agent collects no attribute values. The reporter in
`Sources/BrewMDMReportingTransport/CustomAttributeReportClient.swift` accepts
run outputs, but the daemon passes it none. It therefore reports `null` for
every delivered definition and never evaluates its name, and
`Tests/BrewMDMReportingTransportTests/CustomAttributeDataOnlyValuesTests.swift`
pins that. A `null` from this reporter means that no collector exists, not
that a script ran and produced nothing. That stays true until a collector
supplies values.

`CustomAttributeRunOutput` and the reporter already apply the parsing, type and
size rules above. They know no script revision, so the revision rule is the
collector's. They are data only: they hold no script and start no process. These
must be settled before a collector feeds them:

- The server must treat a reported `null` as no value. Today it stores JSON
  `null` as a reported value, so group rules match it as present, and a boolean
  `null` as equal to false.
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

## Disposition

| Finding | Disposition |
| --- | --- |
| New privilege path | No. Scripts run as the non-root service account through the containment coordinator. The root helper stays signing-only. |
| Protocol change | Yes. Script fields in the signed effective-policy document, and the bounded result the agent reports. No new signing purpose. |
| New Mach service | No. |
