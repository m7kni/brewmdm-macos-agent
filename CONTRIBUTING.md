# Contributing

This repository is unreleased and its interfaces may change while the first
native endpoint boundary is established. Discuss material design changes in a
GitHub issue before implementation.

## Development certificate of origin

Every commit must include a `Signed-off-by` trailer certifying the Developer
Certificate of Origin 1.1:

<https://developercertificate.org/>

Use `git commit --signoff`. Contributions without this certification cannot be
accepted.

## Licence and dependency boundary

Contributions are Apache-2.0. Do not copy AGPL control-plane implementation
code into this repository. Public protocol behavior comes only from the exact
released `m7kni/brewmdm-protocol` dependency; raw Homebrew source normalization is
owned here.

Use strict test-driven development for behavior changes and run:

```bash
Scripts/check.sh
```

Never place credentials, recovery codes, inventory contents, signing material
or other secrets in source, fixtures, logs, issues or workflow configuration.
