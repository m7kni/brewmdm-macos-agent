---
kind: explanation
reader: operator
---

# Command Line Tools

In the companion, open Diagnostics and choose **Check this Mac** under Command Line Tools.
The check asks the daemon what it can see as its non-root service account. It does not install
anything or send the observation to the fleet console. Fleet reporting needs a protocol change:
an extra field would make the current device-facts report invalid.

You can leave Diagnostics while the check runs and return to see its result. The companion keeps
the result while it is running. Choose **Check again** to request a fresh observation.

The detector lives in `Sources/BrewMDMInventoryCollector/CommandLineToolsProbe.swift`. Code that
needs the same observation, such as a local Homebrew bootstrap, should reuse it.

## What the detection means

The installed files decide, not the package receipt. Apple's removal instructions delete the
directory and keep the receipt, so a receipt alone proves nothing. The tools count as installed
when both programs that Homebrew checks for are there: its runtime looks for `clang` and its
installer looks for `git`. If exactly one is present and the other is missing or unusable, the
companion reports an incomplete installation so an administrator can investigate before deploying
again. A path that cannot be inspected is undetermined, never evidence of a partial installation.

The local check does not look up a package receipt. An unknown version does not mean the tools are
missing. Comparing a known version with a minimum is a server decision, because the minimum depends
on the macOS release.

The detection does not cover the tools inside Xcode, and it never runs a developer-tool command.
On a Mac without the tools, `git` and `xcode-select --install` ask the signed-in user to install
them.

Missing tools do not always stop Homebrew. Its documentation says that on Apple silicon casks and
bottles install without developer tools, and that building a formula from source needs the tools
or Xcode. A posture finding should say that.

## What a Python script needs

The agent runs Python scripts only with the `python3` in `/Library/Developer/CommandLineTools`.

- It never uses the `python3` from Homebrew or from inside Xcode, and it does not install the tools
  for the script. Without them the result is `interpreter-unavailable`.
- Python starts with `-I`. It ignores `PYTHON` variables and packages that a person installed for
  themselves. It can load packages that an administrator installed for everyone.
- The root script job adds one condition: only root may be able to change the interpreter and those
  packages. Otherwise it reports `interpreter-unavailable` too.

Use `zsh` or `bash` for a script that must run on every Mac.

## Why the agent does not install them

The service account is not root and the root helper runs no commands, so installing the tools is
the device-management service's job.

Apple offers no device-management software update for them:

- The `AvailableOSUpdates` and `ScheduleOSUpdate` commands are removed in macOS 27, which is the
  oldest macOS this agent supports.
- The software update enforcement declaration names an operating system version and build only,
  and the pending update status item reports only those.

That leaves a signed package. Apple publishes the tools as an installer package behind a developer
sign-in, so an administrator downloads it and hosts it.

Sources: Apple's [device management schema](https://github.com/apple/device-management), Apple's
[installing the command-line tools](https://developer.apple.com/documentation/xcode/installing-the-command-line-tools)
and Homebrew's [installation requirements](https://docs.brew.sh/Installation).
