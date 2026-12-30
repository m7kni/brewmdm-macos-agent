import BrewMDMDeviceIdentity
import BrewMDMInventoryCollector
import BrewMDMProtocol
import Foundation
import Synchronization
import Testing

@testable import BrewMDMReportingTransport

@Suite("App observation reporting transport and producer", .serialized)
struct AppObservationReportClientTests {
    private static let originString = "https://reporting-device.example.test"
    private static let scopePath = "/agent/v1/app-reporting/scope"
    private static let pendingPath = "/agent/v1/app-reporting/pending-app"
    private static let patcherPath = "/agent/v1/app-reporting/patcher-progress"
    private static let pendingScopeID = "10000000-0000-4000-8000-000000000001"
    private static let patcherScopeID = "10000000-0000-4000-8000-000000000002"
    private static let itemOneID = "20000000-0000-4000-8000-000000000001"
    private static let itemTwoID = "20000000-0000-4000-8000-000000000002"
    private static let issuedAt: UInt64 = 1_797_140_000
    private static let sampledAt: UInt64 = 1_797_140_120
    private static let signed = InstalledSignatureV2(result: .signed, teamIdentifier: "ABCDE12345")

    @Test("active paginated scope fetches through nextAfter and uploads strict receipts over URLSession")
    func activePaginatedScopeUploadsStrictReceipts() async throws {
        AppReportingStubURLProtocol.reset()
        defer { AppReportingStubURLProtocol.reset() }

        let pageOneBody = Data("""
        {"protocolVersion":1,"scopes":[],"nextAfter":"\(Self.itemOneID)"}
        """.utf8)
        let pageTwoBody = Self.dualScopePageData(
            pendingBundle: "example.invalid.NativeApp",
            patcherBundle: "example.invalid.PatchedApp",
            patcherLabel: "patched-app"
        )
        let datedPage = Self.datedNativeScopePageData()
        AppReportingStubURLProtocol.enqueue([
            .json(path: Self.scopePath, query: nil, body: pageOneBody),
            .json(path: Self.scopePath, query: "after=\(Self.itemOneID)", body: pageTwoBody),
            .noContent(path: Self.pendingPath, allowOutOfOrder: true),
            .noContent(path: Self.patcherPath, allowOutOfOrder: true),
            .json(path: Self.scopePath, query: nil, body: datedPage),
            .noContent(path: Self.pendingPath),
        ])

        let transport = try URLSessionAgentHTTPTransport(
            baseOrigin: #require(URL(string: Self.originString)),
            protocolClasses: [AppReportingStubURLProtocol.self]
        )
        let observedPatcherAt = Self.issuedAt + 90
        let client = AppObservationReportClient(
            currentGeneration: { Self.generation(version: 1) },
            sessionAcquirer: FixtureSessionAcquirer(credentials: [try makeCredential(seed: 0)]),
            transport: transport,
            pendingAppObserver: FixturePendingObserver { _, sampled in
                PendingAppEvidenceV1(result: .observed, observedAt: sampled, runningState: .running)
            },
            patcherProgressObserver: FixturePatcherObserver { _, _ in
                PatcherProgressEvidenceV1(result: .observed, observedAt: observedPatcherAt, stage: .deferred)
            },
            signatureReader: FixtureSignatureReader(signature: Self.signed), now: { Self.sampledAt }
        )

        let summary = try await client.reportOnce()
        #expect(summary == AppObservationReportPassSummary(
            disposition: .completed,
            scopesFetched: 2,
            receiptsSubmitted: 2
        ))
        #expect(await client.retainedScopeIdentifiers() == [Self.pendingScopeID, Self.patcherScopeID])

        let requests = AppReportingStubURLProtocol.capturedRequests()
        try #require(requests.count == 4)
        verifyScopeRequest(requests[0], expectedQuery: nil)
        verifyScopeRequest(requests[1], expectedQuery: "after=\(Self.itemOneID)")
        let pendingRequest = try #require(requests[2 ..< 4].first { $0.path == Self.pendingPath })
        let patcherRequest = try #require(requests[2 ..< 4].first { $0.path == Self.patcherPath })
        try verifyPendingPost(pendingRequest, expectedBundle: "example.invalid.NativeApp")
        try verifyPatcherPost(
            patcherRequest, expectedBundle: "example.invalid.PatchedApp", observedAt: observedPatcherAt, stage: .deferred
        )

        let datedSummary = try await client.reportOnce()
        #expect(datedSummary == AppObservationReportPassSummary(disposition: .completed, scopesFetched: 1, receiptsSubmitted: 1))
        #expect(await client.retainedGeneration() == Self.generation(version: 1))
        #expect(await client.retainedScopeIdentifiers() == [Self.pendingScopeID])
        let oldPage = try AppReportingScopeDecoder.decodePage(Self.pendingScopePageData(scopeID: Self.pendingScopeID))
        #expect(try AppReportingScopeDecoder.decodePage(datedPage) == oldPage)
        let source = try #require(String(bytes: datedPage, encoding: .utf8))
        let escaped = source.replacing("issuedAt", with: #"\u0069ssuedAt"#)
        #expect(try AppReportingScopeDecoder.decodePage(Data(escaped.utf8)) == oldPage)
        let datedRequests = Array(AppReportingStubURLProtocol.capturedRequests().dropFirst(requests.count))
        try #require(datedRequests.count == 2)
        verifyScopeRequest(datedRequests[0], expectedQuery: nil)
        try verifyPendingPost(datedRequests[1], expectedBundle: "example.invalid.NativeApp")
        #expect(pendingRequest.authorization == requests[0].authorization)
        #expect(datedRequests[1].authorization == pendingRequest.authorization)
        #expect(datedRequests[1].body == pendingRequest.body)
    }

    @Test("empty and withdrawn scopes perform no uploads and clear retained scope state")
    func emptyAndWithdrawnScopesClearStateAndSkipUpload() async throws {
        let transport = FixtureAppReportingTransport()
        let singleScopePage = Self.pendingScopePageData(scopeID: Self.pendingScopeID)
        let emptyScopePage = Data(#"{"protocolVersion":1,"scopes":[],"nextAfter":null}"#.utf8)
        await transport.setScopeResponses([
            Self.jsonResponse(singleScopePage),
            Self.jsonResponse(emptyScopePage),
            Self.jsonResponse(singleScopePage),
        ])
        await transport.setPendingResponses([
            Self.noContentResponse(),
            AgentHTTPResponse(statusCode: 409, retryAfter: nil, body: Data(#"{"error":"conflict"}"#.utf8)),
        ])

        let client = AppObservationReportClient(
            currentGeneration: { Self.generation(version: 1) },
            sessionAcquirer: FixtureSessionAcquirer(credentials: [try makeCredential(seed: 1)]),
            transport: transport,
            pendingAppObserver: FixturePendingObserver { _, sampled in
                PendingAppEvidenceV1(result: .observed, observedAt: sampled, runningState: .notRunning)
            },
            patcherProgressObserver: FixturePatcherObserver { _, _ in
                PatcherProgressEvidenceV1(result: .unknown)
            },
            now: { Self.sampledAt }
        )

        let first = try await client.reportOnce()
        #expect(first.receiptsSubmitted == 1)
        #expect(await client.retainedScopeIdentifiers() == [Self.pendingScopeID])

        let second = try await client.reportOnce()
        #expect(second == AppObservationReportPassSummary(disposition: .completed, scopesFetched: 0))
        #expect(await client.retainedScopeIdentifiers().isEmpty)
        #expect(await transport.pendingPosts().count == 1)

        let third = try await client.reportOnce()
        #expect(third == AppObservationReportPassSummary(
            disposition: .completed,
            scopesFetched: 1,
            receiptsSubmitted: 0,
            scopesWithdrawn: 1
        ))
        #expect(await client.retainedScopeIdentifiers().isEmpty)
        #expect(await transport.pendingPosts().count == 2)
    }

    @Test("enrolment generation changes stop uploads and clear retained state cleanly")
    func enrolmentGenerationChangeStopsAndClearsCleanly() async throws {
        let transport = FixtureAppReportingTransport()
        let generationCell = GenerationBox(Self.generation(version: 1))
        await transport.setScopeResponses([
            Self.jsonResponse(Self.pendingScopePageData(scopeID: Self.pendingScopeID)),
            Self.jsonResponse(Self.pendingScopePageData(scopeID: Self.patcherScopeID)),
            Self.jsonResponse(Self.pendingScopePageData(scopeID: Self.pendingScopeID)),
        ])
        await transport.setPendingResponses([Self.noContentResponse(), Self.noContentResponse()])

        let client = AppObservationReportClient(
            currentGeneration: { generationCell.current() },
            sessionAcquirer: FixtureSessionAcquirer(credentials: [try makeCredential(seed: 2)]),
            transport: transport,
            pendingAppObserver: FixturePendingObserver { _, sampled in
                PendingAppEvidenceV1(result: .observed, observedAt: sampled, runningState: .running)
            },
            patcherProgressObserver: FixturePatcherObserver { _, _ in
                PatcherProgressEvidenceV1(result: .unknown)
            },
            now: { Self.sampledAt }
        )

        _ = try await client.reportOnce()
        #expect(await client.retainedGeneration() == Self.generation(version: 1))
        #expect(await client.retainedScopeIdentifiers() == [Self.pendingScopeID])

        generationCell.set(Self.generation(version: 2))
        let rotated = try await client.reportOnce()
        #expect(rotated.receiptsSubmitted == 1)
        #expect(await client.retainedGeneration() == Self.generation(version: 2))
        #expect(await client.retainedScopeIdentifiers() == [Self.patcherScopeID])

        // Mid-pass generation change after scope fetch aborts with zero POST uploads.
        let postsBeforeMidPassChange = await transport.pendingPosts().count
        let midPassGeneration = SequencedGenerationBox([
            Self.generation(version: 2),
            Self.generation(version: 2),
            Self.generation(version: 2),
            Self.generation(version: 3),
        ])
        let midPassClient = AppObservationReportClient(
            currentGeneration: { midPassGeneration.next() },
            sessionAcquirer: FixtureSessionAcquirer(credentials: [try makeCredential(seed: 3)]),
            transport: transport,
            pendingAppObserver: FixturePendingObserver { _, sampled in
                PendingAppEvidenceV1(result: .observed, observedAt: sampled, runningState: .running)
            },
            patcherProgressObserver: FixturePatcherObserver { _, _ in
                PatcherProgressEvidenceV1(result: .unknown)
            },
            now: { Self.sampledAt }
        )
        let aborted = try await midPassClient.reportOnce()
        #expect(aborted.disposition == .generationChanged)
        #expect(aborted.receiptsSubmitted == 0)
        #expect(await midPassClient.retainedGeneration() == nil)
        #expect(await midPassClient.retainedScopeIdentifiers().isEmpty)
        #expect(await transport.pendingPosts().count == postsBeforeMidPassChange)

        // Generation change right before POST inside submitReceipts also aborts with zero uploads.
        await transport.setScopeResponses([
            Self.jsonResponse(Self.pendingScopePageData(scopeID: Self.pendingScopeID)),
        ])
        let prePostGeneration = SequencedGenerationBox([
            Self.generation(version: 2),
            Self.generation(version: 2),
            Self.generation(version: 2),
            Self.generation(version: 2),
            Self.generation(version: 4),
        ])
        let prePostClient = AppObservationReportClient(
            currentGeneration: { prePostGeneration.next() },
            sessionAcquirer: FixtureSessionAcquirer(credentials: [try makeCredential(seed: 3)]),
            transport: transport,
            pendingAppObserver: FixturePendingObserver { _, sampled in
                PendingAppEvidenceV1(result: .observed, observedAt: sampled, runningState: .running)
            },
            patcherProgressObserver: FixturePatcherObserver { _, _ in
                PatcherProgressEvidenceV1(result: .unknown)
            },
            now: { Self.sampledAt }
        )
        let abortedPrePost = try await prePostClient.reportOnce()
        #expect(abortedPrePost.disposition == .generationChanged)
        #expect(abortedPrePost.receiptsSubmitted == 0)
        #expect(await transport.pendingPosts().count == postsBeforeMidPassChange)

        // Withdrawn local enrolment stops immediately with zero HTTP calls.
        let scopeCallsBeforeUnenrolled = await transport.scopeRequests().count
        generationCell.set(nil)
        let unenrolled = try await client.reportOnce()
        #expect(unenrolled.disposition == .notEnrolled)
        #expect(await client.retainedGeneration() == nil)
        #expect(await client.retainedScopeIdentifiers().isEmpty)
        #expect(await transport.scopeRequests().count == scopeCallsBeforeUnenrolled)
    }

    @Test("401 upload retry refreshes session once and preserves receipt timestamps verbatim")
    func unauthorizedUploadRetriesWithIdenticalReceiptBytes() async throws {
        let transport = FixtureAppReportingTransport()
        await transport.setScopeResponses([
            Self.jsonResponse(Self.pendingScopePageData(scopeID: Self.pendingScopeID)),
        ])
        await transport.setPendingResponses([
            AgentHTTPResponse(statusCode: 401, retryAfter: nil, body: Data()),
            Self.noContentResponse(),
        ])

        let session = FixtureSessionAcquirer(credentials: [
            try makeCredential(seed: 10),
            try makeCredential(seed: 20),
        ])
        let tickingClock = MonotonicClock(start: Self.sampledAt, step: 30)

        let client = AppObservationReportClient(
            currentGeneration: { Self.generation(version: 1) },
            sessionAcquirer: session,
            transport: transport,
            pendingAppObserver: FixturePendingObserver { _, sampled in
                PendingAppEvidenceV1(result: .observed, observedAt: sampled, runningState: .running)
            },
            patcherProgressObserver: FixturePatcherObserver { _, _ in
                PatcherProgressEvidenceV1(result: .unknown)
            },
            now: { tickingClock.next() }
        )

        let summary = try await client.reportOnce()
        #expect(summary.receiptsSubmitted == 1)
        #expect(await session.invalidatedCount() == 1)
        let posts = await transport.pendingPosts()
        try #require(posts.count == 2)
        #expect(posts[0] == posts[1])
        let decoded = try AppObservationReceiptsProtocolV1.decodePendingAppReceipt(posts[1])
        #expect(decoded.sampledAt == Self.sampledAt)
        #expect(decoded.evidence.observedAt == Self.sampledAt)
    }

    @Test("malformed and over-bound scope responses fail closed with zero uploads")
    func malformedScopeResponsesFailClosed() async throws {
        for payload in Self.invalidScopePayloads() {
            #expect(throws: AppObservationReportError.invalidScopeResponse) {
                _ = try AppReportingScopeDecoder.decodePage(payload, maximumScopesPerPage: 10)
            }
        }

        let transport = FixtureAppReportingTransport()
        let pageOne = Data("""
        {"protocolVersion":1,"scopes":[],"nextAfter":"\(Self.itemTwoID)"}
        """.utf8)
        let pageTwo = Data("""
        {"protocolVersion":1,"scopes":[],"nextAfter":"\(Self.itemOneID)"}
        """.utf8)
        await transport.setScopeResponses([Self.jsonResponse(pageOne), Self.jsonResponse(pageTwo)])
        let client = AppObservationReportClient(
            currentGeneration: { Self.generation(version: 1) },
            sessionAcquirer: FixtureSessionAcquirer(credentials: [try makeCredential(seed: 4)]),
            transport: transport,
            pendingAppObserver: FixturePendingObserver { _, _ in PendingAppEvidenceV1(result: .unknown) },
            patcherProgressObserver: FixturePatcherObserver { _, _ in PatcherProgressEvidenceV1(result: .unknown) },
            now: { Self.sampledAt },
            maximumPages: 4
        )
        await #expect(throws: AppObservationReportError.invalidScopeResponse) {
            _ = try await client.reportOnce()
        }
        #expect(await transport.pendingPosts().isEmpty)
        #expect(await transport.patcherPosts().isEmpty)

        for payload in Self.invalidDatedScopePayloads() {
            await transport.setScopeResponses([Self.jsonResponse(payload)])
            await #expect(throws: AppObservationReportError.invalidScopeResponse) {
                _ = try await client.reportOnce()
            }
            #expect(await transport.pendingPosts().isEmpty)
            #expect(await transport.patcherPosts().isEmpty)
        }

        await transport.setScopeResponses([
            AgentHTTPResponse(
                statusCode: 200,
                retryAfter: nil,
                body: Data(#"{"protocolVersion":1,"scopes":[],"nextAfter":null}"#.utf8),
                contentType: "application/json",
                contentEncoding: nil,
                cacheControl: nil
            ),
        ])
        await #expect(throws: AppObservationReportError.invalidScopeResponse) {
            _ = try await client.reportOnce()
        }

        let urlTransport = try URLSessionAgentHTTPTransport(
            baseOrigin: #require(URL(string: Self.originString)),
            protocolClasses: [AppReportingStubURLProtocol.self]
        )
        let credential = try makeCredential(seed: 5)
        await #expect(throws: AgentHTTPTransportError.invalidRequest) {
            _ = try await urlTransport.appReportingScope(after: "not-a-uuid", credential: credential)
        }
        let pendingBytes = try AppObservationReceiptEncoder.encodePendingApp(PendingAppReceiptV1(
            schemaId: pendingAppReceiptSchemaIdV1,
            protocolVersion: 1,
            scopeId: Self.pendingScopeID,
            bundleIdentifier: "example.invalid.App",
            sampledAt: Self.sampledAt,
            evidence: PendingAppEvidenceV1(result: .unknown)
        ))
        await #expect(throws: AgentHTTPTransportError.invalidRequest) {
            _ = try await urlTransport.patcherProgressObservationReceipt(
                body: pendingBytes,
                credential: credential
            )
        }
        let oversizeBody = Data(repeating: 0x20, count: DeviceAuthenticationV2Limits.authenticationIngressBytes + 1)
        await #expect(throws: AgentHTTPTransportError.requestTooLarge) {
            _ = try await urlTransport.pendingAppObservationReceipt(
                body: oversizeBody,
                credential: credential
            )
        }
    }

    @Test("malformed observer output degrades to bounded unknown receipts and clock behind scope skips")
    func malformedObserverDegradesToUnknownAndClockSkewSkips() async throws {
        let transport = FixtureAppReportingTransport()
        let bothScopes = Self.dualScopePageData(
            pendingBundle: "example.invalid.NativeApp",
            patcherBundle: "example.invalid.PatchedApp",
            patcherLabel: "patched-app"
        )
        await transport.setScopeResponses([Self.jsonResponse(bothScopes), Self.jsonResponse(bothScopes)])
        await transport.setPendingResponses([Self.noContentResponse()])
        await transport.setPatcherResponses([Self.noContentResponse()])

        let client = AppObservationReportClient(
            currentGeneration: { Self.generation(version: 1) },
            sessionAcquirer: FixtureSessionAcquirer(credentials: [try makeCredential(seed: 6)]),
            transport: transport,
            pendingAppObserver: FixturePendingObserver { _, sampled in
                PendingAppEvidenceV1(result: .observed, observedAt: sampled - 5, runningState: .running)
            },
            patcherProgressObserver: FixturePatcherObserver { _, _ in
                PatcherProgressEvidenceV1(result: .stale, observedAt: Self.issuedAt + 10, stage: .attempted)
            },
            signatureReader: FixtureSignatureReader(signature: nil), now: { Self.sampledAt }
        )

        let summary = try await client.reportOnce()
        #expect(summary.receiptsSubmitted == 2)
        let pendingBody = try #require(await transport.pendingPosts().first)
        let patcherBody = try #require(await transport.patcherPosts().first)
        #expect(
            try AppObservationReceiptsProtocolV1.decodePendingAppReceipt(pendingBody).evidence
                == PendingAppEvidenceV1(result: .unknown)
        )
        let decodedPatcher = try AppObservationReceiptsProtocolV1.decodePatcherProgressReceiptV2(patcherBody)
        #expect(decodedPatcher.expectedPatcherRelease == "4.0.0-301")
        #expect(decodedPatcher.evidence == PatcherProgressEvidenceV1(result: .unknown))
        #expect(decodedPatcher.installedSignature == InstalledSignatureV2(result: .unreadable))

        let behindClockClient = AppObservationReportClient(
            currentGeneration: { Self.generation(version: 1) },
            sessionAcquirer: FixtureSessionAcquirer(credentials: [try makeCredential(seed: 7)]),
            transport: transport,
            pendingAppObserver: FixturePendingObserver { _, sampled in
                PendingAppEvidenceV1(result: .observed, observedAt: sampled, runningState: .running)
            },
            patcherProgressObserver: FixturePatcherObserver { _, _ in
                PatcherProgressEvidenceV1(result: .unknown)
            },
            now: { Self.issuedAt - 1 }
        )
        let skipped = try await behindClockClient.reportOnce()
        #expect(skipped.scopesFetched == 2)
        #expect(skipped.receiptsSubmitted == 0)
        #expect(skipped.scopesSkippedClockSkew == 2)
        #expect(await transport.pendingPosts().count == 1)
        #expect(await transport.patcherPosts().count == 1)
    }

    @Test("paired control-plane vectors separate patcher progress, app-held state, and app inventory")
    func pairedControlPlaneVectorsSeparateProgressAndInventory() async throws {
        // Mirrors brewmdm-control-plane internal/mdm/pkgcatalogue/app_reporting_integration_test.go
        // wire shapes across observed, stale, and unknown evidence branches.
        let transport = FixtureAppReportingTransport()
        let scopePage = Self.dualScopePageData(
            pendingBundle: "com.example.tool",
            patcherBundle: "com.example.tool",
            patcherLabel: "example-tool"
        )
        await transport.setScopeResponses([Self.jsonResponse(scopePage), Self.jsonResponse(scopePage)])
        await transport.setPendingResponses([Self.noContentResponse(), Self.noContentResponse()])
        await transport.setPatcherResponses([Self.noContentResponse(), Self.noContentResponse()])

        let patcherState = FixturePairedPatcherState(
            installedApp: AppAutoPatchInstalledAppInfo(
                bundleIdentifier: AppAutoPatchCollectorDefaults.bundleIdentifier,
                shortVersion: "4.0.0",
                buildVersion: "301"
            ),
            compliance: AppAutoPatchComplianceSnapshot(
                modifiedAt: Self.issuedAt + 60,
                helperRunning: true,
                appVersion: "4.0.0 (301)",
                status: "Compliant",
                pendingLabels: [],
                brokenLabels: [],
                lastDiscoveryAt: Self.issuedAt + 60
            ),
            events: [
                AppAutoPatchLabelEvent(
                    label: "example-tool",
                    stage: .attempted,
                    observedAt: Self.issuedAt + 80,
                    targetVersion: "2.3.0"
                ),
            ]
        )
        let collector = AppAutoPatchProgressCollector(
            stateReader: patcherState,
            complianceFreshnessSeconds: 300,
            maxEvidenceAgeSeconds: 120
        )
        let clock = MutableClock(Self.issuedAt + 100)
        let client = AppObservationReportClient(
            currentGeneration: { Self.generation(version: 1) },
            sessionAcquirer: FixtureSessionAcquirer(credentials: [try makeCredential(seed: 8)]),
            transport: transport,
            pendingAppObserver: FixturePendingObserver { _, sampled in
                sampled == Self.issuedAt + 100
                    ? PendingAppEvidenceV1(result: .observed, observedAt: sampled, runningState: .running)
                    : PendingAppEvidenceV1(result: .unknown)
            },
            patcherProgressObserver: collector,
            signatureReader: FixtureSignatureReader(signature: InstalledSignatureV2(result: .unsigned)), now: { clock.current() }
        )

        _ = try await client.reportOnce()
        clock.set(Self.issuedAt + 400)
        _ = try await client.reportOnce()

        let pendingPosts = await transport.pendingPosts()
        let patcherPosts = await transport.patcherPosts()
        try #require(pendingPosts.count == 2)
        try #require(patcherPosts.count == 2)

        let pendingJSON = try #require(try JSONSerialization.jsonObject(with: pendingPosts[0]) as? [String: Any])
        #expect(Set(pendingJSON.keys) == [
            "schemaId", "protocolVersion", "scopeId", "bundleIdentifier", "sampledAt", "evidence",
        ])
        #expect(pendingJSON["installedVersion"] == nil)
        #expect(
            try AppObservationReceiptsProtocolV1.decodePendingAppReceipt(pendingPosts[0]).evidence
                == PendingAppEvidenceV1(result: .observed, observedAt: Self.issuedAt + 100, runningState: .running)
        )
        #expect(
            try AppObservationReceiptsProtocolV1.decodePendingAppReceipt(pendingPosts[1]).evidence
                == PendingAppEvidenceV1(result: .unknown)
        )

        let patcherJSON = try #require(try JSONSerialization.jsonObject(with: patcherPosts[0]) as? [String: Any])
        #expect(Set(patcherJSON.keys) == [
            "schemaId", "protocolVersion", "scopeId", "bundleIdentifier",
            "expectedPatcherRelease", "sampledAt", "evidence", "installedSignature",
        ])
        #expect(patcherJSON["installedSignature"] as? [String: String] == ["result": "unsigned"])
        #expect(patcherJSON["installedVersion"] == nil)
        #expect(patcherJSON["patcherLabel"] == nil)
        #expect(
            try AppObservationReceiptsProtocolV1.decodePatcherProgressReceiptV2(patcherPosts[0]).evidence
                == PatcherProgressEvidenceV1(result: .observed, observedAt: Self.issuedAt + 80, stage: .attempted)
        )
        #expect(
            try AppObservationReceiptsProtocolV1.decodePatcherProgressReceiptV2(patcherPosts[1]).evidence
                == PatcherProgressEvidenceV1(result: .stale, observedAt: Self.issuedAt + 80, stage: nil)
        )
    }

    private func verifyScopeRequest(
        _ request: CapturedAppReportingRequest,
        expectedQuery: String?
    ) {
        #expect(request.method == "GET")
        #expect(request.path == Self.scopePath)
        #expect(request.query == expectedQuery)
        #expect(request.body.isEmpty)
        #expect(request.contentType == nil)
        #expect(request.contentEncoding == nil)
        #expect(request.idempotencyKey == nil)
        #expect(request.authorization == "Bearer AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8")
    }

    private func verifyPendingPost(
        _ request: CapturedAppReportingRequest,
        expectedBundle: String
    ) throws {
        #expect(request.method == "POST")
        #expect(request.path == Self.pendingPath)
        #expect(request.query == nil)
        #expect(request.contentType == "application/json")
        #expect(request.contentEncoding == nil)
        #expect(request.idempotencyKey == nil)
        let decoded = try AppObservationReceiptsProtocolV1.decodePendingAppReceipt(request.body)
        #expect(decoded == PendingAppReceiptV1(
            schemaId: pendingAppReceiptSchemaIdV1,
            protocolVersion: 1,
            scopeId: Self.pendingScopeID,
            bundleIdentifier: expectedBundle,
            sampledAt: Self.sampledAt,
            evidence: PendingAppEvidenceV1(
                result: .observed,
                observedAt: Self.sampledAt,
                runningState: .running
            )
        ))
        #expect(throws: (any Error).self) {
            _ = try AppObservationReceiptsProtocolV1.decodePatcherProgressReceiptV2(request.body)
        }
    }

    private func verifyPatcherPost(
        _ request: CapturedAppReportingRequest,
        expectedBundle: String,
        observedAt: UInt64,
        stage: PatcherProgressStageV1
    ) throws {
        #expect(request.method == "POST")
        #expect(request.path == Self.patcherPath)
        #expect(request.query == nil)
        #expect(request.contentType == "application/json")
        #expect(request.contentEncoding == nil)
        #expect(request.idempotencyKey == nil)
        let decoded = try AppObservationReceiptsProtocolV1.decodePatcherProgressReceiptV2(request.body)
        #expect(decoded == PatcherProgressReceiptV2(
            schemaId: patcherProgressReceiptSchemaIdV2,
            protocolVersion: 2,
            scopeId: Self.patcherScopeID,
            bundleIdentifier: expectedBundle,
            expectedPatcherRelease: "4.0.0-301",
            sampledAt: Self.sampledAt,
            evidence: PatcherProgressEvidenceV1(result: .observed, observedAt: observedAt, stage: stage),
            installedSignature: Self.signed
        ))
        #expect(throws: (any Error).self) {
            _ = try AppObservationReceiptsProtocolV1.decodePendingAppReceipt(request.body)
        }
    }

    private static func invalidScopePayloads() -> [Data] {
        let extraOnPending = """
        {"protocolVersion":1,"scopes":[{"scopeId":"\(pendingScopeID)","itemId":"\(itemOneID)",\
        "kind":"pending-app","bundleIdentifier":"example.invalid.App","targetVersion":"1.0",\
        "issuedAt":\(issuedAt),"expectedPatcherRelease":"4.0.0"}],"nextAfter":null}
        """
        let missingPatcherLabel = """
        {"protocolVersion":1,"scopes":[{"scopeId":"\(patcherScopeID)","itemId":"\(itemTwoID)",\
        "kind":"patcher-progress","bundleIdentifier":"example.invalid.App","targetVersion":"1.0",\
        "issuedAt":\(issuedAt),"expectedPatcherRelease":"4.0.0"}],"nextAfter":null}
        """
        let badBundle = """
        {"protocolVersion":1,"scopes":[{"scopeId":"\(patcherScopeID)","itemId":"\(itemTwoID)",\
        "kind":"patcher-progress","bundleIdentifier":"bad bundle","targetVersion":"1.0",\
        "issuedAt":\(issuedAt),"expectedPatcherRelease":"4.0.0","patcherLabel":"tool"}],"nextAfter":null}
        """
        let badRelease = """
        {"protocolVersion":1,"scopes":[{"scopeId":"\(patcherScopeID)","itemId":"\(itemTwoID)",\
        "kind":"patcher-progress","bundleIdentifier":"example.invalid.App","targetVersion":"1.0",\
        "issuedAt":\(issuedAt),"expectedPatcherRelease":"4/0","patcherLabel":"tool"}],"nextAfter":null}
        """
        let traversalLabel = """
        {"protocolVersion":1,"scopes":[{"scopeId":"\(patcherScopeID)","itemId":"\(itemTwoID)",\
        "kind":"patcher-progress","bundleIdentifier":"example.invalid.App","targetVersion":"1.0",\
        "issuedAt":\(issuedAt),"expectedPatcherRelease":"4.0.0","patcherLabel":"../escape"}],"nextAfter":null}
        """
        let leadingZeroIssuedAt = """
        {"protocolVersion":1,"scopes":[{"scopeId":"\(pendingScopeID)","itemId":"\(itemOneID)",\
        "kind":"pending-app","bundleIdentifier":"example.invalid.App","targetVersion":"1.0",\
        "issuedAt":01}],"nextAfter":null}
        """
        return [
            Data([0xEF, 0xBB, 0xBF]) + Data(#"{"protocolVersion":1,"scopes":[],"nextAfter":null}"#.utf8),
            Data(#"{"protocolVersion":1,"scopes":[],"nextAfter":null}{}"#.utf8),
            Data(#"{"protocolVersion":1,"protocolVersion":1,"scopes":[],"nextAfter":null}"#.utf8),
            Data(#"{"protocolVersion":2,"scopes":[],"nextAfter":null}"#.utf8),
            Data(#"{"protocolVersion":true,"scopes":[],"nextAfter":null}"#.utf8),
            Data(#"{"protocolVersion":1e0,"scopes":[],"nextAfter":null}"#.utf8),
            Data(#"{"protocolVersion":1,"scopes":[],"nextAfter":null,"extra":1}"#.utf8),
            Data(#"{"protocolVersion":1,"scopes":[],"nextAfter":"00000000-0000-0000-0000-000000000000"}"#.utf8),
            Data(#"{"protocolVersion":1,"scopes":[],"nextAfter":"A0000000-0000-4000-8000-000000000001"}"#.utf8),
            Data(extraOnPending.utf8),
            Data(missingPatcherLabel.utf8),
            Data(badBundle.utf8),
            Data(badRelease.utf8),
            Data(traversalLabel.utf8),
            Data(leadingZeroIssuedAt.utf8),
            Data(leadingZeroIssuedAt.replacing(#""issuedAt":01"#, with: #""\u0069ssuedAt":1.0"#).utf8),
        ]
    }

    private static func invalidDatedScopePayloads() -> [Data] {
        let oversizedTitle = String(repeating: "é", count: 128) // 256 UTF-8 bytes, not 128.
        let displayMembers = [
            #""title":"Example Editor","#,
            #""deadlineAt":1800172800,"#,
            #""title":null,"deadlineAt":1800172800,"#,
            #""title":"","deadlineAt":1800172800,"#,
            #""title":"\u0085Example Editor","deadlineAt":1800172800,"#,
            #""title":"Example\u007fEditor","deadlineAt":1800172800,"#,
            #""title":"\#(oversizedTitle)","deadlineAt":1800172800,"#,
            #""title":"Example Editor","deadlineAt":true,"#,
            #""title":"Example Editor","deadlineAt":"1800172800","#,
            #""title":"Example Editor","deadlineAt":1800172800.0,"#,
            #""title":"Example Editor","deadlineAt":18e8,"#,
            #""title":"Example Editor","deadlineAt":18446744073709551616,"#,
            #""t\u0069tle":"Example Editor","title":"Example Editor","deadlineAt":1800172800,"#,
            #""é":1,"e\u0301":2,"title":"Example Editor","deadlineAt":1800172800,"#,
            #""title":"Example Editor","deadlineAt":-1,"#,
            #""title":"Example Editor","deadlineAt":0,"#,
            #""title":"Example Editor","deadlineAt":253402300800,"#,
            #""title":"Example Editor","deadlineAt":1,"deadlineAt":2,"#,
            #""title":"Example Editor","deadlineAt":1800172800,"extra":1,"#,
        ]
        let patcher = Data("""
        {"protocolVersion":1,"scopes":[{"title":"Example Editor","deadlineAt":1800172800,\
        "scopeId":"\(patcherScopeID)","itemId":"\(itemTwoID)","kind":"patcher-progress",\
        "bundleIdentifier":"example.invalid.PatchedApp","targetVersion":"2.3.0",\
        "expectedPatcherRelease":"4.0.0-301","patcherLabel":"patched-app","issuedAt":\(issuedAt)}],"nextAfter":null}
        """.utf8)
        return displayMembers.map { datedNativeScopePageData(displayMembers: $0) } + [patcher]
    }

    private static func datedNativeScopePageData(
        displayMembers: String = #""title":"Example Editor","deadlineAt":1800172800,"#
    ) -> Data {
        // Go's mounted app-reporting route marshals observation.ReportingScope in this order.
        Data("""
        {"protocolVersion":1,"scopes":[{\(displayMembers)"scopeId":"\(pendingScopeID)","itemId":"\(itemOneID)",\
        "kind":"pending-app","bundleIdentifier":"example.invalid.NativeApp","targetVersion":"1.2.0",\
        "issuedAt":\(issuedAt)}],"nextAfter":null}\n
        """.utf8)
    }

    private static func dualScopePageData(
        pendingBundle: String,
        patcherBundle: String,
        patcherLabel: String
    ) -> Data {
        Data("""
        {
          "protocolVersion": 1,
          "scopes": [
            {
              "scopeId": "\(pendingScopeID)",
              "itemId": "\(itemOneID)",
              "kind": "pending-app",
              "bundleIdentifier": "\(pendingBundle)",
              "targetVersion": "1.2.0",
              "issuedAt": \(issuedAt)
            },
            {
              "scopeId": "\(patcherScopeID)",
              "itemId": "\(itemTwoID)",
              "kind": "patcher-progress",
              "bundleIdentifier": "\(patcherBundle)",
              "targetVersion": "2.3.0",
              "expectedPatcherRelease": "4.0.0-301",
              "patcherLabel": "\(patcherLabel)",
              "issuedAt": \(issuedAt)
            }
          ],
          "nextAfter": null
        }
        """.utf8)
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

    private static func pendingScopePageData(scopeID: String) -> Data {
        Data("""
        {
          "protocolVersion": 1,
          "scopes": [
            {
              "scopeId": "\(scopeID)",
              "itemId": "\(itemOneID)",
              "kind": "pending-app",
              "bundleIdentifier": "example.invalid.NativeApp",
              "targetVersion": "1.2.0",
              "issuedAt": \(issuedAt)
            }
          ],
          "nextAfter": null
        }
        """.utf8)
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

    private static func noContentResponse() -> AgentHTTPResponse {
        AgentHTTPResponse(
            statusCode: 204,
            retryAfter: nil,
            body: Data(),
            contentType: nil,
            contentEncoding: nil,
            cacheControl: "no-store"
        )
    }

    private func makeCredential(seed: UInt8) throws -> DeviceSessionCredential {
        try DeviceSessionCredential(bytes: Data((0 ..< 32).map { index in seed &+ UInt8(index) }))
    }
}

private struct FixturePendingObserver: PendingAppRunningStateObserving {
    let handler: @Sendable (String, UInt64) -> PendingAppEvidenceV1

    func observeRunningState(bundleIdentifier: String, sampledAt: UInt64) -> PendingAppEvidenceV1 {
        handler(bundleIdentifier, sampledAt)
    }
}

private struct FixturePatcherObserver: AppAutoPatchProgressObserving {
    let handler: @Sendable (PatcherProgressScopeTarget, UInt64) -> PatcherProgressEvidenceV1

    func observeProgress(
        target: PatcherProgressScopeTarget,
        sampledAt: UInt64
    ) -> PatcherProgressEvidenceV1 {
        handler(target, sampledAt)
    }
}

private struct FixturePairedPatcherState: AppAutoPatchStateReading {
    let installedApp: AppAutoPatchInstalledAppInfo
    let compliance: AppAutoPatchComplianceSnapshot
    let events: [AppAutoPatchLabelEvent]

    func read(expectedRelease _: String) -> AppAutoPatchLocalState {
        AppAutoPatchLocalState(
            installedApp: installedApp,
            compliance: compliance,
            events: events
        )
    }
}

actor FixtureSessionAcquirer: DeviceSessionAcquiring {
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

private final class GenerationBox: Sendable {
    private let state: Mutex<AppReportingEnrolmentGeneration?>

    init(_ initial: AppReportingEnrolmentGeneration?) {
        state = Mutex(initial)
    }

    func current() -> AppReportingEnrolmentGeneration? {
        state.withLock { $0 }
    }

    func set(_ value: AppReportingEnrolmentGeneration?) {
        state.withLock { $0 = value }
    }
}

private final class SequencedGenerationBox: Sendable {
    private let state: Mutex<[AppReportingEnrolmentGeneration?]>

    init(_ sequence: [AppReportingEnrolmentGeneration?]) {
        state = Mutex(sequence)
    }

    func next() -> AppReportingEnrolmentGeneration? {
        state.withLock { values in
            guard !values.isEmpty else { return nil }
            if values.count == 1 { return values[0] }
            return values.removeFirst()
        }
    }
}

private final class MonotonicClock: Sendable {
    private struct State: Sendable {
        var current: UInt64
        let step: UInt64
    }

    private let state: Mutex<State>

    init(start: UInt64, step: UInt64) {
        state = Mutex(State(current: start, step: step))
    }

    func next() -> UInt64 {
        state.withLock { box in
            let value = box.current
            box.current += box.step
            return value
        }
    }
}

private final class MutableClock: Sendable {
    private let state: Mutex<UInt64>

    init(_ initial: UInt64) {
        state = Mutex(initial)
    }

    func current() -> UInt64 {
        state.withLock { $0 }
    }

    func set(_ value: UInt64) {
        state.withLock { $0 = value }
    }
}

actor FixtureAppReportingTransport: AgentHTTPTransport {
    private var scopeResponses: [AgentHTTPResponse] = []
    private var pendingResponses: [AgentHTTPResponse] = []
    private var patcherResponses: [AgentHTTPResponse] = []
    private var capturedScopeQueries: [String?] = []
    private var capturedPendingBodies: [Data] = []
    private var capturedPatcherBodies: [Data] = []

    func setScopeResponses(_ responses: [AgentHTTPResponse]) {
        scopeResponses = responses
    }

    func setPendingResponses(_ responses: [AgentHTTPResponse]) {
        pendingResponses = responses
    }

    func setPatcherResponses(_ responses: [AgentHTTPResponse]) {
        patcherResponses = responses
    }

    func scopeRequests() -> [String?] {
        capturedScopeQueries
    }

    func pendingPosts() -> [Data] {
        capturedPendingBodies
    }

    func patcherPosts() -> [Data] {
        capturedPatcherBodies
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

    func appReportingScope(
        after: String?,
        credential _: DeviceSessionCredential
    ) async throws -> AgentHTTPResponse {
        capturedScopeQueries.append(after)
        guard !scopeResponses.isEmpty else { throw AgentHTTPTransportError.transportFailed }
        return scopeResponses.removeFirst()
    }

    func pendingAppObservationReceipt(
        body: Data,
        credential _: DeviceSessionCredential
    ) async throws -> AgentHTTPResponse {
        capturedPendingBodies.append(body)
        guard !pendingResponses.isEmpty else { throw AgentHTTPTransportError.transportFailed }
        return pendingResponses.removeFirst()
    }

    func patcherProgressObservationReceipt(
        body: Data,
        credential _: DeviceSessionCredential
    ) async throws -> AgentHTTPResponse {
        capturedPatcherBodies.append(body)
        guard !patcherResponses.isEmpty else { throw AgentHTTPTransportError.transportFailed }
        return patcherResponses.removeFirst()
    }
}

struct CapturedAppReportingRequest: Sendable {
    let method: String?
    let path: String
    let query: String?
    let authorization: String?
    let contentType: String?
    let contentEncoding: String?
    let idempotencyKey: String?
    let body: Data

    init(_ request: URLRequest) {
        method = request.httpMethod
        path = request.url?.path ?? ""
        query = request.url?.query
        authorization = request.value(forHTTPHeaderField: "Authorization")
        contentType = request.value(forHTTPHeaderField: "Content-Type")
        contentEncoding = request.value(forHTTPHeaderField: "Content-Encoding")
        idempotencyKey = request.value(forHTTPHeaderField: "Idempotency-Key")
        if let bytes = request.httpBody {
            body = bytes
        } else if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var collected = Data()
            var buffer = [UInt8](repeating: 0, count: 1024)
            while collected.count <= DeviceAuthenticationV2Limits.authenticationIngressBytes {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                collected.append(contentsOf: buffer.prefix(count))
            }
            body = collected
        } else {
            body = Data()
        }
    }
}

final class AppReportingStubURLProtocol: URLProtocol {
    struct Step: Sendable {
        let path: String
        let query: String?
        let status: Int
        let headers: [String: String]
        let body: Data
        var allowOutOfOrder = false

        static func json(path: String, query: String?, body: Data) -> Self {
            Self(path: path, query: query, status: 200, headers: ["Content-Type": "application/json", "Cache-Control": "no-store"], body: body)
        }

        static func noContent(path: String, allowOutOfOrder: Bool = false) -> Self {
            Self(path: path, query: nil, status: 204, headers: ["Cache-Control": "no-store"], body: Data(), allowOutOfOrder: allowOutOfOrder)
        }
    }

    private struct State: Sendable {
        var steps: [Step] = []
        var requests: [CapturedAppReportingRequest] = []
    }

    private static let state = Mutex(State())

    static func reset() {
        state.withLock { $0 = State() }
    }

    static func enqueue(_ steps: [Step]) {
        state.withLock { $0.steps = steps }
    }

    static func capturedRequests() -> [CapturedAppReportingRequest] {
        state.withLock { $0.requests }
    }

    override static func canInit(with request: URLRequest) -> Bool { true }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let captured = CapturedAppReportingRequest(request)
        let step: Step? = Self.state.withLock { box in
            box.requests.append(captured)
            if let first = box.steps.first, first.allowOutOfOrder {
                let window = box.steps.prefix { $0.allowOutOfOrder }
                guard let matchIndex = window.firstIndex(where: { $0.path == captured.path && $0.query == captured.query }) else { return nil }
                return box.steps.remove(at: matchIndex)
            }
            guard let next = box.steps.first, next.path == captured.path, next.query == captured.query else { return nil }
            return box.steps.removeFirst()
        }
        guard let step,
              let url = request.url,
              let response = HTTPURLResponse(
                  url: url,
                  statusCode: step.status,
                  httpVersion: "HTTP/1.1",
                  headerFields: step.headers
              )
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !step.body.isEmpty {
            client?.urlProtocol(self, didLoad: step.body)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
