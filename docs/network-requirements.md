# Network requirements

BrewMDM requires outbound HTTPS. Allow destinations by fully qualified domain name, not IP address:
CDN addresses rotate, and formula, source and cask downloads are not confined to one address range.
No endpoint listener or inbound firewall rule is required.

## BrewMDM agent traffic

| Destination | Why it is contacted |
|---|---|
| The HTTPS origin written into the endpoint's BrewMDM enrollment configuration | Enrollment, device authentication, policy, inventory, operations, catalogue, diagnostics configuration, endpoint-log delivery and other control-plane API traffic. Operation offers also use secure WebSocket (WSS) on the same host and port, with an HTTPS long-poll fallback for transport failures. |
| The endpoint-update package route on that same HTTPS origin | Agent-package download. The daemon requests an admitted manifest's package from the configured origin and refuses redirects. No separate agent-package download hostname is needed. |

The agent's enrollment, API, operation WebSocket and endpoint-update sessions leave proxy selection
at the Foundation system default. BrewMDM does not supply its own proxy or proxy auto-configuration
(PAC) settings for these sessions. Ephemeral sessions change cache, cookie and credential persistence,
not that default.

## Homebrew traffic during agent-invoked operations

Homebrew owns its download paths. The normal defaults include:

| Destination | Why it is contacted |
|---|---|
| `formulae.brew.sh` | Formula and cask API metadata. |
| `ghcr.io` and the download hosts referenced by its redirects | Bottle manifests and bottle archives. |
| `github.com` and GitHub content/archive hosts | Tap metadata and source archives where a formula or tap uses GitHub. |
| The public HTTPS remote configured for a managed tap | Tap metadata. Such a remote is not limited to GitHub. |
| The source URL declared by a formula | Source or binary artifacts when no suitable bottle is used. This is not a closed hostname set. |
| The vendor URL declared by a cask | Application downloads. This is deliberately arbitrary vendor infrastructure and is not a closed hostname set. |

Consequently, a fixed FQDN allowlist can cover the BrewMDM control plane and the common Homebrew
services, but it cannot cover all possible formula and cask artifacts. Organisations needing closed
egress should restrict the managed catalogue to content reachable under their network policy.
Homebrew's own mirror controls are not available through BrewMDM managed configuration. Where
`HOMEBREW_ARTIFACT_DOMAIN` is set independently, use `HOMEBREW_ARTIFACT_DOMAIN_NO_FALLBACK` to prevent
fallback to alternate artifact URLs. `HOMEBREW_BOTTLE_DOMAIN` covers bottles only.

BrewMDM starts Homebrew with a bounded environment. It does not pass ambient proxy variables
(such as `https_proxy` or `no_proxy`) from the service or the signed-in user's shell. Public tap
operations also exclude user and system Git configuration. The managed Homebrew settings do not
accept proxy URLs or PAC settings. These restrictions describe what BrewMDM passes to the child,
not how Homebrew or its download tools resolve proxies on an installed endpoint.

## Proxy verification status

Source tests check that the enrollment and API configuration builders leave the proxy dictionary
unset. The operation WebSocket uses the API builder in a separate session; endpoint updates use a
separate transport with the same proxy default. Neither the source nor these tests establish which
system proxy or PAC result a non-login `launchd` process uses. That still needs evidence on an
installed endpoint for each path, including Homebrew and its download tools. A successful
interactive-user request is not daemon-context evidence, and a successful HTTPS long poll is not
evidence that a WebSocket upgrade over TLS succeeded.
