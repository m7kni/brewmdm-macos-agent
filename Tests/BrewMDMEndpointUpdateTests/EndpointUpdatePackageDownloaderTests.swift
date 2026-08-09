import BrewMDMProtocol
import CryptoKit
import Foundation
import Testing

@testable import BrewMDMEndpointUpdate

@Suite("endpoint update package downloader")
struct EndpointUpdatePackageDownloaderTests {
    @Test("admission failure does not invoke the package transport")
    func admissionFailureDoesNotFetch() async throws {
        let fixture = try packageFixture()
        let transport = PackageTestTransport(response: packageResponse())
        let downloader = EndpointUpdatePackageDownloader(transport: transport)

        await #expect(throws: EndpointUpdateStagingError.rejected) {
            try await downloader.downloadAndStage(
                manifestTransport: Data("not-a-manifest".utf8),
                stager: fixture.stager,
                assessor: PackageFixtureAssessor()
            )
        }
        #expect(await transport.paths().isEmpty)
        #expect(try fixture.store.read() == nil)
    }

    @Test("rollback-floor rejection does not invoke the package transport")
    func rollbackFloorFailureDoesNotFetch() async throws {
        let fixture = try packageFixture()
        let floorStore = InMemoryEndpointUpdateRollbackFloorStore()
        #expect(try floorStore.advance(to: fixture.manifest.rollbackFloor + 1) == .advanced)
        let store = InMemoryEndpointUpdateStore()
        let stager = EndpointUpdateStager(
            store: store,
            rollbackFloorStore: floorStore,
            verifier: PackageFixtureSignatureVerifier(),
            target: EndpointUpdateTarget(
                packageIdentifier: fixture.manifest.packageIdentifier,
                developerTeamIdentifier: fixture.manifest.developerTeamIdentifier,
                agentVersion: fixture.manifest.compatibility.minimumAgentVersion,
                macOSVersion: fixture.manifest.compatibility.minimumMacOSVersion
            ),
            now: { fixture.manifest.issuedAt }
        )
        let transport = PackageTestTransport(response: packageResponse(
            manifest: fixture.manifest,
            body: await PackageBody(chunks: [fixture.packageData]).stream()
        ))

        await #expect(throws: EndpointUpdateStagingError.rollbackFloor) {
            try await EndpointUpdatePackageDownloader(transport: transport).downloadAndStage(
                manifestTransport: fixture.manifestTransport,
                stager: stager,
                assessor: PackageFixtureAssessor()
            )
        }
        #expect(await transport.paths().isEmpty)
        #expect(try store.read() == nil)
    }

    @Test("rejects every invalid response head before consuming its body")
    func rejectsHeadsBeforeBodyConsumption() async throws {
        let fixture = try packageFixture()
        let heads = [
            EndpointUpdatePackageResponseHead(
                status: 503,
                contentType: "application/octet-stream",
                contentEncoding: nil,
                cacheControl: "no-store",
                contentLength: fixture.manifest.packageSizeBytes,
                redirected: false
            ),
            EndpointUpdatePackageResponseHead(
                status: 200,
                contentType: "application/json",
                contentEncoding: nil,
                cacheControl: "no-store",
                contentLength: fixture.manifest.packageSizeBytes,
                redirected: false
            ),
            EndpointUpdatePackageResponseHead(
                status: 200,
                contentType: "application/octet-stream",
                contentEncoding: "identity",
                cacheControl: "no-store",
                contentLength: fixture.manifest.packageSizeBytes,
                redirected: false
            ),
            EndpointUpdatePackageResponseHead(
                status: 200,
                contentType: "application/octet-stream",
                contentEncoding: nil,
                cacheControl: "no-cache",
                contentLength: fixture.manifest.packageSizeBytes,
                redirected: false
            ),
            EndpointUpdatePackageResponseHead(
                status: 200,
                contentType: "application/octet-stream",
                contentEncoding: nil,
                cacheControl: "no-store",
                contentLength: nil,
                redirected: false
            ),
            EndpointUpdatePackageResponseHead(
                status: 200,
                contentType: "application/octet-stream",
                contentEncoding: nil,
                cacheControl: "no-store",
                contentLength: fixture.manifest.packageSizeBytes + 1,
                redirected: false
            ),
            EndpointUpdatePackageResponseHead(
                status: 200,
                contentType: "application/octet-stream",
                contentEncoding: nil,
                cacheControl: "no-store",
                contentLength: fixture.manifest.packageSizeBytes,
                redirected: true
            ),
        ]

        for head in heads {
            let body = PackageBody(chunks: [fixture.packageData])
            let transport = PackageTestTransport(response: EndpointUpdatePackageResponse(
                head: head,
                body: await body.stream()
            ))
            let downloader = EndpointUpdatePackageDownloader(transport: transport)

            await #expect(throws: EndpointUpdatePackageDownloadError.self) {
                try await downloader.downloadAndStage(
                    manifestTransport: fixture.manifestTransport,
                    stager: fixture.stager,
                    assessor: PackageFixtureAssessor()
                )
            }
            #expect(await body.pullCount() == 0)
            #expect(try fixture.store.read() == nil)
        }
    }

    @Test("streams the exact package and stages it")
    func stagesExactChunkedPackage() async throws {
        let fixture = try packageFixture()
        let midpoint = fixture.packageData.index(
            fixture.packageData.startIndex,
            offsetBy: fixture.packageData.count / 2
        )
        let chunks = [Data(fixture.packageData[..<midpoint]), Data(fixture.packageData[midpoint...])]
        let body = PackageBody(chunks: chunks)
        let transport = PackageTestTransport(response: packageResponse(
            manifest: fixture.manifest,
            body: await body.stream()
        ))
        let downloader = EndpointUpdatePackageDownloader(transport: transport)

        let staged = try await downloader.downloadAndStage(
            manifestTransport: fixture.manifestTransport,
            stager: fixture.stager,
            assessor: PackageFixtureAssessor()
        )

        #expect(staged.manifest == fixture.manifest)
        #expect(staged.packageData == fixture.packageData)
        #expect(try fixture.store.read() == staged)
        #expect(await transport.paths() == [
            "/agent/v1/endpoint-update/packages/\(fixture.manifest.manifestId)"
        ])
    }

    @Test("assessment rejection cannot advance the floor or durably stage the package")
    func assessmentPrecedesDurableStaging() async throws {
        let fixture = try packageFixture()
        let store = InMemoryEndpointUpdateStore()
        let floors = InMemoryEndpointUpdateRollbackFloorStore()
        let stager = EndpointUpdateStager(
            store: store,
            rollbackFloorStore: floors,
            verifier: PackageFixtureSignatureVerifier(),
            target: EndpointUpdateTarget(
                packageIdentifier: fixture.manifest.packageIdentifier,
                developerTeamIdentifier: fixture.manifest.developerTeamIdentifier,
                agentVersion: fixture.manifest.compatibility.minimumAgentVersion,
                macOSVersion: fixture.manifest.compatibility.minimumMacOSVersion
            ),
            now: { fixture.manifest.issuedAt }
        )
        let transport = PackageTestTransport(response: packageResponse(
            manifest: fixture.manifest,
            body: await PackageBody(chunks: [fixture.packageData]).stream()
        ))

        await #expect(throws: EndpointUpdatePackageAssessmentError.rejected) {
            try await EndpointUpdatePackageDownloader(transport: transport).downloadAndStage(
                manifestTransport: fixture.manifestTransport,
                stager: stager,
                assessor: RejectingPackageAssessor()
            )
        }
        #expect(try store.read() == nil)
        #expect(try floors.current() == nil)
    }

    @Test("overflow, short, hash, and body transport failures do not stage")
    func rejectsInvalidBodiesWithoutStaging() async throws {
        let fixture = try packageFixture()
        var wrongHash = fixture.packageData
        wrongHash[wrongHash.startIndex] ^= 0xFF
        let cases: [(PackageBody, EndpointUpdatePackageDownloadError)] = [
            (PackageBody(chunks: [fixture.packageData, Data([0x01])]), .rejected),
            (PackageBody(chunks: [Data(fixture.packageData.dropLast())]), .rejected),
            (PackageBody(chunks: [wrongHash]), .rejected),
            (PackageBody(chunks: [], error: .failed), .transportFailed),
        ]

        for (body, expectedError) in cases {
            let store = InMemoryEndpointUpdateStore()
            let stager = makePackageStager(manifest: fixture.manifest, store: store)
            let transport = PackageTestTransport(response: packageResponse(
                manifest: fixture.manifest,
                body: await body.stream()
            ))
            let downloader = EndpointUpdatePackageDownloader(transport: transport)

            await #expect(throws: expectedError) {
                try await downloader.downloadAndStage(
                    manifestTransport: fixture.manifestTransport,
                    stager: stager,
                    assessor: PackageFixtureAssessor()
                )
            }
            #expect(try store.read() == nil)
        }
    }

    @Test("transport failures and cancellation are closed")
    func closesTransportFailuresAndCancellation() async throws {
        let fixture = try packageFixture()
        let failed = EndpointUpdatePackageDownloader(
            transport: ThrowingPackageTestTransport(error: PackageTestFailure.failed)
        )
        let cancelled = EndpointUpdatePackageDownloader(
            transport: ThrowingPackageTestTransport(error: CancellationError())
        )

        await #expect(throws: EndpointUpdatePackageDownloadError.transportFailed) {
            try await failed.downloadAndStage(
                manifestTransport: fixture.manifestTransport,
                stager: fixture.stager,
                assessor: PackageFixtureAssessor()
            )
        }
        await #expect(throws: EndpointUpdatePackageDownloadError.cancelled) {
            try await cancelled.downloadAndStage(
                manifestTransport: fixture.manifestTransport,
                stager: fixture.stager,
                assessor: PackageFixtureAssessor()
            )
        }
        #expect(try fixture.store.read() == nil)
    }

    @Test("authentication rejection remains visible to the session owner")
    func preservesAuthenticationRejection() async throws {
        let fixture = try packageFixture()
        let downloader = EndpointUpdatePackageDownloader(
            transport: ThrowingPackageTestTransport(
                error: EndpointUpdateAuthenticationError.unauthorized
            )
        )

        await #expect(throws: EndpointUpdateAuthenticationError.unauthorized) {
            try await downloader.downloadAndStage(
                manifestTransport: fixture.manifestTransport,
                stager: fixture.stager,
                assessor: PackageFixtureAssessor()
            )
        }
        #expect(try fixture.store.read() == nil)
    }
}

