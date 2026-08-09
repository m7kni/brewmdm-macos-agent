import BrewMDMProtocol
import CryptoKit
import Foundation
import Testing

@testable import BrewMDMEndpointUpdate

@Suite("endpoint update staging composition")
struct EndpointUpdateStagingCompositionTests {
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
        #expect(try fixture.floorStore.current() == fixture.manifest.rollbackFloor)
        #expect(try receiptStore.read() == .staged(manifestID: fixture.manifest.manifestId))
        #expect(await package.paths() == [
            "/agent/v1/endpoint-update/packages/\(fixture.manifest.manifestId)"
        ])
        #expect(await http.requests().map(\.path) == [
            "/agent/v1/endpoint-update/resolve",
            "/agent/v1/endpoint-update/stages",
        ])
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

        await #expect(throws: EndpointUpdateStagingCompositionError.stagedPackageConflict) {
            try await composition.runOnce()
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

private func compositionFixture() throws -> CompositionFixture {
    let packageData = Data("assessed endpoint update package".utf8)
    var manifest = try endpointUpdateTestVector().manifest
    manifest.packageSizeBytes = UInt64(packageData.count)
    manifest.packageSha256 = DeviceAuthenticationProtocolV1.encodeCanonicalBase64URL(
        Data(SHA256.hash(data: packageData))
    )
    let store = InMemoryEndpointUpdateStore()
    let floorStore = InMemoryEndpointUpdateRollbackFloorStore()
    let issuedAt = manifest.issuedAt
    return CompositionFixture(
        manifest: manifest,
        manifestTransport: try JSONEncoder().encode(manifest),
        packageData: packageData,
        store: store,
        floorStore: floorStore,
        stager: EndpointUpdateStager(
            store: store,
            rollbackFloorStore: floorStore,
            verifier: CompositionSignatureVerifier(),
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

private struct CompositionFixture {
    let manifest: EndpointUpdateManifestV1
    let manifestTransport: Data
    let packageData: Data
    let store: InMemoryEndpointUpdateStore
    let floorStore: InMemoryEndpointUpdateRollbackFloorStore
    let stager: EndpointUpdateStager<
        InMemoryEndpointUpdateStore,
        InMemoryEndpointUpdateRollbackFloorStore,
        CompositionSignatureVerifier
    >
}

private struct CompositionSignatureVerifier: EndpointUpdateSignatureVerifier {
    func verifyManifestTransport(_ data: Data) -> EndpointUpdateManifestV1? {
        try? EndpointUpdateProtocolV1.decodeManifest(data)
    }

    func verifyRollbackDirectiveTransport(_ data: Data) -> RollbackDirectiveV1? {
        try? EndpointUpdateProtocolV1.decodeRollbackDirective(data)
    }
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

private func packageResponse(fixture: CompositionFixture) -> EndpointUpdatePackageResponse {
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
