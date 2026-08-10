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
        let stager = makeStager(store: store, manifest: fixture.manifest)

        let admission = try stager.admit(manifestTransport: fixture.manifestTransport)
        #expect(admission.manifest == fixture.manifest)
        let staged = try stager.stage(admission, packageData: fixture.packageData)

        #expect(staged.manifest == fixture.manifest)
        #expect(staged.packageData == fixture.packageData)
        #expect(try store.read() == staged)
    }

    @Test("rejects expired, wrong-sized, and wrong-digest artifacts")
    func rejectsExpiredAndTamperedArtifacts() throws {
        let fixture = try stagingFixture()
        let store = InMemoryEndpointUpdateStore()
        let expired = EndpointUpdateStager(
            store: store,
            verifier: FixtureSignatureVerifier(),
            target: fixture.target,
            now: { fixture.manifest.expiresAt }
        )

        #expect(
            throws: EndpointUpdateStagingError.expired,
            performing: { try expired.stage(manifestTransport: fixture.manifestTransport, packageData: fixture.packageData) }
        )

        let stager = makeStager(store: store, manifest: fixture.manifest)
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

    @Test("requires the exact package, team, and compatibility target")
    func requiresExactTarget() throws {
        let fixture = try stagingFixture()
        let substitutions: [EndpointUpdateTarget] = [
            EndpointUpdateTarget(
                packageIdentifier: "io.brewmdm.other",
                developerTeamIdentifier: fixture.target.developerTeamIdentifier,
                agentVersion: fixture.target.agentVersion,
                macOSVersion: fixture.target.macOSVersion
            ),
            EndpointUpdateTarget(
                packageIdentifier: fixture.target.packageIdentifier,
                developerTeamIdentifier: "ZYXWV98765",
                agentVersion: fixture.target.agentVersion,
                macOSVersion: fixture.target.macOSVersion
            ),
            EndpointUpdateTarget(
                packageIdentifier: fixture.target.packageIdentifier,
                developerTeamIdentifier: fixture.target.developerTeamIdentifier,
                agentVersion: "0.1.0",
                macOSVersion: fixture.target.macOSVersion
            ),
            EndpointUpdateTarget(
                packageIdentifier: fixture.target.packageIdentifier,
                developerTeamIdentifier: fixture.target.developerTeamIdentifier,
                agentVersion: fixture.target.agentVersion,
                macOSVersion: "28.0"
            ),
        ]

        for target in substitutions {
            let stager = EndpointUpdateStager(
                store: InMemoryEndpointUpdateStore(),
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

    @Test("admits a prerelease agent at its numeric release upper bound")
    func admitsPrereleaseAgentWithinCompatibilityRange() throws {
        var fixture = try stagingFixture()
        fixture.manifest.compatibility.minimumAgentVersion = "0.3.12"
        fixture.manifest.compatibility.maximumAgentVersion = "0.3.13"
        fixture.manifestTransport = try JSONEncoder().encode(fixture.manifest)
        let issuedAt = fixture.manifest.issuedAt
        let stager = EndpointUpdateStager(
            store: InMemoryEndpointUpdateStore(),
            verifier: FixtureSignatureVerifier(),
            target: EndpointUpdateTarget(
                packageIdentifier: fixture.manifest.packageIdentifier,
                developerTeamIdentifier: fixture.manifest.developerTeamIdentifier,
                agentVersion: "0.3.13-wave7.97ae42c",
                macOSVersion: fixture.target.macOSVersion
            ),
            now: { issuedAt }
        )

        #expect(
            try stager.admit(manifestTransport: fixture.manifestTransport).manifest
                == fixture.manifest
        )
    }

    @Test("a plain floor excludes the prereleases of its own version; the -0 floor admits them")
    func compatibilityFloorAdmitsPrereleaseAgents() throws {
        // Every BrewMDM agent version is a semver prerelease, and a prerelease
        // sorts below the same release, so a plain X.Y.Z floor sorts above the
        // entire fleet. Release b79f3e8a shipped that way: the endpoint resolved
        // the manifest on every poll and never once requested the package.
        // macos-agent#40.
        func admits(minimum: String, maximum: String, agentVersion: String) throws -> Bool {
            var fixture = try stagingFixture()
            fixture.manifest.compatibility.minimumAgentVersion = minimum
            fixture.manifest.compatibility.maximumAgentVersion = maximum
            let transport = try JSONEncoder().encode(fixture.manifest)
            let issuedAt = fixture.manifest.issuedAt
            let stager = EndpointUpdateStager(
                store: InMemoryEndpointUpdateStore(),
                verifier: FixtureSignatureVerifier(),
                target: EndpointUpdateTarget(
                    packageIdentifier: fixture.manifest.packageIdentifier,
                    developerTeamIdentifier: fixture.manifest.developerTeamIdentifier,
                    agentVersion: agentVersion,
                    macOSVersion: fixture.target.macOSVersion
                ),
                now: { issuedAt }
            )
            do {
                _ = try stager.admit(manifestTransport: transport)
                return true
            } catch EndpointUpdateStagingError.rejected {
                return false
            }
        }

        let installed = "0.3.15-wave7.83b8174"
        #expect(try admits(minimum: "0.3.15", maximum: "0.3.17", agentVersion: installed) == false)
        #expect(try admits(minimum: "0.3.15-0", maximum: "0.3.17", agentVersion: installed))

        // The normalised floor must still exclude what a floor is for.
        #expect(
            try admits(minimum: "0.3.15-0", maximum: "0.3.17", agentVersion: "0.3.14-wave6.83b8174")
                == false
        )

        // The ceiling direction, which fails the same way and is just as silent.
        // `staged()` re-checks this window against the running agent on every
        // poll, so once the package is applied the check runs again with the new
        // version: a bare ceiling at the shipped version admits its prereleases,
        // one version below rejects them. (The terminal-outcome read is exempt --
        // `stagedForTerminalOutcome()` skips target matching by design.)
        let shipped = "0.3.17-wave8.e764f85"
        #expect(try admits(minimum: "0.3.15-0", maximum: "0.3.17", agentVersion: shipped))
        #expect(try admits(minimum: "0.3.15-0", maximum: "0.3.16", agentVersion: shipped) == false)
    }

    @Test("rejects malformed, duplicate-key, unknown-field, oversized, and signature-tampered transports")
    func rejectsMalformedTransports() throws {
        let fixture = try stagingFixture()
        let store = InMemoryEndpointUpdateStore()
        let stager = makeStager(store: store, manifest: fixture.manifest)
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

        let wrongOwner = DarwinEndpointUpdateRollbackFloorStore(
            testDirectory: directory.path,
            expectedOwnerID: geteuid() &+ 1,
            expectedGroupID: getegid()
        )
        #expect(throws: EndpointUpdateStoreError.persistence) {
            try wrongOwner.current()
        }

        await withTaskGroup(of: EndpointUpdateRollbackFloorAcceptance.self) { group in
            for candidate in 201...220 {
                group.addTask { (try? restarted.advance(to: UInt64(candidate))) ?? .rejected }
            }
            for await _ in group {}
        }
        #expect(try restarted.current() == 220)
    }

    @Test("root-side forward gate refuses downgrade, equality, and a lower rollback floor")
    func rootSideForwardGateIsMonotonic() throws {
        var fixture = try stagingFixture()
        let floors = InMemoryEndpointUpdateRollbackFloorStore()
        let gate = EndpointUpdateForwardApplyGate(floorStore: floors)

        fixture.manifest.releaseVersion = "0.3.14-wave7.1"
        fixture.manifest.rollbackFloor = 7
        #expect(try gate.decide(
            manifest: fixture.manifest,
            installedReleaseVersion: "0.3.13"
        ) == .apply)
        #expect(try floors.current() == 7)

        #expect(try gate.decide(
            manifest: fixture.manifest,
            installedReleaseVersion: "0.3.14-wave7.1"
        ) == .alreadyInstalled)

        #expect(throws: EndpointUpdateForwardApplyGateError.notForward) {
            try gate.decide(
                manifest: fixture.manifest,
                installedReleaseVersion: "0.3.15"
            )
        }

        fixture.manifest.releaseVersion = "0.3.16"
        fixture.manifest.rollbackFloor = 6
        #expect(throws: EndpointUpdateForwardApplyGateError.rollbackFloor) {
            try gate.decide(
                manifest: fixture.manifest,
                installedReleaseVersion: "0.3.15"
            )
        }
    }

    @Test("staged slot clearing is idempotent across restart")
    func clearsStagedSlotIdempotently() throws {
        let fixture = try stagingFixture()
        let directory = try TestDirectory()
        let store = DarwinEndpointUpdateStore(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )
        try store.replace(EndpointUpdateStagedPackage(
            manifest: fixture.manifest,
            packageData: fixture.packageData
        ))
        #expect(try store.read() != nil)
        try store.clear()
        try store.clear()
        #expect(try store.read() == nil)
    }

    @Test("root reader accepts the service writer identity and refuses every other owner")
    func rootReaderBindsServiceOwner() throws {
        let fixture = try stagingFixture()
        let directory = try TestDirectory()
        let writer = DarwinEndpointUpdateStore(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )
        let expected = EndpointUpdateStagedPackage(
            manifest: fixture.manifest,
            packageData: fixture.packageData
        )
        try writer.replace(expected)

        let reader = DarwinEndpointUpdateRootStagedPackageReader(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )
        #expect(try reader.read() == expected)

        let wrongOwner = DarwinEndpointUpdateRootStagedPackageReader(
            testDirectory: directory.path,
            expectedOwnerID: geteuid() &+ 1,
            expectedGroupID: getegid()
        )
        #expect(throws: EndpointUpdateStoreError.persistence) {
            try wrongOwner.read()
        }
    }

    @Test("terminal staged read re-verifies an incompatible post-upgrade manifest without target matching")
    func terminalStagedReadSkipsTargetMatching() throws {
        let fixture = try stagingFixture()
        let store = InMemoryEndpointUpdateStore()
        try store.replace(EndpointUpdateStagedPackage(
            manifest: fixture.manifest,
            packageData: fixture.packageData
        ))
        let stager = EndpointUpdateStager(
            store: store,
            verifier: FixtureSignatureVerifier(),
            target: EndpointUpdateTarget(
                packageIdentifier: fixture.manifest.packageIdentifier,
                developerTeamIdentifier: fixture.manifest.developerTeamIdentifier,
                agentVersion: "999.0.0",
                macOSVersion: fixture.target.macOSVersion
            ),
            now: { fixture.manifest.issuedAt }
        )

        #expect(try stager.stagedForTerminalOutcome() == EndpointUpdateTerminalStagedManifest(
            manifestID: fixture.manifest.manifestId,
            releaseVersion: fixture.manifest.releaseVersion
        ))
    }

    @Test("terminal staged read rejects a manifest that fails independent signature verification")
    func terminalStagedReadRejectsSignatureTampering() throws {
        let fixture = try stagingFixture()
        var tampered = fixture.manifest
        tampered.signature = String(repeating: "A", count: tampered.signature.count)
        let store = InMemoryEndpointUpdateStore()
        try store.replace(EndpointUpdateStagedPackage(
            manifest: tampered,
            packageData: fixture.packageData
        ))
        let stager = EndpointUpdateStager(
            store: store,
            verifier: ExactManifestSignatureVerifier(manifest: fixture.manifest),
            target: fixture.target,
            now: { fixture.manifest.issuedAt }
        )

        #expect(throws: EndpointUpdateStagingError.rejected) {
            try stager.stagedForTerminalOutcome()
        }
    }

    @Test("terminal staged read retains an expired manifest for post-execution reconciliation")
    func terminalStagedReadRetainsExpiredManifest() throws {
        let fixture = try stagingFixture()
        let store = InMemoryEndpointUpdateStore()
        try store.replace(EndpointUpdateStagedPackage(
            manifest: fixture.manifest,
            packageData: fixture.packageData
        ))
        let stager = EndpointUpdateStager(
            store: store,
            verifier: ExactManifestSignatureVerifier(manifest: fixture.manifest),
            target: fixture.target,
            now: { fixture.manifest.expiresAt }
        )

        #expect(try stager.stagedForTerminalOutcome() == EndpointUpdateTerminalStagedManifest(
            manifestID: fixture.manifest.manifestId,
            releaseVersion: fixture.manifest.releaseVersion
        ))
    }

    @Test("terminal staged read rejects a package whose size differs from the manifest")
    func terminalStagedReadRejectsSizeMismatch() throws {
        let fixture = try stagingFixture()
        let store = InMemoryEndpointUpdateStore()
        try store.replace(EndpointUpdateStagedPackage(
            manifest: fixture.manifest,
            packageData: Data(fixture.packageData.dropLast())
        ))
        let stager = EndpointUpdateStager(
            store: store,
            verifier: ExactManifestSignatureVerifier(manifest: fixture.manifest),
            target: fixture.target,
            now: { fixture.manifest.issuedAt }
        )

        #expect(throws: EndpointUpdateStagingError.rejected) {
            try stager.stagedForTerminalOutcome()
        }
    }

    @Test("terminal staged read rejects a package whose SHA-256 differs from the manifest")
    func terminalStagedReadRejectsDigestMismatch() throws {
        let fixture = try stagingFixture()
        var packageData = fixture.packageData
        packageData[packageData.startIndex] ^= 0xFF
        let store = InMemoryEndpointUpdateStore()
        try store.replace(EndpointUpdateStagedPackage(
            manifest: fixture.manifest,
            packageData: packageData
        ))
        let stager = EndpointUpdateStager(
            store: store,
            verifier: ExactManifestSignatureVerifier(manifest: fixture.manifest),
            target: fixture.target,
            now: { fixture.manifest.issuedAt }
        )

        #expect(throws: EndpointUpdateStagingError.rejected) {
            try stager.stagedForTerminalOutcome()
        }
    }

    @Test("binds a separately signed rollback directive to the exact staged manifest and authorizes only its target")
    func verifiesRollbackDirectiveSeparately() throws {
        let fixture = try stagingFixture()
        let store = InMemoryEndpointUpdateStore()
        let stager = makeStager(store: store, manifest: fixture.manifest)
        let staged = try stager.stage(
            manifestTransport: fixture.manifestTransport,
            packageData: fixture.packageData
        )

        let authorization = try stager.verifyRollbackDirective(
            fixture.rollbackDirectiveTransport,
            from: staged.manifest
        )
        let rollbackAdmission = try stager.admit(
            manifestTransport: fixture.rollbackManifestTransport,
            rollbackAuthorization: authorization
        )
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
    manifest: EndpointUpdateManifestV1
) -> EndpointUpdateStager<
    InMemoryEndpointUpdateStore,
    FixtureSignatureVerifier
