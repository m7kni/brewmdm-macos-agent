import BrewMDMProtocol
import Foundation
import Testing

@testable import BrewMDMMacOSProcess

/// Assignment bytes for the operation network boundary tests, built with the
/// protocol's own encoder from the shared assignment vector's coordinates.
enum MirrorBoundaryFixture {
    static let apiBaseURL = "https://mirror.internal.example:8443/homebrew/api"
    static let artifactBaseURL = "https://10.20.30.40/homebrew/v2"

    static func assignment(
        revision: UInt64 = 42,
        apiBaseURL: String = apiBaseURL,
        artifactBaseURL: String = artifactBaseURL
    ) throws -> Data {
        try HomebrewMirrorAssignmentProtocolV1.encodeAssignment(HomebrewMirrorAssignmentV1(
            schemaId: HomebrewMirrorAssignmentV1Schema.assignmentID,
            protocolVersion: HomebrewMirrorAssignmentLimitsV1.protocolVersion,
            instanceId: "00112233-4455-6677-8899-aabbccddeeff",
            assignmentId: "018f3f66-2bd9-7b70-8000-000000000101",
            assignmentRevision: revision,
            materialisationPlanId: "018f3f66-2bd9-7b70-8000-000000000201",
            materialisationPlanDigest: "uQgbRg2H75v55-0A0c8Rj9N4FhVAYQ2EqWPyZ0lQF7M",
            configuration: HomebrewMirrorConfigurationV1(
                schemaId: HomebrewMirrorConfigurationV1Constants.schemaId,
                protocolVersion: 1,
                apiBaseURL: apiBaseURL,
                artifactBaseURL: artifactBaseURL,
                packageKind: "formula",
                artifactDomainNoFallback: true,
                publicAPIFallback: "forbidden",
                publicEgress: "forbidden",
                sourceBuildFallback: "forbidden"
            )
        ))
    }

    static func boundary(
        revision: UInt64 = 42,
        apiBaseURL: String = apiBaseURL,
        artifactBaseURL: String = artifactBaseURL
    ) throws -> HomebrewMirrorNetworkBoundary {
        try #require(HomebrewMirrorNetworkBoundary(assignment: assignment(
            revision: revision, apiBaseURL: apiBaseURL, artifactBaseURL: artifactBaseURL
        )))
    }

    static let admissionEnvironment = [
        "HOMEBREW_API_DOMAIN": apiBaseURL,
        "HOMEBREW_ARTIFACT_DOMAIN": artifactBaseURL,
        "HOMEBREW_ARTIFACT_DOMAIN_NO_FALLBACK": "1",
    ]
}

final class MirrorBoundaryMemoryStore: HomebrewMirrorAssignmentPersisting, @unchecked Sendable {
    struct Unreadable: Error {}
    private let lock = NSLock()
    private let record: HomebrewMirrorAssignmentRecord?
    private let unreadable: Bool

    init(record: HomebrewMirrorAssignmentRecord? = nil, unreadable: Bool = false) {
        self.record = record
        self.unreadable = unreadable
    }

    convenience init(assignment: Data) {
        self.init(record: HomebrewMirrorAssignmentRecord(
            highestRevisions: ["00112233-4455-6677-8899-aabbccddeeff": 42],
            assignment: assignment
        ))
    }

    func load() throws -> HomebrewMirrorAssignmentRecord? {
        lock.lock()
        defer { lock.unlock() }
        if unreadable { throw Unreadable() }
        return record
    }

    func save(_: HomebrewMirrorAssignmentRecord) throws {}
}

@Suite("Homebrew mirror network boundary")
struct HomebrewMirrorNetworkBoundaryTests {
    @Test("no retained assignment leaves Homebrew on its public default")
    func noRetainedAssignmentIsPublicDefault() {
        #expect(StoredHomebrewNetworkBoundary(store: MirrorBoundaryMemoryStore()).resolve() == .publicDefault)
        let cleared = MirrorBoundaryMemoryStore(record: HomebrewMirrorAssignmentRecord(
            highestRevisions: ["00112233-4455-6677-8899-aabbccddeeff": 43]
        ))
        #expect(StoredHomebrewNetworkBoundary(store: cleared).resolve() == .publicDefault)
    }

