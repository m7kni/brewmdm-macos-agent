import BrewMDMProtocol
import CryptoKit
import Darwin
import Foundation
import Testing
@testable import BrewMDMEndpointUpdate

@Suite("Endpoint update terminal outcome composition")
struct EndpointUpdateTerminalOutcomeCompositionTests {
    @Test("exact installed release equality composes an applied outcome")
    func exactInstalledReleaseIsApplied() throws {
        let fixture = try terminalFixture()
        let composition = EndpointUpdateTerminalOutcomeComposition(
            stager: fixture.stager,
            failureStore: InMemoryEndpointUpdateApplyFailureStore(),
            installedReleaseVersion: { fixture.manifest.releaseVersion }
        )

        #expect(try composition.compose() == EndpointUpdateTerminalOutcomeCandidate(
            manifestID: fixture.manifest.manifestId,
            outcome: .applied,
            failure: nil
        ))
    }

    @Test("an expired staged record still composes the post-install applied outcome")
    func expiredStagedRecordStillComposesApplied() throws {
        let fixture = try terminalFixture(now: { $0.expiresAt })
        let composition = EndpointUpdateTerminalOutcomeComposition(
            stager: fixture.stager,
            failureStore: InMemoryEndpointUpdateApplyFailureStore(),
            installedReleaseVersion: { fixture.manifest.releaseVersion }
        )

        #expect(try composition.compose() == EndpointUpdateTerminalOutcomeCandidate(
            manifestID: fixture.manifest.manifestId,
            outcome: .applied,
            failure: nil
        ))
    }

    @Test("a matching failure drop composes failed when the installed release differs")
    func matchingFailureDropIsFailed() throws {
        let fixture = try terminalFixture()
        let composition = EndpointUpdateTerminalOutcomeComposition(
            stager: fixture.stager,
            failureStore: InMemoryEndpointUpdateApplyFailureStore(
                EndpointUpdateApplyFailureDrop(
                    manifestID: fixture.manifest.manifestId,
                    stage: .apply,
                    cause: .installerFailed
                )
            ),
            installedReleaseVersion: { "0.0.1" }
        )

        #expect(try composition.compose() == EndpointUpdateTerminalOutcomeCandidate(
            manifestID: fixture.manifest.manifestId,
            outcome: .failed,
            failure: EndpointUpdateFailureV1(stage: .apply, cause: .installerFailed)
        ))
    }

    @Test("a non-apply failure drop preserves its attributed terminal stage")
    func matchingAssessmentFailureDropPreservesStage() throws {
        let fixture = try terminalFixture()
        let composition = EndpointUpdateTerminalOutcomeComposition(
            stager: fixture.stager,
            failureStore: InMemoryEndpointUpdateApplyFailureStore(
                EndpointUpdateApplyFailureDrop(
                    manifestID: fixture.manifest.manifestId,
                    stage: .assessment,
                    cause: .assessmentRejected
                )
            ),
            installedReleaseVersion: { "0.0.1" }
        )

        #expect(try composition.compose() == EndpointUpdateTerminalOutcomeCandidate(
            manifestID: fixture.manifest.manifestId,
            outcome: .failed,
            failure: EndpointUpdateFailureV1(stage: .assessment, cause: .assessmentRejected)
        ))
    }

    @Test("a root refusal still composes when terminal staged revalidation rejects the bytes")
    func invalidStagedBytesWithFailureDropComposeTerminalFailure() throws {
        let fixture = try terminalFixture(corruptPackage: true)
        let composition = EndpointUpdateTerminalOutcomeComposition(
            stager: fixture.stager,
            failureStore: InMemoryEndpointUpdateApplyFailureStore(
                EndpointUpdateApplyFailureDrop(
                    manifestID: fixture.manifest.manifestId,
                    stage: .apply,
                    cause: .packageRejected
                )
            ),
            installedReleaseVersion: { "0.0.1" }
        )

        #expect(try composition.compose() == EndpointUpdateTerminalOutcomeCandidate(
            manifestID: fixture.manifest.manifestId,
            outcome: .failed,
            failure: EndpointUpdateFailureV1(stage: .apply, cause: .packageRejected)
        ))
    }

    @Test("a failure drop for another manifest cannot terminate the staged update")
    func unrelatedFailureDropDoesNotTerminate() throws {
        let fixture = try terminalFixture()
        let composition = EndpointUpdateTerminalOutcomeComposition(
            stager: fixture.stager,
            failureStore: InMemoryEndpointUpdateApplyFailureStore(
                EndpointUpdateApplyFailureDrop(
                    manifestID: "ffffffff-ffff-4fff-8fff-ffffffffffff",
                    stage: .apply,
                    cause: .installerFailed
                )
            ),
            installedReleaseVersion: { "0.0.1" }
        )

        #expect(try composition.compose() == nil)
    }

    @Test("a retry hold for the staged manifest suppresses the applied outcome until it lifts")
    func retryHoldSuppressesAppliedOutcome() throws {
        let fixture = try terminalFixture()
        let hold = EndpointUpdateApplyFailureDrop(
            manifestID: fixture.manifest.manifestId,
            stage: .apply,
            cause: .installerFailed,
            retryPending: true
        )
        let held = EndpointUpdateTerminalOutcomeComposition(
            stager: fixture.stager,
            failureStore: InMemoryEndpointUpdateApplyFailureStore(hold),
            installedReleaseVersion: { fixture.manifest.releaseVersion }
        )
        #expect(try held.compose() == nil)

        let differentVersion = EndpointUpdateTerminalOutcomeComposition(
            stager: fixture.stager,
            failureStore: InMemoryEndpointUpdateApplyFailureStore(hold),
            installedReleaseVersion: { "0.0.1" }
        )
        #expect(try differentVersion.compose() == nil)

        let otherHold = EndpointUpdateApplyFailureDrop(
            manifestID: "ffffffff-ffff-4fff-8fff-ffffffffffff",
            stage: .apply,
            cause: .installerFailed,
            retryPending: true
        )
        let unrelated = EndpointUpdateTerminalOutcomeComposition(
            stager: fixture.stager,
            failureStore: InMemoryEndpointUpdateApplyFailureStore(otherHold),
            installedReleaseVersion: { fixture.manifest.releaseVersion }
        )
        #expect(try unrelated.compose() == EndpointUpdateTerminalOutcomeCandidate(
            manifestID: fixture.manifest.manifestId,
            outcome: .applied,
            failure: nil
        ))
    }

    @Test("an exhausted retry budget reports failed although the replaced bundle matches the staged release")
    func exhaustedRetryBudgetOutranksBundleVersionEquality() throws {
        let fixture = try terminalFixture()
        let store = InMemoryEndpointUpdateApplyFailureStore(
            EndpointUpdateApplyFailureDrop(
                manifestID: fixture.manifest.manifestId,
                stage: .apply,
                cause: .installerFailed,
                retryPending: true
            )
        )
        let composition = EndpointUpdateTerminalOutcomeComposition(
            stager: fixture.stager,
            failureStore: store,
            installedReleaseVersion: { fixture.manifest.releaseVersion }
        )
        // Retry in flight: nothing is reported and the staged package stays.
        #expect(try composition.compose() == nil)

        // The root job spends the last attempt and replaces the hold.
        for cause in [EndpointUpdateFailureCauseV1.installerFailed, .applyAttemptsExhausted] {
            try store.write(EndpointUpdateApplyFailureDrop(
                manifestID: fixture.manifest.manifestId,
                stage: .apply,
                cause: cause
            ))
            #expect(try composition.compose() == EndpointUpdateTerminalOutcomeCandidate(
                manifestID: fixture.manifest.manifestId,
                outcome: .failed,
                failure: EndpointUpdateFailureV1(stage: .apply, cause: cause)
            ))
        }

        // A terminal drop for another manifest does not take the staged one.
        try store.write(EndpointUpdateApplyFailureDrop(
            manifestID: "ffffffff-ffff-4fff-8fff-ffffffffffff",
            stage: .apply,
            cause: .installerFailed
        ))
        #expect(try composition.compose() == EndpointUpdateTerminalOutcomeCandidate(
            manifestID: fixture.manifest.manifestId,
            outcome: .applied,
            failure: nil
        ))
    }

    @Test("a manifest expiry that replaces a held retry reports failed although the replaced bundle matches")
    func manifestExpiryEndingHeldRetryStaysFailed() throws {
        let fixture = try terminalFixture()
        let store = InMemoryEndpointUpdateApplyFailureStore(
            EndpointUpdateApplyFailureDrop(
                manifestID: fixture.manifest.manifestId,
                stage: .apply,
                cause: .installerFailed,
                retryPending: true
            )
        )
        let composition = EndpointUpdateTerminalOutcomeComposition(
            stager: fixture.stager,
            failureStore: store,
            installedReleaseVersion: { fixture.manifest.releaseVersion }
        )
        #expect(try composition.compose() == nil)

        // The endpoint stays offline until expiry: the root job replaces the hold.
        try store.write(EndpointUpdateApplyFailureDrop(
            manifestID: fixture.manifest.manifestId,
            stage: .apply,
            cause: .manifestExpired
        ))
        #expect(try composition.compose() == EndpointUpdateTerminalOutcomeCandidate(
            manifestID: fixture.manifest.manifestId,
            outcome: .failed,
            failure: EndpointUpdateFailureV1(stage: .apply, cause: .manifestExpired)
        ))

        // An expiry drop for another manifest does not turn a real success into a failure.
        try store.write(EndpointUpdateApplyFailureDrop(
            manifestID: "ffffffff-ffff-4fff-8fff-ffffffffffff",
            stage: .apply,
            cause: .manifestExpired
        ))
        #expect(try composition.compose() == EndpointUpdateTerminalOutcomeCandidate(
            manifestID: fixture.manifest.manifestId,
            outcome: .applied,
            failure: nil
        ))
    }

    @Test("a retry hold is never reported as a terminal failure")
    func retryHoldIsNotATerminalFailure() throws {
        let fixture = try terminalFixture(corruptPackage: true)
        let composition = EndpointUpdateTerminalOutcomeComposition(
            stager: fixture.stager,
            failureStore: InMemoryEndpointUpdateApplyFailureStore(
                EndpointUpdateApplyFailureDrop(
                    manifestID: fixture.manifest.manifestId,
                    stage: .apply,
                    cause: .installerFailed,
                    retryPending: true
                )
            ),
            installedReleaseVersion: { "0.0.1" }
        )
        #expect(throws: EndpointUpdateStagingError.rejected) {
            try composition.compose()
        }
    }

    @Test("a retry hold persists across restart and only its canonical form is accepted")
    func retryHoldPersistsAcrossRestart() throws {
        let fixture = try ApplyFailureFixture()
        let hold = EndpointUpdateApplyFailureDrop(
            manifestID: fixture.drop.manifestID,
            stage: .apply,
            cause: .installerFailed,
            retryPending: true
        )
        try fixture.store().write(hold)
        #expect(try fixture.store().read() == hold)
        #expect(try fixture.store().read() != fixture.drop)

        for noncanonical in [
            "{\"cause\":\"installer-failed\",\"manifestId\":\"\(hold.manifestID)\",\"retryPending\":false,\"stage\":\"apply\"}",
            "{\"cause\":\"installer-failed\",\"manifestId\":\"\(hold.manifestID)\",\"retryPending\":1,\"stage\":\"apply\"}",
        ] {
            let rejected = try ApplyFailureFixture()
            try rejected.writeRecord(Data(noncanonical.utf8))
            #expect(throws: EndpointUpdateStoreError.persistence) {
                try rejected.store().read()
            }
        }
    }

    @Test("failure drop persists privately across restart")
    func failureDropPersistsAcrossRestart() throws {
        let directory = try TerminalTestDirectory()
        let drop = EndpointUpdateApplyFailureDrop(
            manifestID: "00000000-0000-4000-8000-000000000001",
            stage: .assessment,
            cause: .assessmentRejected
        )
        try DarwinEndpointUpdateApplyFailureStore(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        ).write(drop)

        let restarted = DarwinEndpointUpdateApplyFailureStore(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )
        #expect(try restarted.read() == drop)
    }

    @Test("group/world-writable directories and unsafe locks fail closed")
    func applyFailureStoreRejectsUnsafeDirectoryAndLock() throws {
        let groupWritableDirectory = try ApplyFailureFixture()
        try groupWritableDirectory.setDirectoryMode(S_IRWXU | S_IWGRP | S_IXGRP)
        #expect(throws: EndpointUpdateStoreError.persistence) {
            try groupWritableDirectory.store().read()
        }

        let worldWritableDirectory = try ApplyFailureFixture()
        try worldWritableDirectory.setDirectoryMode(S_IRWXU | S_IWOTH | S_IXOTH)
        #expect(throws: EndpointUpdateStoreError.persistence) {
            try worldWritableDirectory.store().read()
        }

        let permissiveLock = try ApplyFailureFixture()
        try permissiveLock.writeLock(mode: S_IRUSR | S_IWUSR | S_IWGRP)
        #expect(throws: EndpointUpdateStoreError.persistence) {
            try permissiveLock.store().read()
        }

        let linkedLock = try ApplyFailureFixture()
        try linkedLock.writeLock(mode: S_IRUSR | S_IWUSR)
        try linkedLock.hardLinkLock()
        #expect(throws: EndpointUpdateStoreError.persistence) {
            try linkedLock.store().read()
        }
    }

    @Test("symlinked, hard-linked, and permissive failure drops fail closed")
    func applyFailureStoreRejectsUnsafeRecords() throws {
        let symlinked = try ApplyFailureFixture()
        let replacement = symlinked.directory.appending(path: "replacement")
        try Data("replacement".utf8).write(to: replacement)
        try FileManager.default.createSymbolicLink(
            at: symlinked.recordURL,
            withDestinationURL: replacement
        )
        #expect(throws: EndpointUpdateStoreError.persistence) {
            try symlinked.store().read()
        }

        let hardLinked = try ApplyFailureFixture()
        try hardLinked.writeRecord(hardLinked.canonicalDropData)
        try hardLinked.hardLinkRecord()
        #expect(throws: EndpointUpdateStoreError.persistence) {
            try hardLinked.store().read()
        }

        let permissive = try ApplyFailureFixture()
        try permissive.writeRecord(permissive.canonicalDropData)
        guard chmod(permissive.recordURL.path, S_IRUSR | S_IWUSR | S_IRGRP) == 0 else {
            throw POSIXError(.EPERM)
        }
        #expect(throws: EndpointUpdateStoreError.persistence) {
            try permissive.store().read()
        }
    }

    @Test("substituted temporary records preserve their target and safe crash remnants recover")
    func applyFailureStoreHandlesTemporaryRecordsSafely() throws {
        let substituted = try ApplyFailureFixture()
        let replacement = substituted.directory.appending(path: "replacement")
        try Data("replacement".utf8).write(to: replacement)
        try FileManager.default.createSymbolicLink(
            at: substituted.temporaryURL,
            withDestinationURL: replacement
        )
        #expect(throws: EndpointUpdateStoreError.persistence) {
            try substituted.store().write(substituted.drop)
        }
        #expect(try Data(contentsOf: replacement) == Data("replacement".utf8))

        let crashLeft = try ApplyFailureFixture()
        try crashLeft.writeTemporaryRecord(Data("crash-left".utf8))
        try crashLeft.store().write(crashLeft.drop)
        #expect(try crashLeft.store().read() == crashLeft.drop)
        #expect(!FileManager.default.fileExists(atPath: crashLeft.temporaryURL.path))
    }

    @Test("empty, malformed, noncanonical, extra-field, and invalid manifest records fail closed")
    func applyFailureStoreRejectsInvalidRecords() throws {
        let records = [
            Data(),
            Data("not-json".utf8),
            Data("{\"manifestId\": \"00000000-0000-4000-8000-000000000001\"}".utf8),
            Data("{\"manifestId\":\"00000000-0000-4000-8000-000000000001\",\"extra\":true}".utf8),
            Data("{\"manifestId\":\"not-a-manifest-id\"}".utf8),
        ]
        for record in records {
            let fixture = try ApplyFailureFixture()
            try fixture.writeRecord(record)
            #expect(throws: EndpointUpdateStoreError.persistence) {
                try fixture.store().read()
            }
        }
    }

    @Test("concurrent separate Darwin stores leave one complete valid submitted drop")
    func concurrentApplyFailureStoresPublishOneCompleteDrop() async throws {
        let fixture = try ApplyFailureFixture()
        let first = fixture.store()
        let second = fixture.store()
        let firstDrop = EndpointUpdateApplyFailureDrop(
            manifestID: "00000000-0000-4000-8000-000000000001",
            stage: .apply,
            cause: .installerFailed
        )
        let secondDrop = EndpointUpdateApplyFailureDrop(
            manifestID: "00000000-0000-4000-8000-000000000002",
            stage: .apply,
            cause: .installerFailed
        )

        let outcomes = await withTaskGroup(of: Bool.self, returning: [Bool].self) { group in
            group.addTask { (try? first.write(firstDrop)) != nil }
            group.addTask { (try? second.write(secondDrop)) != nil }
            var results = [Bool]()
            for await result in group { results.append(result) }
            return results
        }

        #expect(outcomes.filter { $0 }.count == 2)
        let submitted = try fixture.store().read()
        #expect(submitted == firstDrop || submitted == secondDrop)
        #expect(try Data(contentsOf: fixture.recordURL) == fixture.canonicalData(for: submitted!))
    }

    @Test("terminal reconciliation restores a missing staged receipt before delivering the outcome")
    func terminalReconciliationRestoresMissingStageReceipt() async throws {
        let fixture = try terminalFixture()
        let failureStore = InMemoryEndpointUpdateApplyFailureStore()
        let transport = TerminalReceiptTransport()
        let journal = EndpointUpdateReceiptJournal(
            store: InMemoryEndpointUpdateReceiptStore(),
            client: EndpointUpdateDeliveryClient(transport: transport),
            terminalCleanup: {
                try fixture.stager.clear()
                try failureStore.clear()
            }
        )
        let composition = EndpointUpdateTerminalOutcomeComposition(
            stager: fixture.stager,
            failureStore: failureStore,
            installedReleaseVersion: { fixture.manifest.releaseVersion }
        )

        #expect(try await composition.reconcile(with: journal))
        #expect(await transport.deliveredPaths() == [
            "/agent/v1/endpoint-update/stages",
            "/agent/v1/endpoint-update/outcomes",
        ])
        #expect(try await journal.current() == nil)
        #expect(try fixture.stager.stagedForTerminalOutcome() == nil)
    }
}

