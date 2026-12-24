import BrewMDMProtocol
import Foundation

// The operation network boundary for a Mac with a customer mirror assignment
// (owner decision P6, honouring protocol batch 2026-08-17 section 3). This file
// depends only on Foundation and the protocol so the boundary's decisions and
// its exact Homebrew projection can be exercised without a Homebrew launch.
//
// Homebrew retries its public default API whenever a request to a custom
// HOMEBREW_API_DOMAIN fails (Library/Homebrew/api.rb fetch_json_api_file: the
// rescue branch sets the URL to HOMEBREW_API_DEFAULT_DOMAIN and retries), and
// brew.sh assigns that default unconditionally, so no environment variable
// turns the retry off. Homebrew does honour HOMEBREW_CURLRC: an absolute path
// makes every curl it runs start `--disable --config <path>`
// (Library/Homebrew/utils/curl.rb curl_args, utils/curl.sh setup_curl_args),
// and curl is Homebrew's only HTTP client. The boundary therefore gives
// Homebrew a curl configuration that sends every destination except the two
// mirror hosts through a SOCKS proxy socket that never exists, so the public
// API retry, any other public host and any cross-origin redirect fail to
// connect, and allows HTTPS only.

/// The confinement every brew child gets while a mirror assignment is
/// retained: the exact mirror coordinates, a cache scoped to that assignment
/// and a curl configuration that permits egress to the mirror hosts only.
package struct HomebrewMirrorNetworkBoundary: Equatable, Sendable {
    package static let apiDomainName = "HOMEBREW_API_DOMAIN"
    package static let artifactDomainName = "HOMEBREW_ARTIFACT_DOMAIN"
    package static let artifactDomainNoFallbackName = "HOMEBREW_ARTIFACT_DOMAIN_NO_FALLBACK"
    package static let cacheName = "HOMEBREW_CACHE"
    package static let curlConfigurationName = "HOMEBREW_CURLRC"
    static let cacheDirectoryName = "cache"
    static let curlConfigurationFileName = "curlrc"
    static let deniedEgressSocketName = "deny.sock"
    /// A Unix socket path must fit sockaddr_un (104 bytes on Darwin); a longer
    /// one is refused rather than left for curl to truncate.
    static let maximumSocketPathBytes = 100

    /// The exact coordinate bytes, never normalised (protocol batch section 2).
    package let apiBaseURL: String
    package let artifactBaseURL: String
    /// The digest of the retained assignment bytes. The Homebrew cache is
    /// scoped to it, so metadata warmed before the assignment, or under an
    /// earlier materialisation plan, is never read under this one.
    package let scope: String
    /// The hosts curl may reach directly: those of the two coordinates.
    package let directHosts: [String]

    /// Nil unless the bytes are a strictly valid assignment whose
    /// coordinates yield a usable boundary.
    package init?(assignment raw: Data) {
        guard let assignment = try? HomebrewMirrorAssignmentProtocolV1.decodeAssignment(raw),
              HomebrewMirrorConfigurationProtocolV1.valid(assignment.configuration)
        else { return nil }
        let configuration = assignment.configuration
        let scope = HomebrewMirrorAssignmentProtocolV1.assignmentDigest(raw)
        guard !scope.isEmpty, scope.utf8.count <= 64, scope.utf8.allSatisfy(Self.isScopeByte),
              let apiHost = Self.host(of: configuration.apiBaseURL),
              let artifactHost = Self.host(of: configuration.artifactBaseURL)
        else { return nil }
        apiBaseURL = configuration.apiBaseURL
        artifactBaseURL = configuration.artifactBaseURL
        self.scope = scope
        directHosts = apiHost == artifactHost ? [apiHost] : [apiHost, artifactHost]
    }

    /// The exact protocol mapping of the coordinates (protocol batch
    /// section 3).
    package var admissionEnvironment: [String: String] {
        [
            Self.apiDomainName: apiBaseURL,
            Self.artifactDomainName: artifactBaseURL,
            Self.artifactDomainNoFallbackName: "1",
        ]
    }

    /// The whole overlay for a brew child, given the private directory that
    /// holds this boundary's cache and curl configuration.
    package func environment(scopeDirectory: String) -> [String: String] {
        admissionEnvironment.merging([
            Self.cacheName: scopeDirectory + "/" + Self.cacheDirectoryName,
            Self.curlConfigurationName: scopeDirectory + "/" + Self.curlConfigurationFileName,
        ]) { coordinate, _ in coordinate }
    }

    package func deniedEgressSocketPath(scopeDirectory: String) -> String {
        scopeDirectory + "/" + Self.deniedEgressSocketName
    }

    /// The curl configuration Homebrew loads through HOMEBREW_CURLRC, or nil
    /// when the directory cannot be written into it safely. Every host other
    /// than the mirror hosts goes through a SOCKS proxy at a socket path in the
    /// boundary's own private directory, where nothing listens, so it cannot
    /// connect; names are resolved by that proxy, so a denied host is never
    /// even looked up. curl matches a no-proxy name on the host or a domain
    /// containing it, and an IPv6 literal without brackets.
    package func curlConfiguration(scopeDirectory: String) -> Data? {
        let socket = deniedEgressSocketPath(scopeDirectory: scopeDirectory)
        guard socket.utf8.first == 0x2F, socket.utf8.count <= Self.maximumSocketPathBytes,
              socket.unicodeScalars.allSatisfy(Self.isQuotableScalar)
        else { return nil }
        let lines = [
            "# BrewMDM customer mirror boundary. Generated for every brew run; do not edit.",
            "proxy = \"socks5h://localhost" + socket + "\"",
            "noproxy = \"" + directHosts.joined(separator: ",") + "\"",
            "proto = \"=https\"",
            "proto-redir = \"=https\"",
        ]
        return Data((lines.joined(separator: "\n") + "\n").utf8)
    }

    /// Whether a launch's secret context agrees with the boundary resolved for
    /// that launch: it carries no mirror coordinate, or exactly this boundary's.
    package static func launchEnvironment(
        _ environment: [String: String],
        agreesWith boundary: HomebrewNetworkBoundary
    ) -> Bool {
        let names = [apiDomainName, artifactDomainName, artifactDomainNoFallbackName]
        let carried = environment.filter { names.contains($0.key) }
        guard !carried.isEmpty else { return true }
        guard case .mirror(let mirror) = boundary else { return false }
        return carried == mirror.admissionEnvironment
    }

    // MARK: Names that may reach Homebrew under the boundary

    /// Managed Homebrew settings that select no host, no transport and no
    /// verification path, so they may run under a mirror boundary. They are
    /// the protocol's closed configuration vocabulary minus
    /// HOMEBREW_VERIFY_ATTESTATIONS (see `attestationsName`).
    package static let permittedManagedSettingNames: Set<String> = [
        "HOMEBREW_AUTO_UPDATE_SECS", "HOMEBREW_BAT", "HOMEBREW_CLEANUP_MAX_AGE_DAYS",
        "HOMEBREW_DISPLAY_INSTALL_TIMES", "HOMEBREW_DOWNLOAD_CONCURRENCY", "HOMEBREW_NO_ANALYTICS",
        "HOMEBREW_NO_AUTO_UPDATE", "HOMEBREW_NO_COLOR", "HOMEBREW_NO_EMOJI", "HOMEBREW_NO_ENV_HINTS",
        "HOMEBREW_NO_INSTALL_CLEANUP", "HOMEBREW_NO_INSTALL_UPGRADE", "HOMEBREW_VERBOSE",
    ]
    /// The Homebrew names a secret binding may carry under a mirror boundary:
    /// credentials only. Every other HOMEBREW_ name can move Homebrew off the
    /// mirror (HOMEBREW_NO_INSTALL_FROM_API or HOMEBREW_CORE_GIT_REMOTE make
    /// it clone homebrew/core over Git, which the curl configuration cannot
    /// see) or replace a boundary value, so a secret binding naming one is
    /// refused rather than merged.
    package static let permittedSecretBindingNames: Set<String> = [
        "HOMEBREW_DOCKER_REGISTRY_BASIC_AUTH_TOKEN", "HOMEBREW_DOCKER_REGISTRY_TOKEN", "HOMEBREW_GITHUB_API_TOKEN",
    ]
    /// Attestation verification runs `gh attestation verify` (Homebrew
    /// 7.0.17 attestation.rb check_attestation), which talks to GitHub
    /// without Homebrew's curl configuration, and the mirror serves no
    /// attestations. Under a mirror boundary a policy that demands it is
    /// refused rather than silently relaxed.
    package static let attestationsName = "HOMEBREW_VERIFY_ATTESTATIONS"

    /// Why a managed configuration or a secret binding cannot run under a
    /// mirror boundary.
    package enum EnvironmentRefusal: Equatable, Sendable {
        /// A Homebrew name outside the permitted set.
        case unpermittedName
        /// An install or upgrade whose policy demands attestation verification.
        case attestationsDemanded
    }

    /// Nil when the managed Homebrew configuration (its child environment
    /// projected over nothing) may run `operation` under a mirror boundary.
    /// Attestation verification matters only to an install or upgrade launch;
    /// nil `operation` is a run that fetches no bottle.
    package static func refusal(
        managedConfiguration environment: [String: String],
        operation: HomebrewPolicyOperationV1?
    ) -> EnvironmentRefusal? {
        let unpermitted = environment.keys.contains {
            isHomebrewName($0) && $0 != attestationsName && !permittedManagedSettingNames.contains($0)
        }
        if unpermitted { return .unpermittedName }
        if environment[attestationsName] != nil, operation == .install || operation == .upgrade {
            return .attestationsDemanded
        }
        return nil
    }

    /// Nil when every secret binding name may be merged into a brew child
    /// under a mirror boundary.
    package static func refusal(secretBindingNames names: some Sequence<String>) -> EnvironmentRefusal? {
        names.contains { isHomebrewName($0) && !permittedSecretBindingNames.contains($0) } ? .unpermittedName : nil
    }

    /// Whether a brew child's environment, before the boundary overlay, stays
    /// inside the boundary: every Homebrew name in it is the runner's
    /// protected baseline, a boundary coordinate, a permitted managed setting
    /// or a permitted credential, and an install or upgrade carries no
    /// attestation demand. The runner checks the merged environment rather
    /// than each source, so it covers all the agent passes to the child. It
    /// cannot see the brew.env files bin/brew loads afterwards, which override
    /// the environment: `HomebrewMirrorBrewEnvironment` reads those.
    package static func confines(
        childEnvironment environment: [String: String],
        protectedNames: Set<String>,
        operation: HomebrewPolicyOperationV1?
    ) -> Bool {
        let overlay: Set<String> = [
            apiDomainName, artifactDomainName, artifactDomainNoFallbackName, cacheName, curlConfigurationName,
        ]
        let permitted = protectedNames.union(overlay).union(permittedManagedSettingNames)
            .union(permittedSecretBindingNames).union([attestationsName])
        guard !environment.keys.contains(where: { isHomebrewName($0) && !permitted.contains($0) }) else {
            return false
        }
        return environment[attestationsName] == nil || !(operation == .install || operation == .upgrade)
    }

    /// Homebrew reads its configuration from HOMEBREW_ names (bin/brew passes
    /// `${!HOMEBREW_@}` through its environment filter). Matched without
    /// regard to case so a near miss is refused, not ignored.
    static func isHomebrewName(_ name: String) -> Bool {
        name.uppercased().hasPrefix("HOMEBREW_")
    }

    /// The host of a canonical coordinate (`https://host[:port][/path]`),
    /// with an IPv6 literal unbracketed as curl's no-proxy list needs it.
    static func host(of url: String) -> String? {
        guard url.hasPrefix("https://") else { return nil }
        let remainder = url.dropFirst("https://".count)
        let authority = String(remainder.unicodeScalars.prefix { $0 != "/" })
        let host: Substring
        if authority.hasPrefix("[") {
            guard let closing = authority.firstIndex(of: "]") else { return nil }
            host = authority[authority.index(after: authority.startIndex)..<closing]
        } else {
            host = authority.prefix { $0 != ":" }
        }
        // The protocol grammar already limits a host to a lower-case DNS name
        // or an IPv4 or IPv6 literal; anything else here cannot reach curl.
        guard !host.isEmpty, host.utf8.allSatisfy(Self.isHostByte) else { return nil }
        return String(host)
    }

    private static func isHostByte(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39) || (byte >= 0x61 && byte <= 0x7A)
            || byte == 0x2D || byte == 0x2E || byte == 0x3A
    }

    private static func isScopeByte(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A)
            || (byte >= 0x61 && byte <= 0x7A) || byte == 0x2D || byte == 0x5F
    }

    /// Printable ASCII other than the quote and backslash that end or escape
    /// a quoted curl configuration value.
    private static func isQuotableScalar(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value >= 0x20 && scalar.value < 0x7F && scalar != "\"" && scalar != "\\"
    }
}

