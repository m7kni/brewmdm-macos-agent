import BrewMDMDeviceIdentity
import BrewMDMInventoryCollector
import BrewMDMProtocol
import Foundation
import Testing

@testable import BrewMDMReportingTransport

@Suite("App observation bounded concurrent uploads")
struct AppObservationConcurrencyTests {
    private static let originString = "https://reporting-device.example.test"
    private static let issuedAt: UInt64 = 1_797_140_000
    private static let sampledAt: UInt64 = 1_797_140_120
    private static let uploadDelay: Duration = .milliseconds(35)

    @Test("multi-scope reportOnce runs bounded concurrent uploads faster than serial and preserves summary counts")
    func multiScopeReportOnceUploadsConcurrently() async throws {
        let uploadableCount = 24
        var scopeObjects: [String] = []
        var expectedRetained: Set<String> = []
        var statusOverrides: [String: Int] = [:]

        for index in 1 ... uploadableCount {
            let scopeID = Self.uuid(prefix: "10000000", index: index)
            let itemID = Self.uuid(prefix: "20000000", index: index)
            expectedRetained.insert(scopeID)
            if index <= 2 {
                statusOverrides[scopeID] = 409
                expectedRetained.remove(scopeID)
            } else if index <= 4 {
                statusOverrides[scopeID] = 422
            }
            if index.isMultiple(of: 2) {
                scopeObjects.append("""
                {"scopeId":"\(scopeID)","itemId":"\(itemID)","kind":"patcher-progress",\
                "bundleIdentifier":"example.invalid.app\(index)","targetVersion":"2.3.0",\
                "expectedPatcherRelease":"4.0.0-301","patcherLabel":"label-\(index)","issuedAt":\(Self.issuedAt)}
                """)
            } else {
                scopeObjects.append("""
                {"scopeId":"\(scopeID)","itemId":"\(itemID)","kind":"pending-app",\
                "bundleIdentifier":"example.invalid.app\(index)","targetVersion":"1.2.0",\
                "issuedAt":\(Self.issuedAt)}
                """)
            }
        }
        for skewIndex in 1 ... 2 {
            let scopeID = Self.uuid(prefix: "10000001", index: skewIndex)
            let itemID = Self.uuid(prefix: "20000001", index: skewIndex)
            expectedRetained.insert(scopeID)
            scopeObjects.append("""
            {"scopeId":"\(scopeID)","itemId":"\(itemID)","kind":"pending-app",\
            "bundleIdentifier":"example.invalid.skew\(skewIndex)","targetVersion":"1.0.0",\
            "issuedAt":\(Self.sampledAt + 60)}
            """)
        }

        let scopeBody = Data(
            #"{"protocolVersion":1,"scopes":[\#(scopeObjects.joined(separator: ","))],"nextAfter":null}"#.utf8
        )
        let transport = DelayedAppReportingTransport(
            uploadDelay: Self.uploadDelay,
            scopePages: [Self.jsonResponse(scopeBody)],
            statusByScopeID: statusOverrides
        )
        let client = AppObservationReportClient(
            currentGeneration: { Self.generation(version: 1) },
            sessionAcquirer: ConcurrencySessionAcquirer(credentials: [try Self.makeCredential(seed: 1)]),
            transport: transport,
            pendingAppObserver: ConcurrencyPendingObserver(),
            patcherProgressObserver: ConcurrencyPatcherObserver(),
            signatureReader: ConcurrencySignatureReader(),
            now: { Self.sampledAt }
        )

        let clock = ContinuousClock()
        let startedAt = clock.now
        let summary = try await client.reportOnce()
        let elapsed = startedAt.duration(to: clock.now)

        #expect(summary == AppObservationReportPassSummary(
            disposition: .completed,
            scopesFetched: uploadableCount + 2,
            receiptsSubmitted: 20,
            scopesWithdrawn: 2,
            scopesSkippedClockSkew: 2,
            receiptsRejected: 2
        ))
        #expect(await client.retainedScopeIdentifiers() == expectedRetained)

        let stats = await transport.snapshot()
        #expect(stats.totalUploads == uploadableCount)
        #expect(
            stats.peakInFlight > 1,
            "expected concurrent receipt uploads, got peakInFlight=\(stats.peakInFlight), elapsed=\(elapsed)"
        )
        #expect(
            stats.peakInFlight <= 12,
            "expected bounded upload concurrency, got peakInFlight=\(stats.peakInFlight)"
        )
        #expect(
            elapsed < .milliseconds(420),
            "expected pass faster than serial floor (>= 840ms), got elapsed=\(elapsed)"
        )
    }

    @Test("multi-scope reportDefinitionFilesOnce runs bounded concurrent uploads faster than serial")
    func multiScopeDefinitionFilesUploadConcurrently() async throws {
        let uploadableCount = 24
        var scopeObjects: [String] = []
        var statusOverrides: [String: Int] = [:]

        for index in 1 ... uploadableCount {
            let scopeID = Self.uuid(prefix: "30000000", index: index)
            let itemID = Self.uuid(prefix: "40000000", index: index)
            let attemptID = Self.uuid(prefix: "50000000", index: index)
            if index <= 2 {
                statusOverrides[scopeID] = 409
            } else if index <= 4 {
                statusOverrides[scopeID] = 422
            }
            scopeObjects.append("""
            {"scopeId":"\(scopeID)","itemId":"\(itemID)","attemptId":"\(attemptID)",\
            "kind":"definition-files","root":"\(DefinitionFileLocations.root)",\
            "paths":["Installomator.sh"],"issuedAt":\(Self.issuedAt)}
            """)
        }
        // Refused path, clock skew, and unreadable reading should not consume upload slots.
        scopeObjects.append("""
        {"scopeId":"\(Self.uuid(prefix: "30000001", index: 1))",\
        "itemId":"\(Self.uuid(prefix: "40000001", index: 1))",\
        "attemptId":"\(Self.uuid(prefix: "50000001", index: 1))",\
        "kind":"definition-files","root":"/private/etc/",\
        "paths":["Installomator.sh"],"issuedAt":\(Self.issuedAt)}
        """)
        scopeObjects.append("""
        {"scopeId":"\(Self.uuid(prefix: "30000001", index: 2))",\
        "itemId":"\(Self.uuid(prefix: "40000001", index: 2))",\
        "attemptId":"\(Self.uuid(prefix: "50000001", index: 2))",\
        "kind":"definition-files","root":"\(DefinitionFileLocations.root)",\
        "paths":["Installomator.sh"],"issuedAt":\(Self.sampledAt)}
        """)
        scopeObjects.append("""
        {"scopeId":"\(Self.uuid(prefix: "30000001", index: 3))",\
        "itemId":"\(Self.uuid(prefix: "40000001", index: 3))",\
        "attemptId":"\(Self.uuid(prefix: "50000001", index: 3))",\
        "kind":"definition-files","root":"\(DefinitionFileLocations.root)",\
        "paths":["LabelVersionHelper.zsh"],"issuedAt":\(Self.issuedAt)}
        """)

        let scopeBody = Data("""
        {"schemaId":"urn:brewmdm:protocol:definition-file-scope-page:v1","protocolVersion":1,\
        "scopes":[\(scopeObjects.joined(separator: ","))],"nextAfter":null}
        """.utf8)
        let transport = DelayedAppReportingTransport(
            uploadDelay: Self.uploadDelay,
            definitionPages: [Self.jsonResponse(scopeBody)],
            statusByScopeID: statusOverrides
        )
        let digest = String(repeating: "a", count: 64)
        let client = AppObservationReportClient(
            currentGeneration: { Self.generation(version: 1) },
            sessionAcquirer: ConcurrencySessionAcquirer(credentials: [try Self.makeCredential(seed: 2)]),
            transport: transport,
            definitionFileReader: ConcurrencyDefinitionFileReader { paths in
                paths == ["LabelVersionHelper.zsh"]
                    ? nil
                    : paths.map { ObservedDefinitionFile(path: $0, size: 3, sha256: digest) }
            },
            now: { Self.sampledAt }
        )

        let clock = ContinuousClock()
        let startedAt = clock.now
        let summary = try await client.reportDefinitionFilesOnce()
        let elapsed = startedAt.duration(to: clock.now)

        var expected = DefinitionFileReportSummary(disposition: .completed)
        expected.scopesFetched = uploadableCount + 3
        expected.receiptsSubmitted = 20
        expected.scopesWithdrawn = 2
        expected.receiptsRejected = 2
        expected.scopesRefused = 1
        expected.scopesSkippedClockSkew = 1
        expected.readingsFailed = 1
        #expect(summary == expected)

        let stats = await transport.snapshot()
        #expect(stats.totalUploads == uploadableCount)
        #expect(
            stats.peakInFlight > 1,
            "expected concurrent definition uploads, got peakInFlight=\(stats.peakInFlight), elapsed=\(elapsed)"
        )
        #expect(
            stats.peakInFlight <= 12,
            "expected bounded definition upload concurrency, got peakInFlight=\(stats.peakInFlight)"
        )
        #expect(
            elapsed < .milliseconds(420),
            "expected definition pass faster than serial floor (>= 840ms), got elapsed=\(elapsed)"
        )
    }

    private static func uuid(prefix: String, index: Int) -> String {
        "\(prefix)-0000-4000-8000-\(String(format: "%012x", index))"
    }

    private static func generation(version: UInt64) -> AppReportingEnrolmentGeneration {
        AppReportingEnrolmentGeneration(
            origin: originString,
            instanceID: "30000000-0000-4000-8000-000000000001",
            deviceID: "40000000-0000-4000-8000-000000000001",
            keyID: "50000000-0000-4000-8000-000000000001",
            deviceAuthorityVersion: version,
            expectedPolicyKeyEpoch: 1
        )
    }

    private static func jsonResponse(_ body: Data) -> AgentHTTPResponse {
        AgentHTTPResponse(
            statusCode: 200,
            retryAfter: nil,
            body: body,
            contentType: "application/json",
            contentEncoding: nil,
            cacheControl: "no-store"
        )
    }

    private static func makeCredential(seed: UInt8) throws -> DeviceSessionCredential {
        try DeviceSessionCredential(bytes: Data((0 ..< 32).map { index in seed &+ UInt8(index) }))
    }
}

