# Brew command PATH shim contract

## Status and scope

This document freezes the endpoint design for observing user-initiated `brew`
commands. It carries forward the decisions on
[control-plane issue 66](https://github.com/m7kni/brewmdm-control-plane/issues/66) and
[macOS-agent issue 52](https://github.com/m7kni/brewmdm-macos-agent/issues/52). It does
not change the telemetry vocabulary or payload, grant command authority, or
make command analytics audit evidence.

## Managed prefix and local changes

After migration, the `brewmdm` service account owns the Homebrew prefix.
The launcher forwards supported changes so BrewMDM can check them against the
verified package policy without making the prefix writable by your account.
A signed-in user still runs `brew update`, `brew upgrade`, `brew install` and
`brew uninstall` as usual. The launcher hands these subcommands to the signed
CLI, `/usr/local/bin/brewmdm brew`, which forwards one closed request over the
daemon's existing status XPC service. The daemon accepts it only from the
signed CLI, run by an ordinary local account (never root or the service
account), and runs it through the containment executor as the service account:

- `update` (and its built-in alias `up`) runs native `brew update`, including
  Homebrew's own formula and cask migrations, with the policy's prohibited
  formulae and casks passed as `HOMEBREW_FORBIDDEN_FORMULAE` and
  `HOMEBREW_FORBIDDEN_CASKS`. Any package that appears during the update is
  checked against the policy's package admission afterwards; one the policy
  does not admit ends the request as a containment breach, which the endpoint
  log records. The containment report vocabulary has no update operation yet,
  so an update sends no containment report.
- `upgrade` with no names upgrades each installed, outdated formula the policy
  admits, one at a time, stopping immediately if a containment report awaits
  delivery, verified policy is lost, or containment enters breach or unknown.
  `upgrade <formula>`, `install <formula>` and `uninstall [--cask] <name>` each
  run as one policy-checked containment operation.
- Cask install stays fail-closed, and cask upgrade stays an operation the
  administrator sends from the console. Other mutating subcommands (`reinstall`,
  `tap`, `untap`, `cleanup`, `autoremove`, `link`, `unlink`, `pin`, `unpin`,
  `migrate`, `postinstall`, `fetch`, `update-reset`, `services`) and options
  are refused.
- `bundle` (or `bundle install`) installs from a Brewfile. The CLI reads the
  file as you, without running it as Ruby, and sends each formula as the same
  request as `brew install`, or `upgrade` for an outdated one unless you pass
  `--no-upgrade`. A refused formula is named with the reason and the others
  still install. An installed cask is left alone and a missing one is refused.
  Other entry types, taps included, are named and skipped. The CLI reads
  comments, blank lines and entries written as `type "name", key: value`, with
  or without brackets, where each value is a literal. It stops at the first line
  that is anything else, such as a condition, a block or `cask_args`, and names
  it, so put plain entries first. Options on an entry are not applied, and a
  formula with `args` is refused. `--file`, `--global` and `--upgrade` work;
  other `bundle` subcommands are refused.

In Settings, **Homebrew** > **Allow local Homebrew changes** is on by
default. Turning it off blocks local writes once the Mac applies the signed
policy. It does not change scheduled or remote work.

Homebrew takes a lock in the prefix to update itself and to refresh package
data, even for a command that changes nothing. Your account cannot take that
lock, so the launcher also sends reads such as `outdated`, `info`, `search`
and `deps` to the CLI. The daemon runs them as the service account and returns
their standard output and exit status. They accept package names and a fixed
set of options, never a file or URL, which Homebrew would load as code.
`outdated` compares against the data from the last managed `brew update`.

Reads of local state, such as `list` and `config`, run native Homebrew as you,
with its automatic update and package data refresh turned off. A working
`brew list` does not prove that your shell is using the launcher or that
policy allows a change.

`doctor` is refused because its advice assumes your account owns the prefix;
use `brewmdm doctor`. `exec` is refused because it can install packages outside
the policy.

### Troubleshoot local `brew` commands

If you see `Cellar is not writable`, a permission error for a Homebrew lock,
or advice to change ownership, do not use `chown` or `sudo brew`. The managed
prefix is not meant to be writable by your account. First check how your shell
resolves `brew`. In a fresh login shell on a Mac with the active launcher,
`command -v brew` should print `/opt/brewmdm/bin/brew`.

Run `/usr/local/bin/brewmdm doctor` to check the installation. A failure on
`path-shim-intact` means the packaged template, active launcher or PATH entry
is missing or does not match what the agent expects. Ask your administrator to
check the signed agent installation. `path-shim-intact` checks the installed
files only. A failure on `brew-resolves-to-managed-command` means a fresh
login shell of yours resolves `brew` to another command, so your local
changes bypass BrewMDM: check your shell profile for an alias, shell function
or PATH setting that takes precedence. `doctor` starts your own login shell
(`zsh` or `bash`, from `SHELL`) as an interactive shell with no input, asks it
`type brew` and gives up after ten seconds; any other shell, or a shell that
cannot be read, is reported as not tested and never as a pass.

Use the subcommand first, as in `brew upgrade`. The launcher sends a write
with leading options to the CLI for refusal. It never drops an option and
runs the change anyway. Calling the native executable directly bypasses the
launcher. A refused or failed **forwarded** request starts with "This
Homebrew prefix is managed by BrewMDM." and gives a next step instead of
showing native Homebrew output. If it says the package policy does not allow
the change, ask your administrator. Changing prefix permissions does not
resolve a policy refusal.

Only a policy refusal names the package policy. `brew upgrade` of a formula
that has no newer version warns that it is already installed, as Homebrew
does, and succeeds. A formula that is not installed, and a change that this
Mac's package mirror settings do not allow, each say so.

A failed command with several packages does not mean none changed. Named
packages are requested one at a time. An `upgrade` without names can upgrade
allowed formulae even when another formula is refused. Check installed or
outdated packages before retrying.

An already-open macOS Bash 3.2 process can retain the old wrapper path in
its command cache. Uninstall leaves a forwarding tombstone at that path
so those invocations can still reach native Homebrew without the observer.

## Fixed installation layout

The active PATH entry is `/etc/paths.d/00-brewmdm`, a root-owned regular file
with mode `0644` and exactly these bytes:

```text
/opt/brewmdm/bin
/opt/homebrew/bin
```

The final newline is required. The filename sorts the entry before other
numeric `paths.d` entries; the two lines remain adjacent and in this order, so
a shell that has not read a user profile resolves the launcher first and a
missing launcher falls through to native Homebrew. The acceptance proof is
resolution order, not the existence of the file: a fresh login shell must
resolve `brew` to the managed command, which `doctor` checks.

PATH order alone does not survive Homebrew's standard shell setup. A user whose
profile runs `eval "$(/opt/homebrew/bin/brew shellenv)"` has the native prefix
prepended after `paths.d` was read, so typing `brew` ran native Homebrew,
which failed on the service-owned prefix. A shell function wins over any PATH
entry, so the installer also owns a system-wide zsh startup file. No user-owned
file is read or modified:

- `/private/etc/zshenv` is a root-owned regular file, mode `0644`, whose first
  line is the marker `# BrewMDM-managed: brew command v1`. macOS ships no such
  file. In an interactive zsh it defines `brew` as a function that runs
  `/opt/brewmdm/bin/brew` when that is executable and otherwise runs
  `command brew`, so a missing launcher never breaks `brew`. Non-interactive
  shells and scripts do not define it.
- The installer writes it after the `paths.d` activation, with the same atomic,
  no-follow, read-back discipline. It replaces the file only while it carries
  the marker. Any other `/etc/zshenv` (an administrator's own file, or a link to
  one) is never replaced or removed: the shim stays active, the installer logs
  `cause=shell-hook-unavailable`, and `doctor` reports the bypass.
- Deactivation (an external manager or an unavailable collision check) and
  uninstall remove the file only while it carries the marker.
- Bash and other shells have no system-wide startup file that runs after a
  user's profile and is not part of macOS, so they are not covered. `doctor`
  reports `brew-resolves-to-managed-command` as failed there. Showing the
  bypass in the console needs a new user-origin status value on the device
  origin route, a protocol and control plane change that is not made here.

A user who later replaces `PATH` explicitly, or defines their own `brew`
alias or function, has opted out of this observation point; the stream is
unavailable for invocations that do not resolve through the launcher, not
zero.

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
POSIX `sh` program with only three top-level actions:

1. start an isolated background pipeline that offers the original argument
   vector to the signed observer on standard input as NUL-delimited fields;
2. when the first argument not starting with a hyphen is one of the fixed
   subcommands that change the prefix or need a lock in it, execute
   `exec /usr/local/bin/brewmdm brew "$@"` (see "Managed prefix and local
   changes");
3. otherwise execute `exec /opt/homebrew/bin/brew "$@"` as the final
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
stdin, stdout, stderr, working directory, terminal, signal and job control, and
exit status exactly as a direct invocation would. The launcher adds only
`HOMEBREW_NO_AUTO_UPDATE` and, for reads of local state,
`HOMEBREW_NO_INSTALL_FROM_API` to its environment. The native path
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
root only lists and removes it. The native child creates Homebrew's default
cache directory (`Library/Caches/Homebrew` under that home) even for
`--version`; root removes exactly that chain of empty directories after the
child, one component at a time and never through a link. A leaf an earlier probe
left holding nothing but that chain is removed before a fresh one is created;
any other residue makes later probes unavailable.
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
2. deactivate `/etc/paths.d/00-brewmdm` and remove the marked zsh hook
   immediately if collision detection or asset validation says the shim must be
   unavailable;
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

## Uninstall ordering and the Bash cache

The supported [`brewmdm-uninstall`](../Installer/brewmdm-uninstall) entry
point invokes the locked install lifecycle. Its `uninstallToTombstone` step
removes `/etc/paths.d/00-brewmdm` and the marked zsh hook, atomically replaces
the launcher at `/opt/brewmdm/bin/brew` with a script that forwards to native Homebrew, and
removes the observer handoff runtime directory. The lifecycle must complete
this step before restoring Homebrew ownership or removing the account, key
and install state. The outer uninstaller continues package cleanup after the
lifecycle returns successfully.

Fresh shells no longer get the shim from `paths.d`. A shell that still has
its pathname cached can use the inactive forwarder without reaching the
observer. Deleting the wrapper instead would break already-open Bash 3.2
shells that have cached it until they run `hash -r` or restart.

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
- the zsh hook: written after activation, rewritten only while it carries the
  marker, left alone when foreign, removed on deactivation and uninstall, and
  in a real interactive zsh winning over a PATH that lists native Homebrew
  first while falling through when the launcher is absent;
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
- the already-open Bash command-hash case: the cached pathname must still
  reach native Homebrew after uninstall without the observer.

Tests must assert both acceptance and refusal paths. Static packaging checks
must reject set-user-ID/set-group-ID bits, unexpected entitlements, a new Mach
service, a new LaunchAgent/LaunchDaemon, a new root-helper responsibility,
shell-profile mutation, a second external-manager detector, or any executable
authority other than `/opt/homebrew/bin/brew` and, for the fixed mutating
subcommands, the signed CLI at `/usr/local/bin/brewmdm`.

## Signed-package live proof boundary

Source tests can prove composition, error independence, lifecycle ordering and
package contents. They cannot prove `path_helper`, `brew shellenv`, Gatekeeper,
quarantine, code-signing, PackageKit replacement, an already-open shell, or the
supported uninstaller on a real installed endpoint.

Live acceptance is separate from source proof. It uses a disposable VM and
records the exact package digest, signing and
Gatekeeper results, fresh zsh/Bash/non-interactive resolution order, no
`brew shellenv` PATH export, observer failure cases, collision skip, Owner
disable/enable convergence, in-place upgrade during repeated invocations, and
supported uninstall against populated service state. It must include an
already-open Bash process that has hashed the wrapper before uninstall. No live
install, upgrade or uninstall result is claimed by this design.

## Design summary

- **New privilege path: no.** The package installer already owns fixed
  root-time filesystem reconciliation. Runtime launcher, observer, socket and
  daemon remain unprivileged; the root helper remains signing-only. There is no
  setuid/setgid component and no user- or server-controlled privileged input.
- **Protocol change: no.** The existing `BrewCommandTelemetryV1` payload,
  generated vocabularies and generated bounds are reused unchanged. Separating
  the consumer-owned HTTP route and recorder instance by observation origin is
  application composition, not a schema or generated-binding change.
- **New Mach service: no.** The handoff is a bounded filesystem Unix datagram
  socket. Local change forwarding adds one method to the daemon's existing status
  XPC service; no launchd MachServices entry or new service process is
  introduced, and the root helper still only signs.

The shipped uninstall path keeps the inactive forwarding tombstone rather
than removing the prefix immediately. This describes the packaged lifecycle,
not a live installed-host result.
