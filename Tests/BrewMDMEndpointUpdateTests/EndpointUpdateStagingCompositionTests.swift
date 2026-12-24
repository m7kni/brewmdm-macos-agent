import BrewMDMProtocol
import CryptoKit
import Darwin
import Foundation
import Testing

@testable import BrewMDMEndpointUpdate

@Suite("endpoint update staging composition")
struct EndpointUpdateStagingCompositionTests {
    @Test("An interrupted publication resumes at acknowledgement without another package request")
    func resumesWithoutDownload() async throws {
        let fixture = try compositionFixture()
        let directory = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(chown(directory.path, geteuid(), getegid()) == 0)
        #expect(chmod(directory.path, 0o700) == 0)
        let manifest = fixture.manifest
        let store = DarwinEndpointUpdateStore(
            testDirectory: directory.path, expectedOwnerID: geteuid(), expectedGroupID: getegid()
        )
        try store.replace(.init(manifest: manifest, packageData: fixture.packageData))
        try FileManager.default.moveItem(
            at: directory.appendingPathComponent("endpoint-update-stage-v1.json"),
            to: directory.appendingPathComponent(".endpoint-update-stage-v1.json.tmp")
        )
        let stager = EndpointUpdateStager(
            store: store, verifier: CompositionSignatureVerifier(),
            target: EndpointUpdateTarget(
                packageIdentifier: manifest.packageIdentifier,
                developerTeamIdentifier: manifest.developerTeamIdentifier,
                agentVersion: manifest.compatibility.minimumAgentVersion,
                macOSVersion: manifest.compatibility.minimumMacOSVersion
            ),
            now: { manifest.issuedAt }
        )
        let http = CompositionHTTPTransport(resolveBody: try resolveBody(manifest))
        let package = CompositionPackageTransport(response: packageResponse(fixture: fixture))
        let receipts = InMemoryEndpointUpdateReceiptStore()
        let composition = EndpointUpdateStagingComposition(
            httpTransport: http, packageTransport: package, stager: stager,
            assessor: CompositionAssessor(expectedData: fixture.packageData), receiptStore: receipts
        )
        try await composition.runOnce()
        #expect(await package.paths().isEmpty)
        #expect(try receipts.read() == .staged(manifestID: manifest.manifestId))
        #expect(await http.requests().map(\.path) == [
            "/agent/v1/endpoint-update/resolve", "/agent/v1/endpoint-update/stages",
        ])
    }

    @Test("resolves, downloads, assesses, durably stages, and acknowledges without applying")
    func composesThroughStagedReceipt() async throws {
        let fixture = try compositionFixture()
        let http = CompositionHTTPTransport(resolveBody: try resolveBody(fixture.manifest))
        let package = CompositionPackageTransport(
            response: packageResponse(fixture: fixture)
        )
        let receiptStore = InMemoryEndpointUpdateReceiptStore()
        let composition = EndpointUpdateStagingComposition(
            httpTransport: http,
            packageTransport: package,
            stager: fixture.stager,
            assessor: CompositionAssessor(expectedData: fixture.packageData),
            receiptStore: receiptStore
        )

        #expect(try await composition.runOnce() == EndpointUpdateRolloutLimitsV1.assignmentPollIntervalFloorSeconds)
        #expect(try fixture.store.read()?.manifest == fixture.manifest)
        #expect(try receiptStore.read() == .staged(manifestID: fixture.manifest.manifestId))
        #expect(await package.paths() == [
            "/agent/v1/endpoint-update/packages/\(fixture.manifest.manifestId)"
        ])
        #expect(await http.requests().map(\.path) == [
            "/agent/v1/endpoint-update/resolve",
            "/agent/v1/endpoint-update/stages",
        ])
    }

    @Test("verifies the manifest it was served, never a re-encoding of it")
    func admitsWithoutReencodingTheManifest() async throws {
        // The verifier here accepts the decoded manifest and refuses every
        // byte-level entry point. A composition that re-encodes a signed
        // document in order to check its signature cannot get past it.
        //
        // Re-encoding was not wrong for any input a test can construct, which
        // is exactly why nothing caught it: it made signature validity depend
        // on this process's encoder reproducing the signer's, and that
        // dependency is invisible until the two disagree. macos-agent#47.
        let fixture = try compositionFixture(verifier: TransportRefusingVerifier())
        let http = CompositionHTTPTransport(resolveBody: try resolveBody(fixture.manifest))
        let package = CompositionPackageTransport(
            response: packageResponse(fixture: fixture)
        )
        let composition = EndpointUpdateStagingComposition(
            httpTransport: http,
            packageTransport: package,
            stager: fixture.stager,
            assessor: CompositionAssessor(expectedData: fixture.packageData),
            receiptStore: InMemoryEndpointUpdateReceiptStore()
        )

        #expect(
            try await composition.runOnce()
                == EndpointUpdateRolloutLimitsV1.assignmentPollIntervalFloorSeconds
        )
        #expect(try fixture.store.read()?.manifest == fixture.manifest)
    }

    @Test("will not replace a different unapplied staged package")
    func refusesConflictingStageBeforeDownload() async throws {
        let fixture = try compositionFixture()
        _ = try fixture.stager.stage(
            manifestTransport: fixture.manifestTransport,
            packageData: fixture.packageData
        )
        var replacement = fixture.manifest
        replacement.manifestId = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
        let http = CompositionHTTPTransport(resolveBody: try resolveBody(replacement))
        let package = CompositionPackageTransport(
            response: packageResponse(fixture: fixture)
        )
        let composition = EndpointUpdateStagingComposition(
            httpTransport: http,
            packageTransport: package,
            stager: fixture.stager,
            assessor: CompositionAssessor(expectedData: fixture.packageData),
            receiptStore: InMemoryEndpointUpdateReceiptStore()
        )

        do {
            _ = try await composition.runOnce()
            Issue.record("expected an attributable staged-package conflict")
        } catch let error as EndpointUpdateManifestAttributionError {
            #expect(error.manifestID == replacement.manifestId)
            #expect(error.underlying as? EndpointUpdateStagingCompositionError == .stagedPackageConflict)
        } catch {
            Issue.record("expected manifest attribution, got \(error)")
        }
        #expect(await package.paths().isEmpty)
        #expect(try fixture.store.read()?.manifest == fixture.manifest)
    }

    @Test(
        "authentication rejection survives every authenticated staging phase",
        arguments: [
            CompositionAuthenticationFailure.resolve,
            CompositionAuthenticationFailure.package,
            CompositionAuthenticationFailure.stageReceipt,
        ]
    )
    func preservesAuthenticationRejection(
        failure: CompositionAuthenticationFailure
    ) async throws {
        let fixture = try compositionFixture()
        let http = CompositionHTTPTransport(
            resolveBody: try resolveBody(fixture.manifest),
            unauthorizedPath: failure.httpPath
        )
        let package = CompositionPackageTransport(
            response: packageResponse(fixture: fixture),
            unauthorized: failure == .package
        )
        let composition = EndpointUpdateStagingComposition(
            httpTransport: http,
            packageTransport: package,
            stager: fixture.stager,
            assessor: CompositionAssessor(expectedData: fixture.packageData),
            receiptStore: InMemoryEndpointUpdateReceiptStore()
        )

        await #expect(throws: EndpointUpdateAuthenticationError.unauthorized) {
            try await composition.runOnce()
        }
    }
}