private actor ConcurrencySessionAcquirer: DeviceSessionAcquiring {
    private var credentials: [DeviceSessionCredential]
    private var invalidations = 0

    init(credentials: [DeviceSessionCredential]) {
        self.credentials = credentials
    }

    func acquireSession() throws -> DeviceSessionCredential {
        guard let first = credentials.first else {
            throw DeviceSessionAcquisitionError.terminal
        }
        return first
    }

    func invalidateSession(rejectedCredential _: DeviceSessionCredential) async {
        invalidations += 1
        if credentials.count > 1 {
            credentials.removeFirst()
        }
    }

    func invalidatedCount() -> Int {
        invalidations
    }
}

private struct ConcurrencyPendingObserver: PendingAppRunningStateObserving {
    func observeRunningState(bundleIdentifier _: String, sampledAt: UInt64) -> PendingAppEvidenceV1 {
        PendingAppEvidenceV1(result: .observed, observedAt: sampledAt, runningState: .running)
    }
}

private struct ConcurrencyPatcherObserver: AppAutoPatchProgressObserving {
    func observeProgress(target _: PatcherProgressScopeTarget, sampledAt: UInt64) -> PatcherProgressEvidenceV1 {
        PatcherProgressEvidenceV1(result: .observed, observedAt: sampledAt - 10, stage: .attempted)
    }
}

