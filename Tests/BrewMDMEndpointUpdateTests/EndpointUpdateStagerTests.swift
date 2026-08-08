import BrewMDMProtocol
import CryptoKit
import Darwin
import Foundation
import Testing
@testable import BrewMDMEndpointUpdate

@Suite("Endpoint update staging")
struct EndpointUpdateStagerTests {
    @Test("stages only an admitted, unexpired artifact that exactly matches its manifest digest and size")
    func stagesVerifiedArtifact() throws {
        let fixture = try stagingFixture()
        let store = InMemoryEndpointUpdateStore()
        let floors = InMemoryEndpointUpdateRollbackFloorStore()
        let stager = makeStager(store: store, floors: floors, manifest: fixture.manifest)

        let admission = try stager.admit(manifestTransport: fixture.manifestTransport)
        #expect(admission.manifest == fixture.manifest)
        let staged = try stager.stage(admission, packageData: fixture.packageData)

        #expect(staged.manifest == fixture.manifest)
        #expect(staged.packageData == fixture.packageData)
        #expect(try store.read() == staged)
        #expect(try floors.current() == fixture.manifest.rollbackFloor)
    }

    @Test("rejects expired, wrong-sized, and wrong-digest artifacts")
    func rejectsExpiredAndTamperedArtifacts() throws {
        let fixture = try stagingFixture()
        let store = InMemoryEndpointUpdateStore()
        let floors = InMemoryEndpointUpdateRollbackFloorStore()
        let expired = EndpointUpdateStager(
            store: store,
            rollbackFloorStore: floors,
            verifier: FixtureSignatureVerifier(),
            target: fixture.target,
            now: { fixture.manifest.expiresAt }
        )

        #expect(
            throws: EndpointUpdateStagingError.expired,
            performing: { try expired.stage(manifestTransport: fixture.manifestTransport, packageData: fixture.packageData) }
        )