private func terminalFixture(
    now: (EndpointUpdateManifestV1) -> UInt64 = { $0.issuedAt },
    corruptPackage: Bool = false
) throws -> TerminalFixture {
    var manifest = try endpointUpdateTestVector().manifest
    let expectedPackageData = Data(repeating: 0x71, count: Int(manifest.packageSizeBytes))
    manifest.packageSha256 = DeviceAuthenticationProtocolV1.encodeCanonicalBase64URL(
        Data(SHA256.hash(data: expectedPackageData))
    )
    var packageData = expectedPackageData
    if corruptPackage { packageData[packageData.startIndex] ^= 0xFF }
    let store = InMemoryEndpointUpdateStore()
    try store.replace(EndpointUpdateStagedPackage(
        manifest: manifest,
        packageData: packageData
    ))
    let currentTime = now(manifest)
    return TerminalFixture(
        manifest: manifest,
        stager: EndpointUpdateStager(
            store: store,
            verifier: TerminalSignatureVerifier(manifest: manifest),
            target: EndpointUpdateTarget(
                packageIdentifier: manifest.packageIdentifier,
                developerTeamIdentifier: manifest.developerTeamIdentifier,
                agentVersion: "999.0.0",
                macOSVersion: manifest.compatibility.minimumMacOSVersion
            ),
            now: { currentTime }
        )
    )
}

