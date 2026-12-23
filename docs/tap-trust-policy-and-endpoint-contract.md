---
kind: explanation
reader: operator
---

# Managed tap trust

Homebrew loads code from a tap outside its own organisation only when that tap is trusted. BrewMDM can sign a
list of taps for a Mac, and the agent then trusts those taps for the Homebrew commands BrewMDM runs. It never
changes what a user or administrator trusts.

Admission and trust are separate. `allowedTaps` decides whether a tap satisfies policy. `tapTrust` decides which
taps BrewMDM's own commands may load. Neither starts an operation.

## What the Mac offers and accepts

- A session offers reader candidate v10 first. The server needs a confirmed enrolment pair for it. If the server
  answers 409 `reader-pair-required`, or 400 because it does not know v10, the agent offers v9 instead. It offers
  v10 again at the next session.
- Policy v12 carries scripts, tap trust and version lock terms together. The agent checks its signature with the
  pinned key and keeps it like any other policy.
- A newer signed v11 policy may replace v12. That withdraws managed tap trust. No other older version may replace it.

## Where trust is kept

| Path under the service home | Purpose |
| --- | --- |
| `homebrew-trust` | A Homebrew configuration home that only BrewMDM's trust commands use |
| `managed-tap-trust.v1.json` | What BrewMDM added, and what Homebrew last read back |
| `tap-trust-report.v1.json` | The latest report, until the server settles it |

The agent runs `brew trust --tap`, `brew untrust --tap` and `brew trust --json=v1` with fixed arguments, as the
service account and under the containment lock. It does not open a user's trust store or the service account's own.

Every package command still starts in a new home. When taps are applied, that home holds one file: a trust store
with the applied taps that are still in the accepted policy. The agent checks this at each launch, so a new policy
takes trust away from the next command even if the store has not been cleaned yet. It also checks that
the policy belongs to the current enrolment. A Mac that has enrolled again can still store the policy of its earlier
enrolment. No tap is trusted then until a policy for the new enrolment has been accepted and applied.

## Rules

- Trust is given to the signed remote. A tap installed from another remote, or whose remote cannot be read, is not
  trusted.
- A GitHub remote that names a different tap from the signed identity is not trusted.
- The agent records a tap before it asks Homebrew to add it, and withdraws only recorded taps. An entry that was
  already in the store stays there.
- `brew untrust --tap` also removes entries for single packages in that tap. BrewMDM never adds those. If one is
  present, the agent leaves the store alone and reports it as unavailable.
- A Mac with no managed taps takes no lock and starts no process.

Homebrew commands sent as read-only remote commands use the service account's normal home. They do not see managed
trust.

## Reporting

After each online refresh the agent reports the taps Homebrew read back, in signed order. If the store could not be
changed or read, it reports `unavailable` and claims nothing.

One report waits on disk and is sent again with the same bytes. A 409 stops it. The agent backs off after 429, a
server error or a lost connection, and honours `Retry-After`. It drops any other refusal after five tries. An unchanged result is
not reported twice.
