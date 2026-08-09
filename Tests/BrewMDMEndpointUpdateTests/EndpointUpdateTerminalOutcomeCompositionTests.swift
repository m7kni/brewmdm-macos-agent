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
            outcome: .applied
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
            outcome: .applied
        ))
    }

    @Test("a matching failure drop composes failed when the installed release differs")
    func matchingFailureDropIsFailed() throws {
        let fixture = try terminalFixture()
        let composition = EndpointUpdateTerminalOutcomeComposition(
            stager: fixture.stager,
            failureStore: InMemoryEndpointUpdateApplyFailureStore(
                EndpointUpdateApplyFailureDrop(manifestID: fixture.manifest.manifestId)
            ),
            installedReleaseVersion: { "0.0.1" }
        )

        #expect(try composition.compose() == EndpointUpdateTerminalOutcomeCandidate(
            manifestID: fixture.manifest.manifestId,
            outcome: .failed
        ))
    }

    @Test("a failure drop for another manifest cannot terminate the staged update")
    func unrelatedFailureDropDoesNotTerminate() throws {
        let fixture = try terminalFixture()
        let composition = EndpointUpdateTerminalOutcomeComposition(
            stager: fixture.stager,
            failureStore: InMemoryEndpointUpdateApplyFailureStore(
                EndpointUpdateApplyFailureDrop(
                    manifestID: "ffffffff-ffff-4fff-8fff-ffffffffffff"
                )
            ),
            installedReleaseVersion: { "0.0.1" }
        )

        #expect(try composition.compose() == nil)
    }

    @Test("failure drop persists privately across restart")
    func failureDropPersistsAcrossRestart() throws {
        let directory = try TerminalTestDirectory()
        let drop = EndpointUpdateApplyFailureDrop(
            manifestID: "00000000-0000-4000-8000-000000000001"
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
    now: (EndpointUpdateManifestV1) -> UInt64 = { $0.issuedAt }
) throws -> TerminalFixture {
    var manifest = try endpointUpdateTestVector().manifest
    let packageData = Data(repeating: 0x71, count: Int(manifest.packageSizeBytes))
    manifest.packageSha256 = DeviceAuthenticationProtocolV1.encodeCanonicalBase64URL(
        Data(SHA256.hash(data: packageData))
    )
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