> {
    EndpointUpdateStager(
        store: store,
        verifier: FixtureSignatureVerifier(),
        target: EndpointUpdateTarget(
            packageIdentifier: manifest.packageIdentifier,
            developerTeamIdentifier: manifest.developerTeamIdentifier,
            agentVersion: manifest.compatibility.minimumAgentVersion,
            macOSVersion: manifest.compatibility.minimumMacOSVersion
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
            macOSVersion: manifest.compatibility.minimumMacOSVersion
        )
    )
}

private struct StagingFixture {
    var manifest: EndpointUpdateManifestV1
    var manifestTransport: Data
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

private struct ExactManifestSignatureVerifier: EndpointUpdateSignatureVerifier {
    let manifest: EndpointUpdateManifestV1

    func verifyManifestTransport(_ data: Data) -> EndpointUpdateManifestV1? {
        guard let decoded = try? EndpointUpdateProtocolV1.decodeManifest(data),
              decoded == manifest
        else {
            return nil
        }
        return decoded
    }

    func verifyRollbackDirectiveTransport(_ data: Data) -> RollbackDirectiveV1? {
        nil
    }
}

private final class TestDirectory {
    let path: String

    init() throws {
        let url = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        guard chown(url.path, geteuid(), getegid()) == 0,
              chmod(url.path, S_IRWXU) == 0 else {
            throw EndpointUpdateStoreError.persistence
        }
        path = url.path
    }

    deinit {
        try? FileManager.default.removeItem(atPath: path)
    }
}