private func packageResponse(
    manifest: EndpointUpdateManifestV1? = nil,
    body: AsyncThrowingStream<Data, Error> = AsyncThrowingStream { continuation in
        continuation.finish()
    }
) -> EndpointUpdatePackageResponse {
    EndpointUpdatePackageResponse(
        head: EndpointUpdatePackageResponseHead(
            status: 200,
            contentType: "application/octet-stream",
            contentEncoding: nil,
            cacheControl: "no-store",
            contentLength: manifest?.packageSizeBytes,
            redirected: false
        ),
        body: body
    )
}

private func packageFixture() throws -> PackageFixture {
    let packageData = Data("endpoint-update-package".utf8)
    var manifest = try endpointUpdateTestVector().manifest
    manifest.packageSizeBytes = UInt64(packageData.count)
    manifest.packageSha256 = DeviceAuthenticationProtocolV1.encodeCanonicalBase64URL(
        Data(SHA256.hash(data: packageData))
    )
    let store = InMemoryEndpointUpdateStore()
    return PackageFixture(
        manifest: manifest,
        manifestTransport: try JSONEncoder().encode(manifest),
        packageData: packageData,
        store: store,
        stager: makePackageStager(manifest: manifest, store: store)
    )
}

private func makePackageStager(
    manifest: EndpointUpdateManifestV1,
    store: InMemoryEndpointUpdateStore
) -> EndpointUpdateStager<
    InMemoryEndpointUpdateStore,
    InMemoryEndpointUpdateRollbackFloorStore,
    PackageFixtureSignatureVerifier
