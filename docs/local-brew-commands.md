---
kind: explanation
reader: user
---

# Local brew commands on a managed Mac

This page covers what happens when you run `brew` on a Mac that BrewMDM
manages, and what to do when a command fails. The
[command PATH shim contract](brew-command-path-shim.md) describes how the
launcher is built and installed.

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

## Troubleshoot local `brew` commands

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