        let stager = makeStager(store: store, floors: floors, manifest: fixture.manifest)
        #expect(
            throws: EndpointUpdateStagingError.rejected,
            performing: { try stager.stage(manifestTransport: fixture.manifestTransport, packageData: Data()) }
        )
        var wrongDigest = fixture.packageData
        wrongDigest[wrongDigest.startIndex] ^= 0xFF
        #expect(
            throws: EndpointUpdateStagingError.rejected,
            performing: { try stager.stage(manifestTransport: fixture.manifestTransport, packageData: wrongDigest) }
        )
    }

    @Test("requires the exact package, team, compatibility, channel, and ring target")
    func requiresExactTarget() throws {
        let fixture = try stagingFixture()
        let substitutions: [EndpointUpdateTarget] = [
            EndpointUpdateTarget(
                packageIdentifier: "io.brewmdm.other",
                developerTeamIdentifier: fixture.target.developerTeamIdentifier,
                agentVersion: fixture.target.agentVersion,
                macOSVersion: fixture.target.macOSVersion,
                channel: fixture.target.channel,
                rolloutRing: fixture.target.rolloutRing
            ),
            EndpointUpdateTarget(
                packageIdentifier: fixture.target.packageIdentifier,
                developerTeamIdentifier: "ZYXWV98765",
                agentVersion: fixture.target.agentVersion,
                macOSVersion: fixture.target.macOSVersion,
                channel: fixture.target.channel,
                rolloutRing: fixture.target.rolloutRing
            ),
            EndpointUpdateTarget(
                packageIdentifier: fixture.target.packageIdentifier,
                developerTeamIdentifier: fixture.target.developerTeamIdentifier,
                agentVersion: "0.1.0",
                macOSVersion: fixture.target.macOSVersion,
                channel: fixture.target.channel,
                rolloutRing: fixture.target.rolloutRing
            ),
            EndpointUpdateTarget(
                packageIdentifier: fixture.target.packageIdentifier,
                developerTeamIdentifier: fixture.target.developerTeamIdentifier,
                agentVersion: fixture.target.agentVersion,
                macOSVersion: "28.0",
                channel: fixture.target.channel,
                rolloutRing: fixture.target.rolloutRing
            ),
            EndpointUpdateTarget(
                packageIdentifier: fixture.target.packageIdentifier,
                developerTeamIdentifier: fixture.target.developerTeamIdentifier,
                agentVersion: fixture.target.agentVersion,
                macOSVersion: fixture.target.macOSVersion,
                channel: .beta,
                rolloutRing: fixture.target.rolloutRing
            ),
            EndpointUpdateTarget(
                packageIdentifier: fixture.target.packageIdentifier,
                developerTeamIdentifier: fixture.target.developerTeamIdentifier,
                agentVersion: fixture.target.agentVersion,
                macOSVersion: fixture.target.macOSVersion,
                channel: fixture.target.channel,
                rolloutRing: .early
            ),
        ]

        for target in substitutions {
            let stager = EndpointUpdateStager(
                store: InMemoryEndpointUpdateStore(),
                rollbackFloorStore: InMemoryEndpointUpdateRollbackFloorStore(),
                verifier: FixtureSignatureVerifier(),
                target: target,
                now: { fixture.manifest.issuedAt }
            )
            #expect(
                throws: EndpointUpdateStagingError.rejected,
                performing: { try stager.stage(manifestTransport: fixture.manifestTransport, packageData: fixture.packageData) }
            )
        }
    }

    @Test("rejects malformed, duplicate-key, unknown-field, oversized, and signature-tampered transports")
    func rejectsMalformedTransports() throws {
        let fixture = try stagingFixture()
        let store = InMemoryEndpointUpdateStore()
        let floors = InMemoryEndpointUpdateRollbackFloorStore()
        let stager = makeStager(store: store, floors: floors, manifest: fixture.manifest)
        let validText = String(decoding: fixture.manifestTransport, as: UTF8.self)
        let duplicate = Data(validText.replacingOccurrences(of: "\"schemaId\":", with: "\"schemaId\":\"urn:brewmdm:protocol:endpoint-update-manifest:v1\",\"schemaId\":", options: [], range: validText.startIndex..<validText.endIndex).utf8)
        let unknown = Data((String(validText.dropLast()) + ",\"unknown\":true}").utf8)
        var tamperedManifest = fixture.manifest
        tamperedManifest.signature = "RERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERERA"
        let tampered = try JSONEncoder().encode(tamperedManifest)
        let oversized = Data(repeating: 0, count: EndpointUpdateLimitsV1.outerIngressBytes + 1)

#if BREWMDM_BUILD_VARIANT_TEST
        #expect(EndpointUpdateTestRootVerifier.verifyManifestTransport(tampered) == nil)
#else
        #expect(EndpointUpdateProductionRootVerifier.verifyManifestTransport(tampered) == nil)
#endif
        for transport in [Data("not-json".utf8), duplicate, unknown, oversized] {
            #expect(
                throws: EndpointUpdateStagingError.rejected,
                performing: { try stager.stage(manifestTransport: transport, packageData: fixture.packageData) }
            )
        }
    }

    @Test("persists a private staged package and reads it back through a restarted store")
    func persistsStagedPackageAcrossRestart() throws {
        let fixture = try stagingFixture()
        let directory = try TestDirectory()
        let store = DarwinEndpointUpdateStore(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )
        let stager = EndpointUpdateStager(
            store: store,
            rollbackFloorStore: InMemoryEndpointUpdateRollbackFloorStore(),
            verifier: FixtureSignatureVerifier(),
            target: fixture.target,
            now: { fixture.manifest.issuedAt }
        )
        let expected = try stager.stage(
            manifestTransport: fixture.manifestTransport,
            packageData: fixture.packageData
        )

        let restartedStore = DarwinEndpointUpdateStore(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )
        let restarted = EndpointUpdateStager(
            store: restartedStore,
            rollbackFloorStore: InMemoryEndpointUpdateRollbackFloorStore(),
            verifier: FixtureSignatureVerifier(),
            target: fixture.target,
            now: { fixture.manifest.issuedAt }
        )
        #expect(try restarted.staged() == expected)
    }

    @Test("keeps the rollback floor monotonic across restart and concurrent writers")
    func persistsMonotonicRollbackFloor() async throws {
        let directory = try TestDirectory()
        let first = DarwinEndpointUpdateRollbackFloorStore(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )
        #expect(try first.advance(to: 200) == .advanced)
        #expect(try first.advance(to: 199) == .rejected)

        let restarted = DarwinEndpointUpdateRollbackFloorStore(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )
        #expect(try restarted.current() == 200)

        await withTaskGroup(of: EndpointUpdateRollbackFloorAcceptance.self) { group in
            for candidate in 201...220 {
                group.addTask { (try? restarted.advance(to: UInt64(candidate))) ?? .rejected }
            }
            for await _ in group {}
        }
        #expect(try restarted.current() == 220)
    }

    @Test("binds a separately signed rollback directive to the exact staged manifest and authorizes only its target")
    func verifiesRollbackDirectiveSeparately() throws {
        let fixture = try stagingFixture()
        let store = InMemoryEndpointUpdateStore()
        let floors = InMemoryEndpointUpdateRollbackFloorStore()
        let stager = makeStager(store: store, floors: floors, manifest: fixture.manifest)
        let staged = try stager.stage(
            manifestTransport: fixture.manifestTransport,
            packageData: fixture.packageData
        )

        let authorization = try stager.verifyRollbackDirective(
            fixture.rollbackDirectiveTransport,
            from: staged.manifest
        )
        let rollbackAdmission = try stager.admit(manifestTransport: fixture.rollbackManifestTransport)
        #expect(
            try stager.stage(rollbackAdmission, packageData: fixture.packageData, rollbackAuthorization: authorization)
                .manifest == fixture.rollbackManifest
        )
        var differentManifest = staged.manifest
        differentManifest.releaseVersion = "0.2.1"
        #expect(
            throws: EndpointUpdateStagingError.rejected,
            performing: {
                try stager.verifyRollbackDirective(
                    fixture.rollbackDirectiveTransport,
                    from: differentManifest
                )
            }
        )
    }
}