private struct TerminalFixture {
    let manifest: EndpointUpdateManifestV1
    let stager: EndpointUpdateStager<InMemoryEndpointUpdateStore, TerminalSignatureVerifier>
}

private struct TerminalSignatureVerifier: EndpointUpdateSignatureVerifier {
    let manifest: EndpointUpdateManifestV1

    func verifyManifest(_ manifest: EndpointUpdateManifestV1) -> Bool {
        manifest == self.manifest
    }

    func verifyRollbackDirective(_: RollbackDirectiveV1) -> Bool { false }
    func carriesProjectReleaseRoot(_: String) -> Bool { true }
    var trustLineage: EndpointUpdateTrustLineage { .testOnly }
}

private actor TerminalReceiptTransport: EndpointUpdateHTTPTransport {
    private var paths: [String] = []

    func send(_ request: EndpointUpdateHTTPRequest) async throws -> EndpointUpdateHTTPResponse {
        paths.append(request.path)
        return EndpointUpdateHTTPResponse(
            statusCode: 204,
            contentType: nil,
            contentEncoding: nil,
            cacheControl: "no-store",
            body: Data()
        )
    }

    func deliveredPaths() -> [String] {
        paths
    }
}

private final class TerminalTestDirectory {
    let path: String

    init() throws {
        let url = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        guard chown(url.path, geteuid(), getegid()) == 0,
              chmod(url.path, S_IRWXU) == 0
        else {
            throw EndpointUpdateStoreError.persistence
        }
        path = url.path
    }

