---
kind: reference
reader: operator
---

# Network requirements

BrewMDM requires outbound HTTPS. Allow destinations by fully qualified domain name, not IP address:
CDN addresses rotate, and formula, source and cask downloads are not confined to one address range.
No endpoint listener or inbound firewall rule is required for the macOS agent.

## Before the agent runs

Allow the package distribution origin used by your organisation on machines that fetch the initial
BrewMDM installer. This is a distribution choice, not a daemon setting. The package scripts check
for an existing native Homebrew and start the services. The install lifecycle's `brew --version`
probe does not fetch Homebrew or use the agent's Homebrew proxy settings. Once started, the daemon
uses its own enrolment configuration as described below.

Installing Homebrew itself is a separate step: the [upstream installation instructions](https://docs.brew.sh/Installation)
fetch the installer from `raw.githubusercontent.com`. For Apple services such as software downloads,
certificate validation, Device Enrolment and Apple Push Notification service (APNs), allow the
relevant destinations in [Apple's enterprise network requirements](https://support.apple.com/en-us/101555).
These are platform paths, not BrewMDM daemon API origins.

## BrewMDM agent traffic

| Destination | Why it is contacted |
|---|---|
| The HTTPS origin written into the endpoint's BrewMDM enrollment configuration | Enrollment, device authentication, policy, inventory, operations, catalogue, diagnostics configuration, endpoint-log delivery and other control-plane API traffic. Operation offers also use secure WebSocket (WSS) on the same host and port, with an HTTPS long-poll fallback for transport failures. |
| The endpoint-update package route on that same HTTPS origin | Agent-package download. The daemon requests an admitted manifest's package from the configured origin and refuses redirects. No separate agent-package download hostname is needed. |

An optional `approvalOrigin` in that configuration names where the owner's browser approves an interactive
enrollment ([Enrollment transport](enrollment-transport.md)). The agent shows that address and makes no
request to it.

### Agent behind a proxy

The agent leaves proxy selection to the [macOS system defaults used by Foundation](https://developer.apple.com/documentation/foundation/urlsessionconfiguration/connectionproxydictionary).
Configure the proxy in macOS. For a fixed fleet proxy, deploy Apple's
[Global HTTP Proxy payload](https://github.com/apple/device-management/blob/release/mdm/profiles/com.apple.proxy.http.global.yaml)
on the device channel. Set `ProxyType` to `Manual`, `ProxyServer` to the unauthenticated proxy's
public IP address and `ProxyServerPort` to its port. Leave `ProxyUsername` and `ProxyPassword` unset.
Allow the Mac to reach the proxy and allow the destinations above through it. For proxy-only access,
block direct egress at the network boundary. Keep the configured HTTPS origin and normal TLS
verification - the proxy does not replace the origin's identity.

BrewMDM does not supply proxy credentials or set a proxy auto-configuration (PAC) URL. If you use
PAC in macOS, also allow the Mac to fetch the configured PAC URL. Check from the non-login `launchd`
daemon: a working browser does not show what proxy the daemon will use.

[Enrolment](https://github.com/m7kni/brewmdm-macos-agent/blob/main/Sources/BrewMDMEnrollmentTransport/URLSessionEnrollmentHTTPTransport.swift)
and [agent API requests](https://github.com/m7kni/brewmdm-macos-agent/blob/main/Sources/BrewMDMReportingTransport/URLSessionAgentHTTPTransport.swift)
use separate ephemeral sessions. The operation WebSocket uses the API session configuration in a
separate session. [Endpoint update polling and package downloads](https://github.com/m7kni/brewmdm-macos-agent/blob/main/Sources/BrewMDMDaemon/BrewMDMDaemonEndpointUpdateComposition.swift)
use their own ephemeral sessions, with the same proxy default. Ephemeral sessions affect cache,
cookie and credential persistence, not whether macOS chooses a proxy. The hosted routing fixture
checks whether these transports send `CONNECT` to a loopback proxy with fixed settings and with a
locally served PAC file. It sets the proxy on each test session, not on the Mac. It does not replace
a check of the settings that `launchd` actually sees, or an end-to-end download through a proxy.

The wave.7 test agent ran under `launchd` as the non-login service account on macOS 27.3. A
fixed system proxy and a PAC file were configured separately with `networksetup`, not with a
configuration profile. What was observed:

| Path | Proxy evidence |
|---|---|
| Device session, inventory, device facts, configuration reads and update resolve | Requests succeeded via the fixed proxy and via PAC. When the fixed proxy refused the connection, no agent request reached the origin. When the PAC-selected proxy refused it, requests still reached the origin directly. |
| Operation WebSocket | A long-lived tunnel matched the duration of the stream with both fixed proxy and PAC. This suggests, but does not independently verify, that the WSS upgrade used that tunnel. |
| Enrolment and agent package downloads | Use Foundation defaults, but neither an enrolment request nor an actual package transfer was exercised. Resolving an update is not downloading a package. |
| Homebrew | Uses separate proxy settings, described below. The daemon experiment did not exercise Homebrew downloads. |

The experiment did not cover profile-delivered settings, authenticated proxies or an unreachable
PAC file. Treat the results as observations, not guarantees. To enforce proxy-only access, block
direct egress at the network boundary.

To verify a profile-delivered proxy, use a dedicated lab Mac already enrolled against a test
HTTPS origin. Install the manual profile above as the Mac's only source of proxy settings. Keep
its direct access to the test origin blocked throughout. Use a test device identity and do not
intercept TLS.

1. Allow the proxy to tunnel `CONNECT` requests only to the test origin. Record the output of
   `scutil --proxy`, which shows the system proxy settings the agent reads for Homebrew, including
   any bypass list the profile adds. Restart the `launchd` daemon and match the proxy's tunnel
   record with a fresh successful `POST /agent/v1/authentication/session` in the test control plane's
   log. A tunnel alone does not show that HTTPS succeeded.
2. Keep the profile and direct-access block in place. Make the proxy refuse the test origin and
   restart the daemon again so it cannot reuse a tunnel. In the same observation window, check
   that the proxy records refusals and no fresh device session succeeds at the origin.
3. Restore proxy permission and confirm that a fresh device session succeeds again. Record the
   macOS and agent versions, that the profile supplied the proxy, and the times and outcomes of
   the proxy and API observations. Do not record credentials. Remove the test profile and
   temporary network rules at the end of the lab window.

This check covers daemon HTTPS requests. A successful HTTPS request does not verify a WSS upgrade,
PAC, enrolment, agent package downloads or Homebrew downloads.

## Homebrew traffic during agent-invoked operations

Homebrew owns its download paths. The normal defaults include:

| Destination | Why it is contacted |
|---|---|
| `formulae.brew.sh` | Formula and cask API metadata. |
| `ghcr.io` and the download hosts referenced by its redirects | Bottle manifests, bottle archives and Homebrew's portable Ruby when needed. |
| `github.com` and GitHub content/archive hosts | Repositories and source archives where a formula or tap uses GitHub. |
| `api.github.com` | Online attestation lookups when Homebrew verifies bottle attestations using the GitHub CLI. |
| The source URL declared by a formula | Source or binary artifacts when no suitable bottle is used. This is not a closed hostname set. |
| The vendor URL declared by a cask | Application downloads. This is deliberately arbitrary vendor infrastructure and is not a closed hostname set. |

Consequently, a fixed FQDN allowlist can cover the BrewMDM control plane and the common Homebrew
services, but it cannot cover all possible formula and cask artifacts. Organisations needing closed
egress should restrict the managed catalogue to content reachable under their network policy.
Homebrew's own mirror controls are not available as managed Homebrew settings; a customer mirror is
assigned instead (below). Where `HOMEBREW_ARTIFACT_DOMAIN` is set independently, use
`HOMEBREW_ARTIFACT_DOMAIN_NO_FALLBACK` to prevent fallback to alternate artifact URLs.
`HOMEBREW_BOTTLE_DOMAIN` covers bottles only.

## Managed taps and Git configuration

The shipped macOS agent refuses remote tap offers without acknowledging them or starting Homebrew.
You do not need to allow a network destination solely because it is configured for a managed tap.

The inactive managed tap launcher only accepts a canonical HTTPS URL for a new, non-core tap.
It refuses conflicting Homebrew environment files and will not adopt an existing tap, even if
that tap lists the same origin. The launcher sets the Git policy inside Homebrew, after Homebrew's
environment reset. For the tap clone, Git skips system and user configuration, cannot prompt for
credentials and does not follow HTTP redirects. Before cloning, the launcher asks Git to resolve
the URL without connecting. The clone does not start unless that full URL, including the repository
path, matches the admitted URL exactly.

This check is not a network allowlist. It does not pin DNS or IP addresses, cover Homebrew startup
traffic such as portable Ruby setup, or revalidate a tap's origin during later Homebrew runs.
In ordinary package operations Homebrew can drop the agent's `GIT_*` settings, and a sandboxed
cask Git download can use the service account's home instead of the isolated launch home. Use
network controls to enforce egress restrictions.

## Customer mirror assignments

While the endpoint holds a customer mirror assignment from the control plane, every package brew run
the agent starts runs inside a network boundary: inventory, formula metadata, dependency prediction
and re-prediction, licence evidence, read-only remote commands and the operation itself.

- `HOMEBREW_API_DOMAIN` and `HOMEBREW_ARTIFACT_DOMAIN` carry the mirror's exact API and artefact base
  URLs, with `HOMEBREW_ARTIFACT_DOMAIN_NO_FALLBACK=1`.
- `HOMEBREW_CACHE` points at a cache scoped to that assignment, under `homebrew-mirror` in the
  service-account home. Metadata fetched from the public API before the assignment, or under an
  earlier materialisation plan, is never read under it.
- `HOMEBREW_CURLRC` points at a curl configuration that lets curl connect directly to the two mirror
  hosts only, and over HTTPS only. Every other destination, a redirect target included, is sent to a
  proxy socket that does not exist, so it cannot connect.

The curl configuration is what stops Homebrew's own fallback. When a request to `HOMEBREW_API_DOMAIN`
fails, Homebrew retries the public `formulae.brew.sh` API, and no Homebrew setting turns that retry
off. Under the boundary the retry cannot connect, so the brew run fails instead of reading public
metadata. The mirror hosts must therefore be reachable directly, not only through a proxy.

The curl configuration covers curl only. Homebrew also reads its own `HOMEBREW_` settings, and some
of them move it off the mirror by a path curl never sees: `HOMEBREW_NO_INSTALL_FROM_API` or
`HOMEBREW_CORE_GIT_REMOTE` makes it clone `homebrew/core` over Git, which ignores the curl
configuration. So under a mirror assignment:

- A secret binding may name only a Homebrew credential (`HOMEBREW_GITHUB_API_TOKEN`,
  `HOMEBREW_DOCKER_REGISTRY_TOKEN`, `HOMEBREW_DOCKER_REGISTRY_BASIC_AUTH_TOKEN`) among `HOMEBREW_`
  names. A binding for any other `HOMEBREW_` name ends the operation as `target-denied` after the
  start and before Homebrew launches. Secret bindings that are not `HOMEBREW_` names are unaffected.
- A managed Homebrew configuration may use any of its settings except
  `HOMEBREW_VERIFY_ATTESTATIONS`. Attestation verification runs `gh attestation verify`, which talks
  to GitHub directly, and the mirror serves no attestations, so a policy that demands it cannot be met
  under the mirror. An install or upgrade under that policy is refused with the reason
  `mirror-admission-refused` before any brew run. Attestations are not switched off silently.
- The agent checks the environment it passes to every brew child just before it starts it, and
  refuses to start a child carrying any other `HOMEBREW_` name.

Homebrew also loads `brew.env` files after the environment, and their `HOMEBREW_` lines override it,
the boundary's values and `HOMEBREW_CURLRC` included. Homebrew 7.0.17 reads, in this order,
`/etc/homebrew/brew.env`, `/opt/homebrew/etc/homebrew/brew.env` and a user file: `$HOME/.homebrew/brew.env`
for the read-only runs (the service-account home, `/private/var/db/brewmdm/.homebrew/brew.env`), and
`homebrew/brew.env` under the child's `XDG_CONFIG_HOME` for package runs (their isolated execution
home). Under a mirror assignment the agent reads all three before every brew run and before a remote
operation starts, following symbolic links as Homebrew does:

- `/usr/local/bin/brew` must not lead to the agent's Homebrew. When it is a symbolic link into the
  `/opt/homebrew` repository, Homebrew switches its prefix to `/usr/local`, whoever starts it, and
  loads `/usr/local/etc/homebrew/brew.env` instead of the `/opt/homebrew` file. The agent refuses
  rather than reading that file, because the owner of `/usr/local` need not be root. A
  link that cannot be resolved refuses too; a link to another Homebrew (an Intel one under
  `/usr/local/Homebrew`) is fine. An `/opt/homebrew/bin` that is itself a link out of the prefix
  refuses for the same reason.
- An absent file, or a dangling link, is fine.
- A file that is unreadable, not a regular file, or larger than 64 KiB refuses.
- Every `HOMEBREW_` line (after the blanks and tabs the shell strips, and whatever the case) must be
  exactly `NAME=value` with `NAME` one of the permitted managed settings. When `NAME` is a variable
  the agent sets itself, the line must repeat the agent's own value for a permitted managed setting
  or a baseline name, byte for byte (the agent sets `HOMEBREW_NO_ANALYTICS`, `HOMEBREW_NO_ASK`,
  `HOMEBREW_NO_AUTO_UPDATE`, `HOMEBREW_NO_ENV_HINTS` and `HOMEBREW_NO_INSTALL_CLEANUP` to `1`); a
  boundary name or a credential is never admitted. Any other line refuses, including
  `HOMEBREW_CURLRC=`, a name without `=`, and an empty `HOMEBREW_NO_AUTO_UPDATE=`, which would switch
  Git auto-update back on.
  Comments, blank lines and lines that are not `HOMEBREW_` names are ignored. A file holding a NUL
  byte refuses.
- A refusal ends a remote operation with `mirror-admission-refused` before any brew run, and stops
  any other brew run from starting. Remove the line, the link or the assignment to continue.
- Each refusal writes one unified log error, subsystem `app.brewmdm`, category `containment`:
  `mirror-brew-environment-refused file=<file> reason=<reason>`. The file is `system`, `prefix`,
  `userHome`, `userXDG`, `prefixBin` or `usrLocalBrew`; the reason is `unreadable`, `oversized`,
  `unpermittedLine` or `prefixSwitch`. Nothing read from a file is logged.

All of this is checked just before the child starts, so an account that can rewrite a file, or create
the `/usr/local/bin/brew` link, in the gap can still win. The files under `/etc` and `/opt/homebrew`
need an administrator, who can replace Homebrew itself. `/usr/local/bin` is root's on a clean Mac, but
an Intel Homebrew installation gives it to the account that installed it. Without a mirror assignment
none of this is checked.

Proxy variables cannot widen the boundary: the curl configuration's `proxy` and `noproxy` options
take precedence over `https_proxy`, `all_proxy` and `no_proxy`.

The `noproxy` list is matched as curl matches it: a listed host also lets its subdomains connect
directly. A mirror at `mirror.example.internal` therefore also lets curl reach
`any.mirror.example.internal` directly, for example after a redirect. Those names are in the mirror
owner's DNS zone; use a mirror host name with no other hosts beneath it.

The mirror serves formula bottles only, so a cask install or upgrade is refused before any brew run.
A remote operation runs public Homebrew only after the control plane answers that the device has no
mirror assignment. When the endpoint cannot tell, because it cannot identify itself or reach the
assignment route and holds no assignment, or when the boundary cannot be set up, the operation is
refused with the reason `mirror-admission-unavailable` before any brew run.

A selected mirror also blocks local and scheduled formula installs and upgrades. Those operations
have no remote delivery attempt to admit. If the mirror first appears at launch, the process runner
refuses the launch rather than starting Homebrew under either the mirror or the public defaults.
Formula uninstall does not fetch a bottle and can still run under the retained mirror boundary.

The current online exchange admits a specific object at the control plane. It does not prove which
bytes Homebrew installs: the child receives the formula name and assignment coordinates, not the
admitted URL and digest. The control plane checks materialisation expiry when it admits the object,
but the response does not give the Mac that deadline to check later. Do not treat this path as
exact-object offline admission. That requires an enforceable deadline and a consumer that uses only
the admitted object, verifies its bytes and refuses on mismatch rather than letting Homebrew choose
a replacement.

## Homebrew behind a proxy

Homebrew does not use the daemon's Foundation sessions or inherit proxy variables from a
signed-in user's shell. For public Homebrew runs, including inventory, metadata, read-only commands
and package operations, the agent can pass macOS's static HTTP and HTTPS forward proxies as
`http_proxy` and `https_proxy`, each for its own destination scheme, with the list of hosts and
domains that bypass the proxy as `no_proxy`. macOS keeps `*.local` and `169.254/16` in that list
by default, which Homebrew receives as `no_proxy=local,169.254.0.0/16`.

The bypass list is rewritten in the form curl reads. curl matches a listed name and every name
beneath it, so `*.example.com` and `.example.com` both become `example.com`, which also covers
`example.com` itself. An IPv4 range in the short form macOS accepts (`10/8`) is written out in full
(`10.0.0.0/8`), and IPv6 addresses lose their brackets. curl reads address ranges from version 7.86.0;
an older curl treats one as a host name that never matches and sends that address to the proxy.

The agent does not translate PAC, automatic discovery, SOCKS settings, macOS's setting to exclude
simple hostnames, or a bypass entry curl cannot express, such as a wildcard inside a name, a port or
a scoped IPv6 address. If any of those are configured, it adds no proxy default at all.

### Managed public Homebrew proxy

The macOS reader can accept a Brew Configuration v3 proxy block. The control plane does not
publish that block, so you cannot configure it in the console. Continue to use macOS system proxy
settings for the agent and for Homebrew's system default. BrewMDM does not offer managed proxy
authentication. If your organisation uses proxy authentication, keep its configuration in macOS.
Do not assume a login user's proxy credentials are available to a daemon or to Homebrew.

The block accepts `http_proxy`, `https_proxy`, `all_proxy` and `no_proxy`. Proxy URLs must name a
public IPv4 or bracketed IPv6 literal and an explicit port, with no credentials. `http_proxy` and
`https_proxy` accept HTTP and HTTPS proxies; `all_proxy` also accepts SOCKS5. An optional `no_proxy`
is a comma-separated list of public IP literals, with IPv6 unbracketed. An empty list is valid.
Names, address ranges and wildcards are refused. Private and other special-purpose addresses are
also refused, even when the special-purpose allocation is globally reachable. The reader checks
addresses as written; it does not check that they are reachable.

The verified block replaces the entire macOS proxy default for eligible public Homebrew runs,
including a contained, forwarded `brew update`. Omitted keys are not filled from macOS. The agent
refuses to launch under the block if a `brew.env` proxy assignment would override it or the files
cannot be checked. The block does not apply to the agent's own requests or to customer mirrors.

### System defaults and local Homebrew settings

Do not bind an endpoint secret to a proxy variable. The agent refuses the Homebrew launch if a
binding names `http_proxy`, `https_proxy`, `all_proxy`, `ftp_proxy` or `no_proxy`, regardless of case
or value. Remove the binding and use the macOS settings instead.

A lower-case proxy assignment in a `brew.env` file Homebrew would load suppresses every system
default, not just the one for the matching scheme. For example, `no_proxy=` alone in
`/etc/homebrew/brew.env` stops the agent from passing any system default. If you want Homebrew to
use the macOS proxy, remove conflicting proxy assignments from the files it loads. If the agent
cannot identify or read these files, it also omits every default. The public run can still start,
so enforce proxy-only access at the network boundary. Homebrew cannot use a PAC URL as a proxy
variable. Use a fixed, unauthenticated system proxy for its downloads.

This is a child environment default, not an egress policy. The launch fixture checks the variables
received by an install child. It does not show that Homebrew, Git or a vendor's downloader actually
used a proxy. Customer mirror assignments do not get this default.

If you already manage Homebrew proxy settings outside BrewMDM, they do not configure the agent API.
[Homebrew 7.0.17's launcher](https://github.com/Homebrew/brew/blob/7.0.17/bin/brew) keeps the names
below when it filters its environment, but not every download tool uses them.

| Name | Meaning to Homebrew |
|---|---|
| `https_proxy` | Proxy for HTTPS URLs, which is nearly all Homebrew traffic. |
| `http_proxy` | Proxy for plain HTTP URLs. |
| `all_proxy` | Proxy for any scheme without its own variable, usually SOCKS5. |
| `no_proxy` | Comma-separated hosts and domains reached directly. |

Use the lower-case names. Homebrew does not load upper-case proxy names from `brew.env`, even
when it would keep some of those names from the inherited child environment.

When checking for conflicts, look at the system and prefix files as well as the service account's
file for read-only runs. Package runs have their own isolated home. A signed-in user's file does
not configure the service. Homebrew normally loads the prefix and user files after the system file,
but can reload the system file last when `HOMEBREW_SYSTEM_ENV_TAKES_PRIORITY` is set there. Never
put credentials in `brew.env`.

A customer mirror assignment ignores all four names for `curl`: the mirror hosts must be
reachable directly, as described above.

The Homebrew proxy settings above do not change how the BrewMDM agent itself connects.
