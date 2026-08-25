# Network requirements

BrewMDM requires outbound HTTPS. Allow destinations by fully qualified domain name, not IP address:
CDN addresses rotate, and formula, source and cask downloads are not confined to one address range.
No endpoint listener or inbound firewall rule is required.

## BrewMDM agent traffic

| Destination | Why it is contacted |
|---|---|
| The HTTPS origin written into the endpoint's BrewMDM enrollment configuration | Enrollment, device authentication, policy, inventory, operations, catalogue, diagnostics configuration, endpoint-log delivery and all other control-plane API traffic. The hostname is deployment-specific; use the exact origin issued by the operator. |
| The HTTPS package URL returned by the control plane in an authorised endpoint-update offer | Agent-package download. Its hostname is deployment-specific and may differ from the control-plane origin. BrewMDM refuses non-HTTPS package URLs. |

The agent's enrollment, authenticated API and endpoint-update transports use ephemeral Foundation
sessions. They deliberately leave `connectionProxyDictionary` unset. Apple's contract for an unset
dictionary is to use the process's system-default proxy settings; ephemeral changes cookie, cache and
credential persistence, not that default. Whether a non-login `launchd` daemon on the supported macOS
versions resolves the operator's system proxy and PAC configuration is a live-host conformance item,
not something source inspection or a unit test can prove.

## Homebrew traffic during agent-invoked operations

Homebrew owns its download paths. The normal defaults include:

| Destination | Why it is contacted |
|---|---|
| `formulae.brew.sh` | Formula and cask API metadata. |
| `ghcr.io` and the download hosts referenced by its redirects | Bottle manifests and bottle archives. |
| `github.com` and GitHub content/archive hosts | Tap metadata and source archives where a formula or tap uses GitHub. |
| The source URL declared by a formula | Source or binary artifacts when no suitable bottle is used. This is not a closed hostname set. |
| The vendor URL declared by a cask | Application downloads. This is deliberately arbitrary vendor infrastructure and is not a closed hostname set. |

Consequently, a fixed FQDN allowlist can cover the BrewMDM control plane and the common Homebrew
services, but it cannot cover all possible formula and cask artifacts. Organisations needing closed
egress should provide an approved Homebrew artifact mirror or proxy and restrict the managed
catalogue to content available through it. `HOMEBREW_ARTIFACT_DOMAIN` is Homebrew's broad artifact
mirror/proxy control; closed-egress deployments must also set
`HOMEBREW_ARTIFACT_DOMAIN_NO_FALLBACK` so Homebrew cannot fall back to alternate artifact URLs.
`HOMEBREW_BOTTLE_DOMAIN` covers bottles only.

Homebrew honours inherited `http_proxy`, `https_proxy`, `all_proxy`, `ftp_proxy` and `no_proxy`
environment variables. BrewMDM operations run under a bounded environment rather than a user's login
shell, so a proxy configured only in a user's shell profile is not inherited. PAC and system-proxy
behaviour for the Homebrew subprocess must therefore be verified separately from Foundation's agent
transports on an installed endpoint.

## Proxy verification status

Source tests pin that the enrollment and authenticated API transports leave the proxy dictionary
unset and therefore request the system default. The endpoint-update transport has the same source
construction. Installed-daemon evidence is still required for all three Foundation paths, including
PAC, and for Homebrew's subprocess path. A successful interactive-user request is not daemon-context
evidence.
