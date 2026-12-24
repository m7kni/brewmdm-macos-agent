import BrewMDMProtocol
import CryptoKit
import Darwin
import Foundation
import Testing
@testable import BrewMDMEndpointUpdate

@Suite("Endpoint update staging")
struct EndpointUpdateStagerTests {
    @Test("An unfinished package write and the read-only reader cannot promote a pending manifest")
    func recoveryRequiresPublishedPackage() throws {
        let directory = try TestDirectory()
        let fixture = try stagingFixture()
        let writer = DarwinEndpointUpdateStore(
            testDirectory: directory.path, expectedOwnerID: geteuid(), expectedGroupID: getegid()
        )
        let reader = DarwinEndpointUpdateRootStagedPackageReader(
            testDirectory: directory.path, expectedOwnerID: geteuid(), expectedGroupID: getegid()
        )
        let staged = EndpointUpdateStagedPackage(manifest: fixture.manifest, packageData: fixture.packageData)
        try writer.replace(staged)
        let published = directory.path + "/endpoint-update-stage-v1.json"
        let pending = directory.path + "/.endpoint-update-stage-v1.json.tmp"
        let partial = directory.path + "/.endpoint-update-stage-v1.pkg.tmp"
        #expect(rename(published, pending) == 0)
        try Data([1]).write(to: URL(fileURLWithPath: partial))
        #expect(try writer.read() == nil)
        #expect(unlink(partial) == 0)
        #expect(try reader.read() == nil)
        #expect(FileManager.default.fileExists(atPath: pending))
        try Data([1]).write(to: URL(fileURLWithPath: directory.path + "/endpoint-update-stage-v1.pkg"))
        #expect(throws: EndpointUpdateStoreError.persistence) { try writer.read() }
        #expect(!FileManager.default.fileExists(atPath: published))
    }

    @Test("Restart finishes an interrupted manifest rename without downloading the package again",
          arguments: ["absent", "previous", "same bytes"])
    func recoverManifestRename(previous: String) throws {
        let directory = try TestDirectory()
        let fixture = try stagingFixture()
        func store() -> DarwinEndpointUpdateStore {
            DarwinEndpointUpdateStore(
                testDirectory: directory.path, expectedOwnerID: geteuid(), expectedGroupID: getegid()
            )
        }
        let expected = EndpointUpdateStagedPackage(manifest: fixture.manifest, packageData: fixture.packageData)
        try store().replace(expected)
        let published = directory.path + "/endpoint-update-stage-v1.json"
        let pending = directory.path + "/.endpoint-update-stage-v1.json.tmp"
        #expect(rename(published, pending) == 0)
        if previous != "absent" {
            var prior = fixture.rollbackManifest
            if previous == "previous" {
                prior.packageSha256 = DeviceAuthenticationProtocolV1.encodeCanonicalBase64URL(Data(repeating: 0, count: 32))
            }
            let bytes = try JSONEncoder().encode(["manifestTransport": JSONEncoder().encode(prior)])
            try bytes.write(to: URL(fileURLWithPath: published))
            #expect(chmod(published, 0o600) == 0)
        }

        let stager = EndpointUpdateStager(
            store: store(), verifier: FixtureSignatureVerifier(), target: fixture.target, now: { fixture.manifest.issuedAt }
        )
        #expect(try stager.staged() == expected)
        #expect(!FileManager.default.fileExists(atPath: pending))
        #expect(try store().read() == expected)
        try store().clear()
        #expect(try store().read() == nil)
    }

    @Test("A full disk during the manifest write leaves the previous update readable")
    func failedManifestWrite() throws {
        let directory = try TestDirectory()
        let fixture = try stagingFixture()
        let store = DarwinEndpointUpdateStore(
            testDirectory: directory.path, expectedOwnerID: geteuid(), expectedGroupID: getegid()
        )
        let original = EndpointUpdateStagedPackage(manifest: fixture.manifest, packageData: fixture.packageData)
        try store.replace(original)
        var data = fixture.packageData
        data[0] ^= 1
        var manifest = fixture.manifest
        manifest.packageSha256 = DeviceAuthenticationProtocolV1.encodeCanonicalBase64URL(Data(SHA256.hash(data: data)))
        let replacement = EndpointUpdateStagedPackage(manifest: manifest, packageData: data)
        let full = DarwinEndpointUpdateStore(
            testDirectory: directory.path, expectedOwnerID: geteuid(), expectedGroupID: getegid(),
            writeBytes: { descriptor, bytes, count in
                guard count == fixture.packageData.count else {
                    errno = ENOSPC
                    return -1
                }
                return Darwin.write(descriptor, bytes, count)
            }
        )
        #expect(throws: EndpointUpdateStoreError.persistence) { try full.replace(replacement) }
        #expect(try store.read() == original)
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(files.allSatisfy { !$0.hasSuffix(".tmp") })
        try store.replace(replacement)
        #expect(try store.read() == replacement)
    }

