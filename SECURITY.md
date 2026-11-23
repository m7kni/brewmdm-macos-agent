# Security policy

## Reporting a vulnerability

Use GitHub's private vulnerability reporting for this repository. Do not open
a public issue for a suspected vulnerability and do not include credentials,
recovery material, inventory contents or signing secrets in a report.

The repository is unreleased. There is currently no supported version or
security-backport window. Reports are still assessed promptly because this
code is intended to become endpoint software.

## Security boundary

The endpoint separates authority across processes: a non-root daemon owns
enrolment, reporting and policy; a non-root containment executor performs the
bounded Homebrew operations policy admits; a root helper only signs; and a root
apply and install lifecycle handles the installer, uninstaller and self-update.
The companion app and CLI reach the daemon only over typed, code-signature-pinned
XPC. No process gains a new network peer, privilege path, mach service, signing
purpose or release authority without a separately reviewed issue contract, and
Secure Enclave is never used.