    @Test("unreadable state or an undecodable retained assignment fails closed")
    func unreadableOrUndecodableStateIsUnavailable() {
        #expect(StoredHomebrewNetworkBoundary(store: MirrorBoundaryMemoryStore(unreadable: true)).resolve()
            == .unavailable)
        let garbage = MirrorBoundaryMemoryStore(assignment: Data("retained-assignment".utf8))
        #expect(StoredHomebrewNetworkBoundary(store: garbage).resolve() == .unavailable)
    }

    @Test("a retained assignment confines Homebrew to its exact coordinates and its own cache scope")
    func retainedAssignmentResolvesTheExactMirror() throws {
        let raw = try MirrorBoundaryFixture.assignment()
        let resolved = StoredHomebrewNetworkBoundary(store: MirrorBoundaryMemoryStore(assignment: raw)).resolve()
        guard case .mirror(let boundary) = resolved else {
            Issue.record("expected a mirror boundary, got \(resolved)")
            return
        }
        #expect(boundary.apiBaseURL == MirrorBoundaryFixture.apiBaseURL)
        #expect(boundary.artifactBaseURL == MirrorBoundaryFixture.artifactBaseURL)
        #expect(boundary.scope == HomebrewMirrorAssignmentProtocolV1.assignmentDigest(raw))
        #expect(boundary.admissionEnvironment == MirrorBoundaryFixture.admissionEnvironment)
        // A new materialisation plan revision gets a fresh cache: metadata
        // warmed under one plan is never read under the next.
        #expect(try MirrorBoundaryFixture.boundary(revision: 43).scope != boundary.scope)
    }

    @Test("the brew child overlay is the exact protocol mapping plus a scoped cache and curl configuration")
    func overlayIsTheExactMapping() throws {
        let boundary = try MirrorBoundaryFixture.boundary()
        #expect(boundary.environment(scopeDirectory: "/private/var/db/brewmdm/homebrew-mirror/s") == [
            "HOMEBREW_API_DOMAIN": "https://mirror.internal.example:8443/homebrew/api",
            "HOMEBREW_ARTIFACT_DOMAIN": "https://10.20.30.40/homebrew/v2",
            "HOMEBREW_ARTIFACT_DOMAIN_NO_FALLBACK": "1",
            "HOMEBREW_CACHE": "/private/var/db/brewmdm/homebrew-mirror/s/cache",
            "HOMEBREW_CURLRC": "/private/var/db/brewmdm/homebrew-mirror/s/curlrc",
        ])
    }

    @Test("the curl configuration lets only the mirror hosts connect and only over HTTPS")
    func curlConfigurationAllowsOnlyTheMirrorHosts() throws {
        let boundary = try MirrorBoundaryFixture.boundary()
        let configuration = try #require(boundary.curlConfiguration(scopeDirectory: "/private/var/db/brewmdm/homebrew-mirror/s"))
        #expect(String(bytes: configuration, encoding: .utf8) == """
            # BrewMDM customer mirror boundary. Generated for every brew run; do not edit.
            proxy = "socks5h://localhost/private/var/db/brewmdm/homebrew-mirror/s/deny.sock"
            noproxy = "mirror.internal.example,10.20.30.40"
            proto = "=https"
            proto-redir = "=https"

            """)
    }

    @Test("an IPv6 mirror host is listed unbracketed and a shared host once")
    func directHostsForIPv6AndSharedHosts() throws {
        let ipv6 = try MirrorBoundaryFixture.boundary(artifactBaseURL: "https://[fd00::1]:8443/homebrew/v2")
        #expect(ipv6.directHosts == ["mirror.internal.example", "fd00::1"])
        let shared = try MirrorBoundaryFixture.boundary(
            apiBaseURL: "https://mirror.internal.example/api",
            artifactBaseURL: "https://mirror.internal.example:8443/v2"
        )
        #expect(shared.directHosts == ["mirror.internal.example"])
    }

    @Test("a boundary directory that cannot be written safely into the configuration is refused")
    func unsafeBoundaryDirectoryIsRefused() throws {
        let boundary = try MirrorBoundaryFixture.boundary()
        #expect(boundary.curlConfiguration(scopeDirectory: "relative/scope") == nil)
        #expect(boundary.curlConfiguration(scopeDirectory: "/private/var/db/\"quoted") == nil)
        #expect(boundary.curlConfiguration(scopeDirectory: "/private/var/db/back\\slash") == nil)
        #expect(boundary.curlConfiguration(scopeDirectory: "/" + String(repeating: "a", count: 95)) == nil)
    }

    @Test("a launch's mirror coordinates must be exactly the boundary's own")
    func launchEnvironmentMustAgreeWithTheBoundary() throws {
        let boundary = try MirrorBoundaryFixture.boundary()
        let admitted = MirrorBoundaryFixture.admissionEnvironment
        #expect(HomebrewMirrorNetworkBoundary.launchEnvironment([:], agreesWith: .publicDefault))
        #expect(HomebrewMirrorNetworkBoundary.launchEnvironment(["OTHER": "x"], agreesWith: .mirror(boundary)))
        #expect(HomebrewMirrorNetworkBoundary.launchEnvironment(admitted, agreesWith: .mirror(boundary)))
        #expect(!HomebrewMirrorNetworkBoundary.launchEnvironment(admitted, agreesWith: .publicDefault))
        #expect(!HomebrewMirrorNetworkBoundary.launchEnvironment(admitted, agreesWith: .unavailable))
        let other = try MirrorBoundaryFixture.boundary(apiBaseURL: "https://other.internal.example/api")
        #expect(!HomebrewMirrorNetworkBoundary.launchEnvironment(admitted, agreesWith: .mirror(other)))
        var partial = admitted
        partial["HOMEBREW_ARTIFACT_DOMAIN_NO_FALLBACK"] = nil
        #expect(!HomebrewMirrorNetworkBoundary.launchEnvironment(partial, agreesWith: .mirror(boundary)))
    }

    @Test("a secret binding may carry only a Homebrew credential under a mirror")
    func secretBindingsMayCarryOnlyHomebrewCredentials() {
        // Homebrew 7.0.17 env_config.rb: either makes Homebrew clone
        // homebrew/core over Git, which the curl configuration cannot see.
        for name in [
            "HOMEBREW_NO_INSTALL_FROM_API", "HOMEBREW_CORE_GIT_REMOTE", "HOMEBREW_API_DOMAIN",
            "HOMEBREW_CURLRC", "HOMEBREW_VERIFY_ATTESTATIONS", "homebrew_no_install_from_api",
        ] {
            #expect(HomebrewMirrorNetworkBoundary.refusal(secretBindingNames: ["NPM_TOKEN", name]) == .unpermittedName)
        }
        #expect(HomebrewMirrorNetworkBoundary.refusal(secretBindingNames: [
            "HOMEBREW_GITHUB_API_TOKEN", "HOMEBREW_DOCKER_REGISTRY_TOKEN",
            "HOMEBREW_DOCKER_REGISTRY_BASIC_AUTH_TOKEN", "NPM_TOKEN",
        ]) == nil)
        #expect(HomebrewMirrorNetworkBoundary.refusal(secretBindingNames: [String]()) == nil)
    }

    @Test("a managed configuration that demands attestations or names another Homebrew setting is refused")
    func managedConfigurationUnderAMirror() {
        let permitted = ["HOMEBREW_NO_INSTALL_UPGRADE": "1", "HOMEBREW_DOWNLOAD_CONCURRENCY": "4", "HOMEBREW_VERBOSE": "0"]
        for operation in [HomebrewPolicyOperationV1.install, .upgrade, .uninstall] {
            #expect(HomebrewMirrorNetworkBoundary.refusal(managedConfiguration: permitted, operation: operation) == nil)
        }
        var attested = permitted
        attested["HOMEBREW_VERIFY_ATTESTATIONS"] = "1"
        #expect(HomebrewMirrorNetworkBoundary.refusal(managedConfiguration: attested, operation: .install)
            == .attestationsDemanded)
        #expect(HomebrewMirrorNetworkBoundary.refusal(managedConfiguration: attested, operation: .upgrade)
            == .attestationsDemanded)
        // An uninstall, or a run that fetches no bottle, verifies nothing.
        #expect(HomebrewMirrorNetworkBoundary.refusal(managedConfiguration: attested, operation: .uninstall) == nil)
        #expect(HomebrewMirrorNetworkBoundary.refusal(managedConfiguration: attested, operation: nil) == nil)
        #expect(HomebrewMirrorNetworkBoundary.refusal(
            managedConfiguration: ["HOMEBREW_NO_INSTALL_FROM_API": "1"], operation: .uninstall
        ) == .unpermittedName)
    }

    @Test("a brew child's merged environment stays inside the boundary or nothing spawns")
    func mergedChildEnvironmentIsConfined() {
        let protected: Set<String> = ["HOME", "PATH", "HOMEBREW_NO_AUTO_UPDATE", "HOMEBREW_CACHE", "HOMEBREW_LOGS"]
        var child = [
            "HOME": "/h", "PATH": "/usr/bin", "HOMEBREW_NO_AUTO_UPDATE": "1", "HOMEBREW_CACHE": "/c",
            "HOMEBREW_LOGS": "/l", "HOMEBREW_GITHUB_API_TOKEN": "t", "HOMEBREW_NO_EMOJI": "1", "NPM_TOKEN": "n",
        ].merging(MirrorBoundaryFixture.admissionEnvironment) { current, _ in current }
        #expect(HomebrewMirrorNetworkBoundary.confines(childEnvironment: child, protectedNames: protected, operation: .install))
        child["HOMEBREW_VERIFY_ATTESTATIONS"] = "1"
        #expect(HomebrewMirrorNetworkBoundary.confines(childEnvironment: child, protectedNames: protected, operation: nil))
        #expect(!HomebrewMirrorNetworkBoundary.confines(childEnvironment: child, protectedNames: protected, operation: .install))
        child["HOMEBREW_VERIFY_ATTESTATIONS"] = nil
        child["HOMEBREW_CORE_GIT_REMOTE"] = "https://git.invalid/core"
        #expect(!HomebrewMirrorNetworkBoundary.confines(childEnvironment: child, protectedNames: protected, operation: nil))
    }
}