enum CompositionAuthenticationFailure: Sendable {
    case resolve
    case package
    case stageReceipt

    var httpPath: String? {
        switch self {
        case .resolve:
            "/agent/v1/endpoint-update/resolve"
        case .package:
            nil
        case .stageReceipt:
            "/agent/v1/endpoint-update/stages"
        }
    }
}

private func compositionFixture<Verifier: EndpointUpdateSignatureVerifier>(
    verifier: Verifier
) throws -> CompositionFixture<Verifier> {
    let packageData = Data("assessed endpoint update package".utf8)
    var manifest = try endpointUpdateTestVector().manifest
    manifest.packageSizeBytes = UInt64(packageData.count)
    manifest.packageSha256 = DeviceAuthenticationProtocolV1.encodeCanonicalBase64URL(
        Data(SHA256.hash(data: packageData))
    )
    let store = InMemoryEndpointUpdateStore()
    let issuedAt = manifest.issuedAt
    return CompositionFixture(
        manifest: manifest,
        manifestTransport: try JSONEncoder().encode(manifest),
        packageData: packageData,
        store: store,
        stager: EndpointUpdateStager(
            store: store,
            verifier: verifier,
            target: EndpointUpdateTarget(
                packageIdentifier: manifest.packageIdentifier,
                developerTeamIdentifier: manifest.developerTeamIdentifier,
                agentVersion: manifest.compatibility.minimumAgentVersion,
                macOSVersion: manifest.compatibility.minimumMacOSVersion
            ),
            now: { issuedAt }
        )
    )
}

private func compositionFixture() throws -> CompositionFixture<CompositionSignatureVerifier> {
    try compositionFixture(verifier: CompositionSignatureVerifier())
}

private struct CompositionFixture<Verifier: EndpointUpdateSignatureVerifier> {
    let manifest: EndpointUpdateManifestV1
    let manifestTransport: Data
    let packageData: Data
    let store: InMemoryEndpointUpdateStore
    let stager: EndpointUpdateStager<InMemoryEndpointUpdateStore, Verifier>
}

