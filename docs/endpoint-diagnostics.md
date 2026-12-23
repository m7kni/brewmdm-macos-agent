---
kind: guide
reader: operator
---

# Diagnose the macOS agent

Start in **BrewMDM** on the affected Mac. The app shows the status it receives
from the local daemon. An installer receipt shows that macOS recorded a
package installation, not that the daemon can reply or reach BrewMDM.

## Check the symptom

| Symptom | What to check |
| --- | --- |
| **Waiting for approval** | The interactive claim has not finished. Use the current code as described in [setup](setup.md). Do not paste the Terminal `status` output into a support ticket: it can include the code and verification URL. |
| Status unavailable | Run `/usr/local/bin/brewmdm doctor`. An unavailable reply does not tell you whether the daemon is stopped or whether the local status connection failed. |
| Enrolled but not applying policy | Check the blocking reason, if present, and the last successful check-in. Record both from the diagnostics bundle. The Mac keeps its last verified policy, reports inventory and takes agent updates while it asks for policy again. After a new enrolment it does not use the policy of the old one. Diagnostics settings and the server's Homebrew configuration still apply, because they come with the agent update poll and not with policy. Remote operations and policy scripts wait for the answer. |
| `brew` says the package policy could not be verified | Run `/usr/local/bin/brewmdm doctor` and read `policy-trust-state-present`. `no policy is assigned` is a pass: no package policy restrictions apply, and the log shows `policy-converged` with cause `no-policy-assigned`. `could not be verified` is a failure: managed changes stay refused until the Mac receives a policy it can verify. |
| `brew` reports a prefix permission error | [Check shell resolution and launcher health](local-brew-commands.md#troubleshoot-local-brew-commands) before retrying. |
| Agent update has not applied | Look for `endpoint-update-poll-failed` in the bundle. The `stage` says where the poll failed and `cause` says why. A compatibility refusal means the Mac or agent version is outside the release window. A trust refusal at admission means the manifest was not trusted. See [how updates work](endpoint-update.md). |

`doctor` checks the local daemon reply and the presence of local executables. It
also reports the daemon's last successful check-in, if known. It does **not**
make a live network request to the control plane. An old check-in or a `NOTE`
for reachability is not evidence of a working connection now.

## Export a support bundle

In **BrewMDM**, open **Diagnostics** and choose **Export diagnostics bundle**.
On an installed Mac, the Terminal equivalent is:

```sh
/usr/local/bin/brewmdm export-diagnostics > brewmdm-diagnostics.txt
```

The app and command export a bounded text report with selected status and
version fields, an applied policy revision if available, and an excerpt of
recent redacted agent events. They do not collect raw command output, package
inventory, enrolment codes or verification URLs. If the daemon cannot supply
an excerpt, the command can still write a file with the logs marked
`unavailable`. A file on disk is not proof that data was collected.

Review the file before sharing it through your organisation's approved support
channel. Send the bundle and a brief description of the symptom and when you
saw it, rather than a raw system log or a copy of the enrolment configuration.