private struct ConcurrencySignatureReader: InstalledAppSignatureReading {
    func installedSignatures(bundleIdentifiers: Set<String>) -> [String: InstalledSignatureV2] {
        Dictionary(uniqueKeysWithValues: bundleIdentifiers.map {
            ($0, InstalledSignatureV2(result: .signed, teamIdentifier: "ABCDE12345"))
        })
    }
}

private struct ConcurrencyDefinitionFileReader: DefinitionFileReading {
    let handler: @Sendable ([String]) -> [ObservedDefinitionFile]?

    func read(paths: [String], maximumBytes _: UInt64) -> [ObservedDefinitionFile]? {
        handler(paths)
    }
}

private actor DelayedAppReportingTransport: AgentHTTPTransport {
    struct Snapshot: Sendable {
        let totalUploads: Int
        let peakInFlight: Int
        let pendingBodies: [Data]
        let patcherBodies: [Data]
        let definitionBodies: [Data]
    }

    private let uploadDelay: Duration
    private var scopePages: [AgentHTTPResponse]
    private var definitionPages: [AgentHTTPResponse]
    private let statusByScopeID: [String: Int]
    private var inFlight = 0
    private var peakInFlight = 0
    private var totalUploads = 0
    private var pendingBodies: [Data] = []
    private var patcherBodies: [Data] = []
    private var definitionBodies: [Data] = []

    init(
        uploadDelay: Duration,
        scopePages: [AgentHTTPResponse] = [],
        definitionPages: [AgentHTTPResponse] = [],
        statusByScopeID: [String: Int] = [:]
    ) {
        self.uploadDelay = uploadDelay
        self.scopePages = scopePages
        self.definitionPages = definitionPages
        self.statusByScopeID = statusByScopeID
    }

    func snapshot() -> Snapshot {
        Snapshot(
            totalUploads: totalUploads,
            peakInFlight: peakInFlight,
            pendingBodies: pendingBodies,
            patcherBodies: patcherBodies,
            definitionBodies: definitionBodies
        )
    }

    func challenge(body _: Data) async throws -> AgentHTTPResponse {
        throw AgentHTTPTransportError.invalidRequest
    }

    func session(body _: Data, idempotencyKey _: String) async throws -> AgentHTTPResponse {
        throw AgentHTTPTransportError.invalidRequest
    }

    func inventory(body _: Data, credential _: DeviceSessionCredential) async throws -> AgentHTTPResponse {
        throw AgentHTTPTransportError.invalidRequest
    }

    func appReportingScope(after _: String?, credential _: DeviceSessionCredential) async throws -> AgentHTTPResponse {
        guard !scopePages.isEmpty else { throw AgentHTTPTransportError.transportFailed }
        return scopePages.removeFirst()
    }

    func definitionFileScope(
        after _: String?,
        credential _: DeviceSessionCredential
    ) async throws -> AgentHTTPResponse {
        guard !definitionPages.isEmpty else { throw AgentHTTPTransportError.transportFailed }
        return definitionPages.removeFirst()
    }

    func pendingAppObservationReceipt(
        body: Data,
        credential _: DeviceSessionCredential
    ) async throws -> AgentHTTPResponse {
        pendingBodies.append(body)
        return try await handleUpload(body: body)
    }

    func patcherProgressObservationReceipt(
        body: Data,
        credential _: DeviceSessionCredential
    ) async throws -> AgentHTTPResponse {
        patcherBodies.append(body)
        return try await handleUpload(body: body)
    }

    func definitionFileReceipt(
        body: Data,
        credential _: DeviceSessionCredential
    ) async throws -> AgentHTTPResponse {
        definitionBodies.append(body)
        return try await handleUpload(body: body)
    }

    private func handleUpload(body: Data) async throws -> AgentHTTPResponse {
        totalUploads += 1
        inFlight += 1
        peakInFlight = max(peakInFlight, inFlight)
        defer { inFlight -= 1 }
        if uploadDelay > .zero {
            try await Task.sleep(for: uploadDelay)
        }
        let scopeID = ((try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["scopeId"] as? String) ?? ""
        let status = statusByScopeID[scopeID] ?? 204
        return AgentHTTPResponse(
            statusCode: status,
            retryAfter: nil,
            body: Data(),
            contentType: nil,
            contentEncoding: nil,
            cacheControl: status == 204 ? "no-store" : nil
        )
    }
}
