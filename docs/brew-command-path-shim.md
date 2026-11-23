# Brew command PATH shim contract

## Status and scope

This document freezes the endpoint design for observing user-initiated `brew`
commands. It carries forward the decisions on
[control-plane issue 66](https://github.com/m7kni/brewmdm-control-plane/issues/66) and
[macOS-agent issue 52](https://github.com/m7kni/brewmdm-macos-agent/issues/52). It does
not change the telemetry vocabulary or payload, grant command authority, or
make command analytics audit evidence.

One uninstall edge was blocking at the end of this document, and the shipped
tombstone resolves it: an already-open
macOS Bash 3.2 process can retain a hashed wrapper pathname after that pathname
is removed. Immediate removal of the prefix can therefore make `brew` return 127
in that shell. The settled requirement to remove the prefix and the structural
failure-open requirement cannot both be met for that process without leaving an
inactive forwarder at the old pathname. The implementation lane must not start
until that conflict has a durable resolution.

## Fixed installation layout

The active PATH entry is `/etc/paths.d/00-brewmdm`, a root-owned regular file
with mode `0644` and exactly these bytes:

```text
/opt/brewmdm/bin
/opt/homebrew/bin
```

The final newline is required. The filename sorts the entry before other
numeric `paths.d` entries; the two lines remain adjacent and in this order. The
second line is load-bearing: it makes `brew shellenv` see the native prefix
already present and emit no PATH prepend. The acceptance proof is resolution
order, not the existence of the file: a fresh login shell must resolve the
BrewMDM launcher before `/opt/homebrew/bin/brew`, and
`brew shellenv | grep '^export PATH'` must produce no output.

No shell profile, dotfile, alias, shell function, or user-owned file is read or
modified. A user who later replaces `PATH` explicitly has opted out of this
observation point; the stream is unavailable for invocations that do not
resolve through the launcher, not zero.

The installed system has three shim assets. The package carries the first two;
the lifecycle creates the active launcher from the packaged template:

- `/Library/Application Support/BrewMDM/brewmdm-command-observer` is a signed,
  unprivileged Mach-O helper.
- `/Library/Application Support/BrewMDM/brew-command-launcher` is the canonical
  inert launcher template.
- `/opt/brewmdm/bin/brew` is an atomically installed, byte-exact copy of that
  template. The installer owns `/opt/brewmdm` and every component below it.

The lifecycle also owns a readable root-owned state record at
`/Library/Application Support/BrewMDM/brew-command-path-shim-state.v1`. It is a
single versioned closed state, not telemetry or authority, and contains no
command content. The daemon never infers active state from that record alone;
it reads back every asset named below.

Every directory is a root-owned, non-symlink directory with mode `0755`. The
launcher and observer are root-owned regular files with mode `0755`; set-user-ID
and set-group-ID bits are forbidden. The observer has no entitlements, daemon,
LaunchAgent, LaunchDaemon, XPC registration, or Mach service.

## Invocation and exec mechanics

The PATH launcher is deliberately not the telemetry binary. It is a fixed
POSIX `sh` program with only two top-level actions:

1. start an isolated background pipeline that offers the original argument
   vector to the signed observer on standard input as NUL-delimited fields;
2. unconditionally execute `exec /opt/homebrew/bin/brew "$@"` as the final
   foreground statement.

The pipeline has fixed executable paths, closes its terminal-facing standard
output and standard error, and never places raw command arguments in the
observer's argv, an environment variable, a file, a log message, or a URL. The
observer first connects to the fixed local handoff socket. If the socket is not
available, it exits without consuming or inspecting the argument stream. If it
connects, it reads within the operating system's argv bound, maps the first
command term immediately to the generated closed subcommand vocabulary, maps
the remaining fields to the generated argument-shape vocabulary, discards the
source fields, and sends only the two closed values. Unknown command text maps
to `other` and is not retained.

The background branch has no status dependency, pipe dependency, wait, trap,
conditional, or shared descriptor on the foreground branch. Failure to fork,
open a pipe, start the observer, connect, read, classify, send, or persist may
lose telemetry but cannot select, delay, replace, or suppress the final
`exec`. The native process replaces the launcher process, retaining its PID,
stdin, stdout, stderr, working directory, environment, terminal, signal and job
control, and exit status exactly as a direct invocation would. The native path
is absolute, so the launcher cannot recurse or resolve another wrapper.

If the native executable itself is absent or refuses the invocation, the
result is the native failure and is not rewritten as shim failure.

## Structural failure-open proof

The implementation must prove each row; success-path coverage alone is not
evidence of failure-open behaviour.

| Condition | Required command behaviour | Telemetry disposition |
| --- | --- | --- |
| Observer absent, wrong architecture, quarantined, non-executable, crashes, or exits non-zero | Native `brew` is exec'd with byte-identical argv and its exact exit status | Dropped; stream unavailable if the condition persists |
| Observer connect or send fails | Native `brew` is unaffected | Dropped; `handoff-unavailable` |
| Observer blocks while reading or sending | Native `brew` starts without waiting for it | Dropped; bounded receiver state prevents fleet storage growth |
| Launcher absent or non-executable and the shell has not cached it | PATH search reaches `/opt/homebrew/bin/brew` on the second line | `shim-absent` |
| Launcher bytes, owner, mode, type, or ancestor identity fail validation | The daemon disables the handoff socket and never treats an empty window as observed zero | `shim-invalid` |
| Agent storage or reporting fails | Native `brew` is unaffected; the existing bounded retry/truncation rules apply | Unavailable or truncated, never fabricated zero |

The launcher template itself is the irreducible interception point. Its bytes
are package-owned, root-owned, read back before activation, and verified on
every daemon reconciliation. Arbitrary root or disk corruption can replace any
executable on the machine and is outside the no-tamper threat claim; detected
corruption still disables collection and reports unavailable.

## Local telemetry handoff

The daemon owns a non-blocking Unix datagram receiver at the fixed filesystem
socket `/private/var/run/brewmdm/command-observation.v1.sock`. The installer
creates `/private/var/run/brewmdm` as a root-owned, `brewmdm`-group directory
that the daemon can reconcile without gaining root. This is local IPC, not a
Mach service. The socket accepts one exact, versioned, fixed-size record carrying
only a generated subcommand value and argument-shape value. The daemon assigns
the receipt timestamp; the observer cannot submit timestamps, counts, free
text, paths, output, environment, or identities.

The receiver treats records as untrusted observational input. Any local user
who can invoke `brew` can also attempt to forge or flood the socket, so this
stream is troubleshooting analytics, never authority, compliance evidence, or
an audit record. Exact-length decoding, closed-enum validation, non-blocking
receive, and the existing generated counter/window bounds contain malformed or
high-rate input. Invalid datagrams are dropped without logging their bytes.

User-origin records use a recorder instance and durable file separate from
BrewMDM-owned command records. This separation is required: activity generated
by BrewMDM itself must not falsely prove that the user PATH observation point is
available. Accepted values then enter the already-defined bounded command
telemetry recorder and existing authenticated reporting transport.

The consumer application route for user-origin windows is distinct from the
route for BrewMDM-owned command windows, but its body is the existing
`BrewCommandTelemetryV1` payload without extension. A current, accepted empty
user-origin window is positive evidence of **available with zero observed
invocations**. No current accepted user-origin window is **unavailable**, not
zero. This route split is an application composition change in the two
consumers; it does not change a schema, generated binding, limit, or protocol
repository revision.

## Enablement and collision policy

Collection is enabled by default. There is no per-device consent prompt or
employee consent gate. Customer notification obligations are product
documentation and customer policy, not endpoint behaviour.

A fleet-level Owner setting is the sole disable control. The control plane
checks that setting before accepting any user-origin window, so a disabled
fleet never persists a report racing with endpoint convergence. The route's
zero-body response has two closed outcomes: enabled/accepted and
owner-disabled. The endpoint persists the last accepted outcome, closes the
local socket, and destroys pending user-origin counters when it learns
owner-disabled. It continues an empty status probe at the existing reporting
cadence so re-enablement converges without reinstall. Until an endpoint has
received a control-plane outcome, the frozen default is enabled. This setting
does not affect telemetry for commands BrewMDM itself executes.

Before activating the paths file, the root install lifecycle runs the fixed
native `/opt/homebrew/bin/brew --version` compatibility probe as the `brewmdm`
user and group through `/usr/bin/sudo -n -u brewmdm -g brewmdm --`, never as
root, because the Homebrew prefix is service-account owned after migration.
`sudo` resets `HOME` to the target user's home, so the isolation is applied
after the drop: the command is `/usr/bin/env -i HOME=<disposable home> brew
--version`. The disposable home is a fresh, empty 0700 directory owned by the
service account (so the dropped child can reach it) under a root-owned parent;
root only lists and removes it, and any residue makes later probes unavailable.
The probe has no caller-controlled executable, arguments, environment, or output
destination, and reports unavailable when the `brewmdm` account does not exist.
It applies the existing external-manager detector; no second detector or new
product-name literal is introduced. If the already-detected external manager
is present, the lifecycle removes any existing PATH activation before doing
anything else, does not install the launcher, records
`external-manager-present`, and the user-origin stream is unavailable with that
reason. If the bounded probe cannot establish absence, activation is skipped as
`collision-check-unavailable`. Two wrappers are never stacked.

## Availability contract

Availability is a state independent of counters. The endpoint and control
plane use this closed precedence order:

1. `owner-disabled`
2. `external-manager-present`
3. `collision-check-unavailable`
4. `shim-absent`
5. `shim-invalid`
6. `handoff-unavailable`
7. `no-current-user-window`
8. `available`

Only `available` permits an empty accepted window to render as zero. Every
other state renders unavailable with its reason and excludes the interval from
fleet count denominators. A stale last window never becomes an implicit zero.
The freshness calculation uses the existing generated telemetry window limits
and reporting cadence; this document introduces no numeric protocol bound.

## Resumable install and upgrade

Shim reconciliation is a fixed-path extension of the current install lifecycle
from [macOS-agent issue 15](https://github.com/m7kni/brewmdm-macos-agent/issues/15),
not a second installer. It extends
[`BrewMDMInstallLifecycle`](../Sources/BrewMDMDaemon/BrewMDMInstallLifecycle.swift),
runs under its existing exclusive lifecycle lock, and adds named stages to the
existing stage recorder. It accepts no path, owner, mode, command, or content
from argv.

Install and upgrade use this order:

1. reconcile the existing service-account, ownership, and install-state work;
2. deactivate `/etc/paths.d/00-brewmdm` immediately if collision detection or
   asset validation says the shim must be unavailable;
3. validate the packaged observer's designated requirement and validate the
   exact root-owned launcher template without executing either one;
4. create and validate the fixed prefix directories descriptor-relatively,
   without following symlinks;
5. write the launcher to a sibling temporary file, set exact ownership and
   mode, fsync it, rename it atomically, fsync the directory, and independently
   read back type, owner, mode, bytes, and stable identity;
6. write and independently read back the root-owned availability marker;
7. write the two-line paths file with the same atomic, no-follow, fsync and
   read-back discipline **as the final activation step**.

Every step is idempotent. A retry either observes the exact desired state and
advances or repairs it. No partially written file is accepted. If an optional
shim step fails, the lifecycle first removes and reads back absence of the
paths file, records an unavailable reason where possible, logs the named stage,
and leaves the core agent install usable. A shim failure does not roll back an
otherwise converged agent or Homebrew ownership migration.

During upgrade, the active launcher is stable while PackageKit replaces the
signed observer under Application Support. A missing or temporarily invalid
observer therefore loses telemetry while the launcher's unconditional native
exec remains intact. The paths file is never rewritten before all new assets
have passed read-back.

## Uninstall ordering and the open Bash cache conflict

The repaired lifecycle, invoked by the fixed
[`brewmdm-uninstall`](../Installer/brewmdm-uninstall) entry point, remains the
only supported uninstall path. Shim deactivation must be moved inside its
existing operation lock and must precede Homebrew ownership restoration,
account removal, device-key removal, and install-state removal:

1. unlink `/etc/paths.d/00-brewmdm`, fsync its parent, and prove the path absent;
2. remove the launcher and observer handoff assets descriptor-relatively and
   prove them absent;
3. remove the empty `/opt/brewmdm/bin` and `/opt/brewmdm` directories and prove
   them absent;
4. unlink the socket, remove its empty runtime directory and remove the shim
   state record, proving each absent;
5. continue the current resumable ownership/account/key/state teardown;
6. let the outer uninstaller remove package assets only after the lifecycle
   returns success.

This ordering prevents the issue-15 failure mode: if a later uninstall stage
fails, another invocation resumes from an already-inactive shim rather than
leaving a wrapper that points at a deleted observer. It is safe for fresh
shells and for zsh 5.9, which re-searches PATH when a cached first executable
disappears.

It is not structurally safe for an already-open macOS Bash 3.2 shell. A local
probe with two executable `brew` paths established the first in Bash's hash,
removed it, and invoked `brew` again. Bash returned 127 with `No such file or
directory` and `type -P brew` still returned the removed first path. The same
probe under zsh 5.9 returned 0 and resolved the second path. Removing the
prefix as required therefore breaks `brew` for that Bash process until
`hash -r` or shell restart.

Leaving `/opt/brewmdm/bin/brew` as an inactive forwarding tombstone would
preserve cached Bash invocations, but it violates the settled requirement that
uninstall remove the binary and prefix together. Killing user shells, editing
their state, or adding a privileged deferred-cleanup service is not acceptable.
This conflict needs a durable decision before implementation; tests must not
paper over it by starting a fresh shell after uninstall.

## Tamper and absence behaviour

The daemon reconciles the marker, paths file, prefix ancestry, launcher bytes
and metadata, observer designated requirement, socket, and last accepted
user-origin window. A mismatch closes the socket before any more argv is read,
drops pending user-origin counters, logs only the closed unavailable reason,
and reports unavailable. It never repairs a root-owned asset from the
unprivileged daemon. The next signed package install or supported uninstall is
the repair authority.

Deleting the launcher makes ordinary uncached PATH lookup fall through to the
native second entry. Deleting or disabling only the observer leaves the
launcher able to exec native `brew`. Deleting or changing the paths file makes
new login shells bypass the launcher. None of those states is reported as a
quiet zero.

## Required tests

Implementation tests must cover:

- exact paths-file bytes, ordering, ownership, mode, no-follow creation,
  atomic replacement, read-back, and activation-last ordering;
- fresh zsh, Bash and POSIX-sh resolution order, including native fall-through
  when the launcher is absent or non-executable;
- byte-exact argv, environment, working directory, stdio, signal/job-control
  and exit-status parity with direct native execution;
- observer success, absence, execute denial, wrong architecture, quarantine,
  crash, non-zero exit, blocked read, broken pipe, socket refusal and malformed
  datagram, each proving native exec still occurs;
- unknown subcommand and raw argument erasure, including secrets and invalid
  UTF-8, with no source text in argv beyond the original invocation, storage,
  logs, socket records, HTTP, or failure evidence;
- closed datagram decoding, non-blocking bounded receiver behaviour, separate
  user/BrewMDM recorder state, restart survival, truncation and long-outage
  bounds;
- default enabled, Owner-disabled convergence and purge, re-enable probing,
  collision skip, inconclusive collision probe, unavailable-reason precedence,
  empty available window, and stale/missing window never rendered as zero;
- install interruption before every lifecycle stage followed by convergence;
  upgrade with the observer absent or invalid while invocations continue;
- uninstall interruption after every stage followed by convergence, including
  populated service state from issue 15;
- the already-open Bash command-hash case. It must remain a failing acceptance
  test until the uninstall conflict is resolved.

Tests must assert both acceptance and refusal paths. Static packaging checks
must reject set-user-ID/set-group-ID bits, unexpected entitlements, a new Mach
service, a new LaunchAgent/LaunchDaemon, a new root-helper responsibility,
shell-profile mutation, a second external-manager detector, or any executable
authority other than `/opt/homebrew/bin/brew`.

## Signed-package live proof boundary

Source tests can prove composition, error independence, lifecycle ordering and
package contents. They cannot prove `path_helper`, `brew shellenv`, Gatekeeper,
quarantine, code-signing, PackageKit replacement, an already-open shell, or the
supported uninstaller on a real installed endpoint.

Lane S2 therefore parks live acceptance after producing a package-ready diff.
Rob owns building, signing, notarising and stapling the package. The eventual
proof uses a disposable VM and records the exact package digest, signing and
Gatekeeper results, fresh zsh/Bash/non-interactive resolution order, no
`brew shellenv` PATH export, observer failure cases, collision skip, Owner
disable/enable convergence, in-place upgrade during repeated invocations, and
supported uninstall against populated service state. It must include an
already-open Bash process that has hashed the wrapper before uninstall. No live
install, upgrade or uninstall result is claimed by this design.

## Design-lane disposition

- **New privilege path: no.** The package installer already owns fixed
  root-time filesystem reconciliation. Runtime launcher, observer, socket and
  daemon remain unprivileged; the root helper remains signing-only. There is no
  setuid/setgid component and no user- or server-controlled privileged input.
- **Protocol change: no.** The existing `BrewCommandTelemetryV1` payload,
  generated vocabularies and generated bounds are reused unchanged. Separating
  the consumer-owned HTTP route and recorder instance by observation origin is
  application composition, not a schema or generated-binding change.
- **New Mach service: no.** The handoff is a bounded filesystem Unix datagram
  socket. No XPC interface, launchd MachServices entry or new service process is
  introduced.

All three section 5.0a findings are **no**. The inactive forwarding tombstone
(`brew-command-tombstone`) has since shipped with the install lifecycle, which
resolves the conflict below; the paragraph that follows records the state at the
time and is superseded. S2 was then **not yet authorised**:
the immediate-prefix-removal requirement demonstrably conflicts with
failure-open behaviour in an already-open Bash 3.2 process. The narrow resume
point is a durable decision either permitting an inactive forwarding tombstone
at the cached pathname or explicitly accepting that supported uninstall can
require `hash -r`/shell restart. The first option is recommended because it
preserves command execution; the second weakens the binding safety property.