> {
    EndpointUpdateStager(
        store: store,
        rollbackFloorStore: InMemoryEndpointUpdateRollbackFloorStore(),
        verifier: PackageFixtureSignatureVerifier(),
        target: EndpointUpdateTarget(
            packageIdentifier: manifest.packageIdentifier,
            developerTeamIdentifier: manifest.developerTeamIdentifier,
            agentVersion: manifest.compatibility.minimumAgentVersion,
            macOSVersion: manifest.compatibility.minimumMacOSVersion
        ),
        now: { manifest.issuedAt }
    )
}

private struct PackageFixture {
    let manifest: EndpointUpdateManifestV1
    let manifestTransport: Data
    let packageData: Data
    let store: InMemoryEndpointUpdateStore
    let stager: EndpointUpdateStager<
        InMemoryEndpointUpdateStore,
        InMemoryEndpointUpdateRollbackFloorStore,
        PackageFixtureSignatureVerifier
    >
}

private struct PackageFixtureSignatureVerifier: EndpointUpdateSignatureVerifier {
    func verifyManifestTransport(_ data: Data) -> EndpointUpdateManifestV1? {
        try? EndpointUpdateProtocolV1.decodeManifest(data)
    }

    func verifyRollbackDirectiveTransport(_ data: Data) -> RollbackDirectiveV1? {
        try? EndpointUpdateProtocolV1.decodeRollbackDirective(data)
    }
}