    @Test("A new stage replaces a partial write after restart", arguments: [
        ".endpoint-update-stage-v1.pkg.tmp", ".endpoint-update-stage-v1.json.tmp"
    ])
    func interruptedStage(name: String) throws {
        let directory = try TestDirectory()
        let fixture = try stagingFixture()
        let staged = EndpointUpdateStagedPackage(manifest: fixture.manifest, packageData: fixture.packageData)
        let store = DarwinEndpointUpdateStore(
            testDirectory: directory.path, expectedOwnerID: geteuid(), expectedGroupID: getegid()
        )
        try store.replace(staged)
        let temporary = directory.path + "/" + name
        try Data("partial".utf8).write(to: URL(fileURLWithPath: temporary))
        #expect(chmod(temporary, 0o600) == 0)
        #expect(try store.read() == staged)
        try store.replace(staged)
        #expect(try store.read() == staged)
        #expect(!FileManager.default.fileExists(atPath: temporary))
    }

    @Test("A partial floor write neither lowers the floor nor prevents the next advance")
    func interruptedFloor() throws {
        let directory = try TestDirectory()
        let store = DarwinEndpointUpdateRollbackFloorStore(
            testDirectory: directory.path, expectedOwnerID: geteuid(), expectedGroupID: getegid()
        )
        #expect(try store.advance(to: 200) == .advanced)
        let temporary = directory.path + "/.endpoint-update-rollback-floor-v1.tmp"
        try Data("2".utf8).write(to: URL(fileURLWithPath: temporary))
        #expect(chmod(temporary, 0o600) == 0)
        #expect(try store.advance(to: 199) == .rejected)
        #expect(try store.current() == 200)
        #expect(try store.advance(to: 201) == .advanced)
        #expect(try store.current() == 201)
    }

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

        let installed = "0.3.15-wave.7.83b8174"
        #expect(try admits(minimum: "0.3.15", maximum: "0.3.17", agentVersion: installed) == false)
        #expect(try admits(minimum: "0.3.15-0", maximum: "0.3.17", agentVersion: installed))