    deinit {
        try? FileManager.default.removeItem(atPath: path)
    }
}

private final class ApplyFailureFixture: @unchecked Sendable {
    let directory: URL
    let drop = EndpointUpdateApplyFailureDrop(
        manifestID: "00000000-0000-4000-8000-000000000001",
        stage: .apply,
        cause: .installerFailed
    )

    var recordURL: URL {
        directory.appending(path: "endpoint-update-apply-failure-v1.json")
    }

    var temporaryURL: URL {
        directory.appending(path: ".endpoint-update-apply-failure-v1.json.tmp")
    }

    var lockURL: URL {
        directory.appending(path: ".endpoint-update-apply-failure-v1.lock")
    }

    var lockAliasURL: URL {
        directory.appending(path: ".endpoint-update-apply-failure-v1.lock.alias")
    }

    var recordAliasURL: URL {
        directory.appending(path: "endpoint-update-apply-failure-v1.json.alias")
    }

    var canonicalDropData: Data { canonicalData(for: drop) }

    init() throws {
        directory = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appending(
                path: "brewmdm-apply-failure-\(UUID().uuidString)",
                directoryHint: .isDirectory
            )
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: false
        )
        guard chown(directory.path, geteuid(), getegid()) == 0,
              chmod(directory.path, S_IRWXU) == 0
        else {
            throw POSIXError(.EPERM)
        }
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    func store() -> DarwinEndpointUpdateApplyFailureStore {
        DarwinEndpointUpdateApplyFailureStore(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )
    }