private struct CompositionSignatureVerifier: EndpointUpdateSignatureVerifier {
    func verifyManifest(_: EndpointUpdateManifestV1) -> Bool { true }
    func verifyRollbackDirective(_: RollbackDirectiveV1) -> Bool { true }
    func carriesProjectReleaseRoot(_: String) -> Bool { true }
    var trustLineage: EndpointUpdateTrustLineage { .testOnly }
}

/// Accepts a decoded manifest and refuses every byte-level entry point, so any
/// caller that re-encodes in order to verify fails outright.
private struct TransportRefusingVerifier: EndpointUpdateSignatureVerifier {
    func verifyManifest(_: EndpointUpdateManifestV1) -> Bool { true }
    func verifyRollbackDirective(_: RollbackDirectiveV1) -> Bool { true }
    func carriesProjectReleaseRoot(_: String) -> Bool { true }
    var trustLineage: EndpointUpdateTrustLineage { .testOnly }
    func verifyManifestTransport(_: Data) -> EndpointUpdateManifestV1? { nil }
    func verifyRollbackDirectiveTransport(_: Data) -> RollbackDirectiveV1? { nil }
}

private struct CompositionAssessor: EndpointUpdatePackageAssessing {
    let expectedData: Data

    func assess(
        packageFile: EndpointUpdatePackageFile,
        manifest: EndpointUpdateManifestV1
    ) throws -> EndpointUpdatePackageAssessment {
        let packageData = try packageFile.mappedData()
        guard packageData == expectedData else {
            throw EndpointUpdatePackageAssessmentError.rejected
        }
        return EndpointUpdatePackageAssessment(
            packageIdentifier: manifest.packageIdentifier,
            developerTeamIdentifier: manifest.developerTeamIdentifier,
            releaseVersion: manifest.releaseVersion
        )
    }
}

private actor CompositionHTTPTransport: EndpointUpdateHTTPTransport {
    private let resolveBody: Data
    private let unauthorizedPath: String?
    private var recorded: [EndpointUpdateHTTPRequest] = []

    init(resolveBody: Data, unauthorizedPath: String? = nil) {
        self.resolveBody = resolveBody
        self.unauthorizedPath = unauthorizedPath
    }

    func send(_ request: EndpointUpdateHTTPRequest) async throws -> EndpointUpdateHTTPResponse {
        recorded.append(request)
        if request.path == unauthorizedPath {
            throw EndpointUpdateAuthenticationError.unauthorized
        }
        switch request.path {
        case "/agent/v1/endpoint-update/resolve":
            return EndpointUpdateHTTPResponse(
                statusCode: 200,
                contentType: "application/json",
                contentEncoding: nil,
                cacheControl: "no-store",
                body: resolveBody
            )
        case "/agent/v1/endpoint-update/stages":
            return EndpointUpdateHTTPResponse(
                statusCode: 204,
                contentType: nil,
                contentEncoding: nil,
                cacheControl: "no-store",
                body: Data()
            )
        default:
            throw CompositionFailure.unexpectedRequest
        }
    }

    func requests() -> [EndpointUpdateHTTPRequest] { recorded }
}

private actor CompositionPackageTransport: EndpointUpdatePackageTransport {
    private let response: EndpointUpdatePackageResponse
    private let unauthorized: Bool
    private var requestedPaths: [String] = []

    init(response: EndpointUpdatePackageResponse, unauthorized: Bool = false) {
        self.response = response
        self.unauthorized = unauthorized
    }

    func get(path: String) async throws -> EndpointUpdatePackageResponse {
        requestedPaths.append(path)
        if unauthorized {
            throw EndpointUpdateAuthenticationError.unauthorized
        }
        return response
    }

    func paths() -> [String] { requestedPaths }
}

private func packageResponse<Verifier: EndpointUpdateSignatureVerifier>(
    fixture: CompositionFixture<Verifier>
) -> EndpointUpdatePackageResponse {
    EndpointUpdatePackageResponse(
        head: EndpointUpdatePackageResponseHead(
            status: 200,
            contentType: "application/octet-stream",
            contentEncoding: nil,
            cacheControl: "no-store",
            contentLength: fixture.manifest.packageSizeBytes,
            redirected: false
        ),
        body: AsyncThrowingStream { continuation in
            continuation.yield(fixture.packageData)
            continuation.finish()
        }
    )
}

private func resolveBody(_ manifest: EndpointUpdateManifestV1) throws -> Data {
    let manifestObject = try JSONSerialization.jsonObject(with: JSONEncoder().encode(manifest))
    return try JSONSerialization.data(
        withJSONObject: [
            "assignment": ["manifest": manifestObject],
            "rollbackAssignment": NSNull(),
            "pollAfterSeconds": EndpointUpdateRolloutLimitsV1.assignmentPollIntervalFloorSeconds,
        ],
        options: [.sortedKeys]
    )
}

private enum CompositionFailure: Error {
    case unexpectedRequest
}