        // The normalised floor must still exclude what a floor is for.
        #expect(
            try admits(minimum: "0.3.15-0", maximum: "0.3.17", agentVersion: "0.3.14-wave.6.83b8174")
                == false
        )

        // The ceiling direction, which fails the same way and is just as silent.
        // `staged()` re-checks this window against the running agent on every
        // poll, so once the package is applied the check runs again with the new
        // version: a bare ceiling at the shipped version admits its prereleases,
        // one version below rejects them. (The terminal-outcome read is exempt --
        // `stagedForTerminalOutcome()` skips target matching by design.)
        let shipped = "0.3.17-wave.8.e764f85"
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

    @Test("root-side forward gate orders multi-digit waves numerically under the wave.N shape")
    func forwardGateOrdersMultiDigitWaves() throws {
        var fixture = try stagingFixture()
        fixture.manifest.rollbackFloor = 1
        let gate = EndpointUpdateForwardApplyGate(floorStore: InMemoryEndpointUpdateRollbackFloorStore())

        func decide(shipping: String, installed: String) throws -> EndpointUpdateForwardApplyDecision {
            var manifest = fixture.manifest
            manifest.releaseVersion = shipping
            return try gate.decide(manifest: manifest, installedReleaseVersion: installed)
        }

        #expect(try decide(shipping: "0.3.55-wave.10.1abcdef", installed: "0.3.55-wave.9.fffffff") == .apply)
        #expect(try decide(shipping: "0.3.55-wave.102.0000000", installed: "0.3.55-wave.91.fffffff") == .apply)
        #expect(throws: EndpointUpdateForwardApplyGateError.notForward) {
            try decide(shipping: "0.3.55-wave.9.fffffff", installed: "0.3.55-wave.10.1abcdef")
        }
        #expect(throws: EndpointUpdateForwardApplyGateError.notForward) {
            try decide(shipping: "0.3.55-wave.91.fffffff", installed: "0.3.55-wave.102.0000000")
        }
        #expect(try decide(shipping: "0.3.55-wave.102.0000000", installed: "0.3.55-wave.102.0000000") == .alreadyInstalled)
    }

    @Test("the first wave.N release is forward of an endpoint on the old waveN shape, which still parses")
    func forwardGateParsesTheOldTextualWaveShape() throws {
        var fixture = try stagingFixture()
        fixture.manifest.rollbackFloor = 1
        let gate = EndpointUpdateForwardApplyGate(floorStore: InMemoryEndpointUpdateRollbackFloorStore())

        // The new shape is no longer produced, but an endpoint still running a
        // waveN build must be able to take the first wave.N release, which raises Z.
        fixture.manifest.releaseVersion = "0.3.55-wave.1.abcdef0"
        #expect(try gate.decide(
            manifest: fixture.manifest,
            installedReleaseVersion: "0.3.54-wave99.3a98e67"
        ) == .apply)

        // The old textual identifiers are still parsed, not refused as invalid,
        // and still compare as text: this is the ordering the new shape fixes.
        fixture.manifest.releaseVersion = "0.3.51-wave102.7d3ccf8"
        #expect(throws: EndpointUpdateForwardApplyGateError.notForward) {
            try gate.decide(
                manifest: fixture.manifest,
                installedReleaseVersion: "0.3.51-wave91.2af7b88"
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

    @Test("root reader refuses a hard-linked lock and leaves the linked inode untouched")
    func rootReaderLeavesHardLinkedLockUntouched() throws {
        let directory = try TestDirectory()
        let retained = directory.path + "/retained"
        let lock = directory.path + "/.endpoint-update-stage-v1.lock"
        let bytes = Data("retained-bytes".utf8)
        #expect(FileManager.default.createFile(
            atPath: retained,
            contents: bytes,
            attributes: [.posixPermissions: 0o644]
        ))
        #expect(chmod(retained, 0o644) == 0)
        #expect(link(retained, lock) == 0)

        let reader = DarwinEndpointUpdateRootStagedPackageReader(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )
        #expect(throws: EndpointUpdateStoreError.persistence) {
            try reader.read()
        }

        var status = stat()
        #expect(stat(retained, &status) == 0)
        #expect(status.st_uid == geteuid())
        #expect(status.st_mode & 0o7777 == 0o644)
        #expect(status.st_nlink == 2)
        #expect(try Data(contentsOf: URL(fileURLWithPath: retained)) == bytes)
    }

    @Test("root reader reads an absent lock as an empty slot and never creates it")
    func rootReaderNeverCreatesLock() throws {
        let directory = try TestDirectory()
        let reader = DarwinEndpointUpdateRootStagedPackageReader(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )
        #expect(try reader.read() == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    @Test("daemon writer refuses a pre-existing unsafe lock without repairing it")
    func writerDoesNotRepairExistingLock() throws {
        let fixture = try stagingFixture()
        let directory = try TestDirectory()
        let lock = directory.path + "/.endpoint-update-stage-v1.lock"
        #expect(FileManager.default.createFile(
            atPath: lock,
            contents: nil,
            attributes: [.posixPermissions: 0o644]
        ))
        #expect(chmod(lock, 0o644) == 0)

        let writer = DarwinEndpointUpdateStore(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )
        #expect(throws: EndpointUpdateStoreError.persistence) {
            try writer.replace(EndpointUpdateStagedPackage(
                manifest: fixture.manifest,
                packageData: fixture.packageData
            ))
        }

        var status = stat()
        #expect(stat(lock, &status) == 0)
        #expect(status.st_mode & 0o7777 == 0o644)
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
    func verifyManifest(_: EndpointUpdateManifestV1) -> Bool { true }
    func verifyRollbackDirective(_: RollbackDirectiveV1) -> Bool { true }
    func carriesProjectReleaseRoot(_: String) -> Bool { true }
    var trustLineage: EndpointUpdateTrustLineage { .testOnly }
}

private struct ExactManifestSignatureVerifier: EndpointUpdateSignatureVerifier {
    let manifest: EndpointUpdateManifestV1

    func verifyManifest(_ manifest: EndpointUpdateManifestV1) -> Bool {
        manifest == self.manifest
    }

    func verifyRollbackDirective(_: RollbackDirectiveV1) -> Bool { false }
    func carriesProjectReleaseRoot(_: String) -> Bool { true }
    var trustLineage: EndpointUpdateTrustLineage { .testOnly }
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