private struct PackageFixtureAssessor: EndpointUpdatePackageAssessing {
    func assess(
        packageData: Data,
        manifest: EndpointUpdateManifestV1
    ) throws -> EndpointUpdatePackageAssessment {
        EndpointUpdatePackageAssessment(
            packageIdentifier: manifest.packageIdentifier,
            developerTeamIdentifier: manifest.developerTeamIdentifier,
            releaseVersion: manifest.releaseVersion
        )
    }
}

private struct RejectingPackageAssessor: EndpointUpdatePackageAssessing {
    func assess(
        packageData: Data,
        manifest: EndpointUpdateManifestV1
    ) throws -> EndpointUpdatePackageAssessment {
        throw EndpointUpdatePackageAssessmentError.rejected
    }
}

private actor PackageTestTransport: EndpointUpdatePackageTransport {
    private let response: EndpointUpdatePackageResponse
    private var requestedPaths: [String] = []

    init(response: EndpointUpdatePackageResponse) {
        self.response = response
    }

    func get(path: String) async throws -> EndpointUpdatePackageResponse {
        requestedPaths.append(path)
        return response
    }

    func paths() -> [String] {
        requestedPaths
    }
}

private actor PackageBody {
    private var chunks: [Data]
    private let error: PackageTestFailure?
    private var pulls = 0

    init(chunks: [Data], error: PackageTestFailure? = nil) {
        self.chunks = chunks
        self.error = error
    }

    func stream() -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream(unfolding: { [self] in
            try await next()
        })
    }

    func pullCount() -> Int {
        pulls
    }

    private func next() throws -> Data? {
        pulls += 1
        if chunks.isEmpty {
            if let error {
                throw error
            }
            return nil
        }
        return chunks.removeFirst()
    }
}

private enum PackageTestFailure: Error, Sendable {
    case failed
}

private struct ThrowingPackageTestTransport: EndpointUpdatePackageTransport {
    let error: any Error & Sendable

    func get(path: String) async throws -> EndpointUpdatePackageResponse {
        throw error
    }
}