/// Where a brew child's network may go.
package enum HomebrewNetworkBoundary: Equatable, Sendable {
    /// No mirror assignment is retained: Homebrew runs as it always has.
    case publicDefault
    /// A mirror assignment is retained: every brew child is confined to it.
    case mirror(HomebrewMirrorNetworkBoundary)
    /// The retained state cannot be read or used: no brew child may run.
    case unavailable
}

/// The managed Homebrew configuration as the child environment it projects
/// over nothing. Throws when the effective configuration cannot be projected.
package protocol HomebrewManagedConfigurationReading: Sendable {
    func managedEnvironment() throws -> [String: String]
}

/// No managed configuration (package-local test compositions).
package struct NoHomebrewManagedConfiguration: HomebrewManagedConfigurationReading {
    package init() {}
    package func managedEnvironment() throws -> [String: String] { [:] }
}

package protocol HomebrewNetworkBoundaryResolving: Sendable {
    func resolve() -> HomebrewNetworkBoundary
}

/// The boundary from the daemon's durable mirror assignment state. It makes
/// no network call. Unreadable state, or a retained assignment that does not
/// decode, fails closed.
package struct StoredHomebrewNetworkBoundary: HomebrewNetworkBoundaryResolving {
    private let store: any HomebrewMirrorAssignmentPersisting

    package init(store: any HomebrewMirrorAssignmentPersisting) {
        self.store = store
    }

    package func resolve() -> HomebrewNetworkBoundary {
        let record: HomebrewMirrorAssignmentRecord?
        do { record = try store.load() } catch { return .unavailable }
        guard let raw = record?.assignment else { return .publicDefault }
        guard let boundary = HomebrewMirrorNetworkBoundary(assignment: raw) else { return .unavailable }
        return .mirror(boundary)
    }
}

/// The boundary where no mirror plumbing is wired (package-local test
/// runners): Homebrew runs as it always has.
package struct NoHomebrewMirrorNetworkBoundary: HomebrewNetworkBoundaryResolving {
    package init() {}
    package func resolve() -> HomebrewNetworkBoundary { .publicDefault }
}
