import BrewMDMProtocol
import CryptoKit
import Darwin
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
        let directory = try PackageTemporaryDirectory()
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
        let downloader = EndpointUpdatePackageDownloader(
            transport: transport,
            temporaryDirectory: directory.path
        )
        let assessor = FileBackedPackageAssessor(expectedData: fixture.packageData)

        let staged = try await downloader.downloadAndStage(
            manifestTransport: fixture.manifestTransport,
            stager: fixture.stager,
            assessor: assessor
        )

        #expect(staged.manifest == fixture.manifest)
        #expect(staged.packageData == fixture.packageData)
        #expect(try fixture.store.read() == staged)
        #expect(await transport.paths() == [
            "/agent/v1/endpoint-update/packages/\(fixture.manifest.manifestId)"
        ])
        let observation = try #require(assessor.observation())
        #expect(observation.wasPrivateRegularFile)
        #expect(observation.data == fixture.packageData)
        #expect(!FileManager.default.fileExists(atPath: observation.path))
        #expect(try directory.contents().isEmpty)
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

    @Test("expiry reached during transfer is rejected before assessment or durable staging")
    func expiryAfterTransferPrecedesAssessment() async throws {
        let fixture = try packageFixture()
        let clock = PackageClock(now: fixture.manifest.issuedAt)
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
            now: { clock.read() }
        )
        let assessor = RecordingPackageAssessor()
        let body = PackageBody(
            chunks: [fixture.packageData],
            onFinish: { clock.set(fixture.manifest.expiresAt) }
        )
        let transport = PackageTestTransport(response: packageResponse(
            manifest: fixture.manifest,
            body: await body.stream()
        ))

        await #expect(throws: EndpointUpdateStagingError.expired) {
            try await EndpointUpdatePackageDownloader(transport: transport).downloadAndStage(
                manifestTransport: fixture.manifestTransport,
                stager: stager,
                assessor: assessor
            )
        }
        #expect(assessor.callCount() == 0)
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
            (PackageBody(chunks: [], error: PackageTestFailure.failed), .transportFailed),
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

    @Test("body failure and cancellation remove the partial direct-to-disk download")
    func removesPartialDownloadOnFailure() async throws {
        let fixture = try packageFixture()
        let failures: [(any Error & Sendable, EndpointUpdatePackageDownloadError)] = [
            (PackageTestFailure.failed, .transportFailed),
            (CancellationError(), .cancelled),
        ]

        for (failure, expected) in failures {
            let directory = try PackageTemporaryDirectory()
            let body = PackageBody(
                chunks: [Data(fixture.packageData.prefix(4))],
                error: failure
            )
            let transport = PackageTestTransport(response: packageResponse(
                manifest: fixture.manifest,
                body: await body.stream()
            ))
            let downloader = EndpointUpdatePackageDownloader(
                transport: transport,
                temporaryDirectory: directory.path
            )

            await #expect(throws: expected) {
                try await downloader.downloadAndStage(
                    manifestTransport: fixture.manifestTransport,
                    stager: fixture.stager,
                    assessor: PackageFixtureAssessor()
                )
            }
            #expect(try directory.contents().isEmpty)
            #expect(try fixture.store.read() == nil)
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
        packageFile: EndpointUpdatePackageFile,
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
        packageFile: EndpointUpdatePackageFile,
        manifest: EndpointUpdateManifestV1
    ) throws -> EndpointUpdatePackageAssessment {
        throw EndpointUpdatePackageAssessmentError.rejected
    }
}

private final class RecordingPackageAssessor: EndpointUpdatePackageAssessing, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0

    func assess(
        packageFile: EndpointUpdatePackageFile,
        manifest: EndpointUpdateManifestV1
    ) throws -> EndpointUpdatePackageAssessment {
        lock.lock()
        calls += 1
        lock.unlock()
        return EndpointUpdatePackageAssessment(
            packageIdentifier: manifest.packageIdentifier,
            developerTeamIdentifier: manifest.developerTeamIdentifier,
            releaseVersion: manifest.releaseVersion
        )
    }

    func callCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }
}

private final class FileBackedPackageAssessor: EndpointUpdatePackageAssessing, @unchecked Sendable {
    struct Observation {
        let path: String
        let data: Data
        let wasPrivateRegularFile: Bool
    }

    private let expectedData: Data
    private let lock = NSLock()
    private var recorded: Observation?

    init(expectedData: Data) {
        self.expectedData = expectedData
    }

    func assess(
        packageFile: EndpointUpdatePackageFile,
        manifest: EndpointUpdateManifestV1
    ) throws -> EndpointUpdatePackageAssessment {
        var status = stat()
        let data = try packageFile.mappedData()
        guard data == expectedData,
              lstat(packageFile.url.path, &status) == 0
        else {
            throw EndpointUpdatePackageAssessmentError.rejected
        }
        let observation = Observation(
            path: packageFile.url.path,
            data: data,
            wasPrivateRegularFile: (status.st_mode & S_IFMT) == S_IFREG
                && (status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRUSR | S_IWUSR
        )
        lock.lock()
        recorded = observation
        lock.unlock()
        return EndpointUpdatePackageAssessment(
            packageIdentifier: manifest.packageIdentifier,
            developerTeamIdentifier: manifest.developerTeamIdentifier,
            releaseVersion: manifest.releaseVersion
        )
    }

    func observation() -> Observation? {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }
}

private final class PackageClock: @unchecked Sendable {
    private let lock = NSLock()
    private var now: UInt64

    init(now: UInt64) {
        self.now = now
    }

    func read() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return now
    }

    func set(_ value: UInt64) {
        lock.lock()
        now = value
        lock.unlock()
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
    private let error: (any Error & Sendable)?
    private let onFinish: @Sendable () -> Void
    private var pulls = 0

    init(
        chunks: [Data],
        error: (any Error & Sendable)? = nil,
        onFinish: @escaping @Sendable () -> Void = {}
    ) {
        self.chunks = chunks
        self.error = error
        self.onFinish = onFinish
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
            onFinish()
            return nil
        }
        return chunks.removeFirst()
    }
}

private enum PackageTestFailure: Error, Sendable {
    case failed
}

private final class PackageTemporaryDirectory {
    let path: String

    init() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("brewmdm-download-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        guard chmod(url.path, S_IRWXU) == 0 else {
            try? FileManager.default.removeItem(at: url)
            throw EndpointUpdatePackageDownloadError.persistence
        }
        path = url.path
    }

    func contents() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: path)
    }

    deinit {
        try? FileManager.default.removeItem(atPath: path)
    }
}

private struct ThrowingPackageTestTransport: EndpointUpdatePackageTransport {
    let error: any Error & Sendable

    func get(path: String) async throws -> EndpointUpdatePackageResponse {
        throw error
    }
}
