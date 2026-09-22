# Reading an endpoint

How to find out what a running agent actually is and what it actually did, and
the two checks that look authoritative while silently confirming whatever you
already believed. Both of those cost most of a day on macos-agent#47.

## Export one support bundle

The CLI exports one bounded text artifact to standard output. Save that output
as the file you attach to a support conversation:

```sh
brewmdm-cli export-diagnostics > brewmdm-diagnostics.txt
```

In the app, open **Diagnostics** and choose **Export diagnostics bundle**. The
two surfaces use the same artifact shape: recent agent events from the last
24 hours at the current diagnostics level, a sanitized status snapshot, the
applied policy revision id, and build/runtime versions. The bundle is a single
text file; it does not collect an arbitrary directory or command output.

The artifact's `[excluded from this artifact]` section is a closed privacy
contract. It excludes:

- enrollment codes and verification URLs;
- device, instance, operation, request and session identifiers;
- policy contents, package inventory and raw command output;
- administrator contact details and user names;
- credentials, tokens, private keys and environment variables;
- arbitrary filesystem paths and other personal data.

## Query the log store; do not stream it

```sh
identifier_prefix=app.brewmdm # production; use uk.brewmdm for test
ssh macos27 "/usr/bin/log show --predicate 'subsystem == \"$identifier_prefix\"' --last 24h --style compact --info"
```

**Pass `--info`, or you will not see half of what is there.** `log show` displays
only default, error and fault by default. The counts below are retained historical
macOS 26 evidence, not a current support instruction. Over the same 24
hours: 81 records without the flag, 148 with it. Every `info`-level event the
agent emits — `daemon-started`, `session-established`, `policy-converged`, and
`endpoint-update-trust-lineage`, which is the first thing worth reading — is in
the store and hidden without it. Add `--debug` as well for debug records, which
additionally need the mode change below.

**`/usr/bin/log`, never bare `log`.** zsh has a builtin of that name, and
`ssh host '…'` runs the login shell, which is zsh on current macOS. A bare
`log show …` therefore never reaches the logging CLI:

```
zsh:log:1: too many arguments
```

That error was read as "the endpoint persists nothing", and it produced a
standing belief that only `log stream` could see BrewMDM records — which added a
340-second live capture, timed to straddle a 300-second poll, to every round of
a diagnosis. The records were there the whole time. Historical verification on
2026-08-10 used macOS 26; current diagnosis uses the supported macOS 27-or-later
host:

```
$ log config --status --subsystem "$identifier_prefix"
Mode for 'app.brewmdm'  INFO PERSIST_DEFAULT …

$ /usr/bin/log show … | awk '{print $3}' | sort | uniq -c     #  81 E
$ /usr/bin/log show … --info | awk '{print $3}' | sort | uniq -c     #  81 E   67 I
```

`error` and `info` are both retained with no configuration; `--info` only
controls whether `log show` prints the second group. `debug` is different: it is
not captured at all until

```sh
sudo log config --mode "level:debug" --subsystem "$identifier_prefix"
```

so that part of the original belief was correct.

`log stream` is still the right tool for watching something happen live. It is
the wrong tool for finding out what already happened.

## Ask the binary what it is; do not ask its packaging

The build variant is a **compile-time define**. It selects the endpoint-update
trust roots, the signature verifier, and whether `BrewMDMProtocolTestTrust` is
linked at all. Nothing outside the binary knows which branch a build took.

These do **not** answer the question, and each has produced a confident wrong
answer:

| Check | What it actually reports |
| --- | --- |
| `pkgutil --pkg-info <prefix>.agent.<variant>` | the compiled variant's identifier (`uk.brewmdm.agent.test` or `app.brewmdm.agent.production`) |
| the artifact filename | the same shell variable |
| `BrewMDMAgentBuild.variant` | the define as seen by `BrewMDMBuild`, which is a different target |
| `strings` finding a trust root's public key | that the key is present, not that anything consults it |

The binary answers it, but only through the demangler:

```sh
nm -a brewmdmd | awk '{print $NF}' | grep '^_\$s' | grep StagingComposition \
  | xcrun swift-demangle | grep -o 'EndpointUpdate\(Test\|Production\)RootSignatureVerifier'
```

**A literal `grep EndpointUpdateProductionRootSignatureVerifier` over `nm` output
returns zero on a binary that uses it.** The verifier reaches the symbol table
only as a generic argument of the staging composition's type metadata, mangled
with word substitutions (`AA0dC31ProductionRootSignatureVerifierV`). That grep
was run four times on macos-agent#47 and confirmed the wrong conclusion each
time, while the daemon was compiled for the production lineage inside a package
labelled `test`.

`Scripts/check-build-variant-consistency.sh` now runs this assertion in the gate,
so a daemon compiled for the wrong verifier cannot reach a notarisation. The
release packager separately links a tiny query to the compiled `BrewMDMBuild.o`
and asks `BrewMDMAgentBuild.variant.installerPackageIdentifier` for the installer
identifier. It refuses if that compiled answer disagrees with the requested
shell label, before it signs any payload or submits anything to notarisation.
Run the daemon check by hand against any binary you are unsure of:

```sh
Scripts/check-build-variant-consistency.sh Package.swift .build/release/brewmdmd test
```

Note that `Packaging/test-package-skeleton.sh` deliberately rebuilds
`.build/release` as `production` on its way past, so after a full `just check`
the binary on disk is a production build whatever variant the gate ran under.

Since `54a093c` the daemon states it itself, once, before its first poll:

```
event=endpoint-update-trust-lineage lineage=test-only
```

That line is asked of the verifier rather than of any proxy for it, and it is
the first thing to read when an endpoint refuses manifests.

## Reading an endpoint-update refusal

Every poll failure is one record. `stage` says which call, `cause` says which
guard, and neither is inferred from the error type alone.

```
event=endpoint-update-poll-failed stage=admission cause=signature-mismatch
```

| cause | What it means |
| --- | --- |
| `manifest-undecodable` | the bytes did not parse |
| `trust-root-unknown` | **this build cannot verify that lineage at all** — check `lineage=` first |
| `signature-mismatch` | the lineage is right and the signature still failed |
| `package-identifier-mismatch`, `developer-team-mismatch` | the manifest targets a different build |
| `agent-version-out-of-range`, `macos-version-out-of-range` | the compatibility window excludes this endpoint; see `endpoint-update-release.md` |
| `manifest-expired`, `rollback-floor` | the manifest is no longer admissible |

A `signature-mismatch` also carries `digest=`, the digest this endpoint computed
over the manifest's canonical signed bytes. The server publishes the same value
for the same manifest in the rollout document, so comparing the two settles
whether the endpoint framed what was signed:

```sh
psql -c "select manifest_id, manifest_digest from endpoint_update_release_manifests"
```

The digest is base64url; the column is `bytea`. They match when the base64url
value decodes to the stored bytes.

## Verifying a manifest off the endpoint

Link the compiled protocol and trust modules rather than reimplementing the
signed-byte framing. A hand-written reimplementation verified a manifest that the
shipped daemon refused, on the same hardware, and the discrepancy was the whole
bug — the reimplementation was not consulting what the daemon consulted.

```sh
P=.build/out/Products/Release
swiftc -O -I "$P" "$P/BrewMDMProtocol.o" "$P/BrewMDMProtocolTestTrust.o" -o verify verify.swift
```

Build it on any Mac and run it on the endpoint; a binary built for the deployment
target runs on both lab VMs.
