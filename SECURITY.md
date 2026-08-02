# Security policy

## Reporting a vulnerability

Use GitHub's private vulnerability reporting for this repository. Do not open
a public issue for a suspected vulnerability and do not include credentials,
recovery material, inventory contents or signing secrets in a report.

The repository is unreleased. There is currently no supported version or
security-backport window. Reports are still assessed promptly because this
code is intended to become endpoint software.

## Security boundary

The current code may read local Homebrew inventory only. It must not gain
network, enrollment, persistence, package-mutation, daemon, XPC, privileged or
release authority without a separately reviewed issue contract.