    /// Sorted keys. The store validates the encoded bytes as a refusal request,
    /// so a root-written file cannot hold a stage/cause pair the wire would
    /// refuse.
    func canonicalData(for drop: EndpointUpdateApplyFailureDrop) -> Data {
        Data(
            "{\"cause\":\"\(drop.cause.rawValue)\",\"manifestId\":\"\(drop.manifestID)\",\"stage\":\"\(drop.stage.rawValue)\"}"
                .utf8
        )
    }

    func writeRecord(_ data: Data) throws {
        try write(data, to: recordURL)
    }

    func writeTemporaryRecord(_ data: Data) throws {
        try write(data, to: temporaryURL)
    }

    func writeLock(mode: mode_t) throws {
        try write(Data(), to: lockURL)
        guard chmod(lockURL.path, mode) == 0 else {
            throw POSIXError(.EPERM)
        }
    }

    func hardLinkLock() throws {
        try hardLink(lockURL, lockAliasURL)
    }

    func hardLinkRecord() throws {
        try hardLink(recordURL, recordAliasURL)
    }

    func setDirectoryMode(_ mode: mode_t) throws {
        guard chmod(directory.path, mode) == 0 else {
            throw POSIXError(.EPERM)
        }
    }

    private func write(_ data: Data, to url: URL) throws {
        try? FileManager.default.removeItem(at: url)
        try data.write(to: url)
        guard chown(url.path, geteuid(), getegid()) == 0,
              chmod(url.path, S_IRUSR | S_IWUSR) == 0
        else {
            throw POSIXError(.EPERM)
        }
    }

    private func hardLink(_ source: URL, _ destination: URL) throws {
        guard link(source.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
