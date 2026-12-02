# Command Line Tools

The agent has one detection of Apple's Command Line Tools package, in
`Sources/BrewMDMInventoryCollector/CommandLineToolsProbe.swift`. Nothing reports it yet: the
device-facts contract is closed, so an extra member would make the whole report invalid until the
protocol defines one. Any other code that needs the state, such as a Homebrew bootstrap, uses this
detection rather than a second one.

## What the detection means

The installed files decide, not the package receipt. Apple's removal instructions delete the
directory and keep the receipt, so a receipt alone proves nothing. The tools count as installed
when both programs that Homebrew checks for are there: its runtime looks for `clang` and its
installer looks for `git`. A path that cannot be inspected is undetermined, never absent.

The version is the receipt's own string, unchanged. Installed tools can have no receipt, and then
the version is unknown. Comparing it with a minimum is a server decision, because the minimum
depends on the macOS release.

The detection does not cover the tools inside Xcode, and it never runs a developer-tool command.
On a Mac without the tools, `git` and `xcode-select --install` ask the signed-in user to install
them.

Missing tools do not always stop Homebrew. Its documentation says that on Apple silicon casks and
bottles install without developer tools, and that building a formula from source needs the tools
or Xcode. A posture finding should say that.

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