private func makeStager(
    store: InMemoryEndpointUpdateStore,
    floors: InMemoryEndpointUpdateRollbackFloorStore,
    manifest: EndpointUpdateManifestV1
) -> EndpointUpdateStager<
    InMemoryEndpointUpdateStore,
    InMemoryEndpointUpdateRollbackFloorStore,
    FixtureSignatureVerifier
> {
    EndpointUpdateStager(
        store: store,
        rollbackFloorStore: floors,
        verifier: FixtureSignatureVerifier(),
        target: EndpointUpdateTarget(
            packageIdentifier: manifest.packageIdentifier,
            developerTeamIdentifier: manifest.developerTeamIdentifier,
            agentVersion: manifest.compatibility.minimumAgentVersion,
            macOSVersion: manifest.compatibility.minimumMacOSVersion,
            channel: manifest.channel,
            rolloutRing: manifest.rolloutRing
        ),
        now: { manifest.issuedAt }
    )
}

private func stagingFixture() throws -> StagingFixture {
    let vector = try endpointUpdateTestVector()
    let packageData = Data(repeating: 0x33, count: Int(vector.manifest.packageSizeBytes))
    var manifest = vector.manifest
    manifest.packageSha256 = DeviceAuthenticationProtocolV1.encodeCanonicalBase64URL(
        Data(SHA256.hash(data: packageData))
    )
    var rollbackDirective = vector.rollbackDirective
    rollbackDirective.fromManifestDigest = try EndpointUpdateProtocolV1.manifestDigest(manifest)
    var rollbackManifest = manifest
    rollbackManifest.manifestId = "2a2b2c2d-2e2f-4011-8012-131415161718"
    rollbackManifest.releaseVersion = "0.1.0"
    rollbackManifest.rollbackFloor -= 1
    rollbackDirective.toManifestDigest = try EndpointUpdateProtocolV1.manifestDigest(rollbackManifest)
    return StagingFixture(
        manifest: manifest,
        manifestTransport: try JSONEncoder().encode(manifest),
        rollbackDirective: rollbackDirective,
        rollbackDirectiveTransport: try JSONEncoder().encode(rollbackDirective),
        rollbackManifest: rollbackManifest,
        rollbackManifestTransport: try JSONEncoder().encode(rollbackManifest),
        packageData: packageData,
        target: EndpointUpdateTarget(
            packageIdentifier: manifest.packageIdentifier,
            developerTeamIdentifier: manifest.developerTeamIdentifier,
            agentVersion: manifest.compatibility.minimumAgentVersion,
            macOSVersion: manifest.compatibility.minimumMacOSVersion,
            channel: manifest.channel,
            rolloutRing: manifest.rolloutRing
        )
    )
}

private struct StagingFixture {
    let manifest: EndpointUpdateManifestV1
    let manifestTransport: Data
    let rollbackDirective: RollbackDirectiveV1
    let rollbackDirectiveTransport: Data
    let rollbackManifest: EndpointUpdateManifestV1
    let rollbackManifestTransport: Data
    let packageData: Data
    let target: EndpointUpdateTarget
}

private struct FixtureSignatureVerifier: EndpointUpdateSignatureVerifier {
    func verifyManifestTransport(_ data: Data) -> EndpointUpdateManifestV1? {
        try? EndpointUpdateProtocolV1.decodeManifest(data)
    }

    func verifyRollbackDirectiveTransport(_ data: Data) -> RollbackDirectiveV1? {
        try? EndpointUpdateProtocolV1.decodeRollbackDirective(data)
    }
}

private final class TestDirectory {
    let path: String

    init() throws {
        let url = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        guard chown(url.path, geteuid(), getegid()) == 0 else {
            throw EndpointUpdateStoreError.persistence
        }
        path = url.path
    }

    deinit {
        try? FileManager.default.removeItem(atPath: path)
    }
}
