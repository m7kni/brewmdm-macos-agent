import BrewMDMDeviceIdentity
import BrewMDMInventoryCollector
import BrewMDMProtocol
import Foundation
import Synchronization
import Testing

@testable import BrewMDMReportingTransport

@Suite("App observation bounded concurrent uploads")
struct AppObservationConcurrencyTests {
    private static let originString = "https://reporting-device.example.test"
    private static let issuedAt: UInt64 = 1_797_140_000
    private static let sampledAt: UInt64 = 1_797_140_120
    private static let uploadDelay: Duration = .milliseconds(100)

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
            elapsed < .milliseconds(1200),
            "expected pass faster than serial floor (>= 2400ms), got elapsed=\(elapsed)"
        )
    }

    @Test("multi-scope reportDefinitionFilesOnce runs bounded concurrent uploads faster than serial")
    func multiScopeDefinitionFilesUploadConcurrently() async throws {
        let uploadableCount = 24
        var pageOneScopes: [String] = []
        var pageTwoScopes: [String] = []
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
            let entry = """
            {"scopeId":"\(scopeID)","itemId":"\(itemID)","attemptId":"\(attemptID)",\
            "kind":"definition-files","root":"\(DefinitionFileLocations.root)",\
            "paths":["Installomator.sh"],"issuedAt":\(Self.issuedAt)}
            """
            if index <= 16 {
                pageOneScopes.append(entry)
            } else {
                pageTwoScopes.append(entry)
            }
        }
        // Refused path, clock skew, and unreadable reading should not consume upload slots.
        pageTwoScopes.append("""
        {"scopeId":"\(Self.uuid(prefix: "30000001", index: 1))",\
        "itemId":"\(Self.uuid(prefix: "40000001", index: 1))",\
        "attemptId":"\(Self.uuid(prefix: "50000001", index: 1))",\
        "kind":"definition-files","root":"/private/etc/",\
        "paths":["Installomator.sh"],"issuedAt":\(Self.issuedAt)}
        """)
        pageTwoScopes.append("""
        {"scopeId":"\(Self.uuid(prefix: "30000001", index: 2))",\
        "itemId":"\(Self.uuid(prefix: "40000001", index: 2))",\
        "attemptId":"\(Self.uuid(prefix: "50000001", index: 2))",\
        "kind":"definition-files","root":"\(DefinitionFileLocations.root)",\
        "paths":["Installomator.sh"],"issuedAt":\(Self.sampledAt)}
        """)
        pageTwoScopes.append("""
        {"scopeId":"\(Self.uuid(prefix: "30000001", index: 3))",\
        "itemId":"\(Self.uuid(prefix: "40000001", index: 3))",\
        "attemptId":"\(Self.uuid(prefix: "50000001", index: 3))",\
        "kind":"definition-files","root":"\(DefinitionFileLocations.root)",\
        "paths":["LabelVersionHelper.zsh"],"issuedAt":\(Self.issuedAt)}
        """)

        let pageOneCursor = Self.uuid(prefix: "40000000", index: 16)
        let pageOneBody = Data("""
        {"schemaId":"urn:brewmdm:protocol:definition-file-scope-page:v1","protocolVersion":1,\
        "scopes":[\(pageOneScopes.joined(separator: ","))],"nextAfter":"\(pageOneCursor)"}
        """.utf8)
        let pageTwoBody = Data("""
        {"schemaId":"urn:brewmdm:protocol:definition-file-scope-page:v1","protocolVersion":1,\
        "scopes":[\(pageTwoScopes.joined(separator: ","))],"nextAfter":null}
        """.utf8)
        let transport = DelayedAppReportingTransport(
            uploadDelay: Self.uploadDelay,
            definitionPages: [Self.jsonResponse(pageOneBody), Self.jsonResponse(pageTwoBody)],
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
            elapsed < .milliseconds(1200),
            "expected definition pass faster than serial floor (>= 2400ms), got elapsed=\(elapsed)"
        )
    }

    @Test("multi-scope pass verifies enrolment per request and stops cleanly on mid-batch generation change")
    func multiScopeChecksGenerationPerRequestAndStopsOnChange() async throws {
        let countChecks = Mutex(0)
        let normalScopes = Self.pendingScopePageData(count: 10)
        let normalTransport = DelayedAppReportingTransport(
            uploadDelay: .milliseconds(15),
            scopePages: [Self.jsonResponse(normalScopes)]
        )
        let normalClient = AppObservationReportClient(
            currentGeneration: {
                countChecks.withLock { $0 += 1 }
                return Self.generation(version: 1)
            },
            sessionAcquirer: ConcurrencySessionAcquirer(credentials: [try Self.makeCredential(seed: 3)]),
            transport: normalTransport,
            pendingAppObserver: ConcurrencyPendingObserver(),
            patcherProgressObserver: ConcurrencyPatcherObserver(),
            now: { Self.sampledAt }
        )
        let normalSummary = try await normalClient.reportOnce()
        #expect(normalSummary.receiptsSubmitted == 10)
        // 2 checks in reportOnce + 2 in fetchAllScopes + 2 per each of 10 receipt requests.
        #expect(countChecks.withLock { $0 } == 24)

        let rotatingChecks = Mutex(0)
        let rotatingTransport = DelayedAppReportingTransport(
            uploadDelay: .milliseconds(25),
            scopePages: [Self.jsonResponse(Self.pendingScopePageData(count: 24))]
        )
        let rotatingClient = AppObservationReportClient(
            currentGeneration: {
                let call = rotatingChecks.withLock { count in
                    count += 1
                    return count
                }
                return Self.generation(version: call <= 8 ? 1 : 2)
            },
            sessionAcquirer: ConcurrencySessionAcquirer(credentials: [try Self.makeCredential(seed: 4)]),
            transport: rotatingTransport,
            pendingAppObserver: ConcurrencyPendingObserver(),
            patcherProgressObserver: ConcurrencyPatcherObserver(),
            now: { Self.sampledAt }
        )
        let rotated = try await rotatingClient.reportOnce()
        #expect(rotated.disposition == .generationChanged)
        #expect(rotated.scopesFetched == 24)
        #expect(rotated.receiptsSubmitted < 24)
        #expect(await rotatingClient.retainedGeneration() == nil)
        #expect(await rotatingClient.retainedScopeIdentifiers().isEmpty)
        #expect(await rotatingTransport.snapshot().totalUploads < 24)
    }

    @Test("multi-scope unauthorised response retries once with identical bytes and fails on a second 401")
    func multiScopeUnauthorizedRetriesOnceAndSecond401Fails() async throws {
        let retriedScopeID = Self.uuid(prefix: "10000000", index: 1)
        let retryTransport = DelayedAppReportingTransport(
            uploadDelay: .milliseconds(15),
            scopePages: [Self.jsonResponse(Self.pendingScopePageData(count: 12))],
            statusSequenceByScopeID: [retriedScopeID: [401, 204]]
        )
        let retrySessions = ConcurrencySessionAcquirer(credentials: [
            try Self.makeCredential(seed: 10),
            try Self.makeCredential(seed: 20),
        ])
        let retryClient = AppObservationReportClient(
            currentGeneration: { Self.generation(version: 1) },
            sessionAcquirer: retrySessions,
            transport: retryTransport,
            pendingAppObserver: ConcurrencyPendingObserver(),
            patcherProgressObserver: ConcurrencyPatcherObserver(),
            now: { Self.sampledAt }
        )
        let retrySummary = try await retryClient.reportOnce()
        #expect(retrySummary.disposition == .completed)
        #expect(retrySummary.receiptsSubmitted == 12)
        #expect(await retrySessions.invalidatedCount() >= 1)
        let retriedBodies = await retryTransport.bodies(forScopeID: retriedScopeID)
        try #require(retriedBodies.count == 2)
        #expect(retriedBodies[0] == retriedBodies[1])

        let failingTransport = DelayedAppReportingTransport(
            uploadDelay: .milliseconds(15),
            scopePages: [Self.jsonResponse(Self.pendingScopePageData(count: 12))],
            statusSequenceByScopeID: [retriedScopeID: [401, 401]]
        )
        let failingSessions = ConcurrencySessionAcquirer(credentials: [
            try Self.makeCredential(seed: 30),
            try Self.makeCredential(seed: 40),
        ])
        let failingClient = AppObservationReportClient(
            currentGeneration: { Self.generation(version: 1) },
            sessionAcquirer: failingSessions,
            transport: failingTransport,
            pendingAppObserver: ConcurrencyPendingObserver(),
            patcherProgressObserver: ConcurrencyPatcherObserver(),
            now: { Self.sampledAt }
        )
        await #expect(throws: AppObservationReportError.unauthorized) {
            _ = try await failingClient.reportOnce()
        }
        #expect(await failingTransport.bodies(forScopeID: retriedScopeID).count == 2)
        #expect(await failingTransport.snapshot().totalUploads < 24)
    }

    @Test("task cancellation stops in-flight uploads for both app observation and definition files")
    func cancellationStopsInFlightUploads() async throws {
        let (appStream, appStarted) = AsyncStream<Void>.makeStream()
        let appTransport = DelayedAppReportingTransport(
            uploadDelay: .seconds(5),
            scopePages: [Self.jsonResponse(Self.pendingScopePageData(count: 24))],
            onUploadStarted: { appStarted.yield() }
        )
        let appClient = AppObservationReportClient(
            currentGeneration: { Self.generation(version: 1) },
            sessionAcquirer: ConcurrencySessionAcquirer(credentials: [try Self.makeCredential(seed: 5)]),
            transport: appTransport,
            pendingAppObserver: ConcurrencyPendingObserver(),
            patcherProgressObserver: ConcurrencyPatcherObserver(),
            now: { Self.sampledAt }
        )
        let clock = ContinuousClock()
        let appStart = clock.now
        let appTask = Task {
            defer { appStarted.finish() }
            return try await appClient.reportOnce()
        }
        var appIterator = appStream.makeAsyncIterator()
        #expect(await appIterator.next() != nil)
        appTask.cancel()
        do {
            _ = try await appTask.value
            Issue.record("expected cancellation for reportOnce")
        } catch is CancellationError {
        } catch AppObservationReportError.cancelled {
        }
        #expect(appStart.duration(to: clock.now) < .seconds(2))
        #expect(await appTransport.snapshot().totalUploads < 24)

        let (defStream, defStarted) = AsyncStream<Void>.makeStream()
        let defTransport = DelayedAppReportingTransport(
            uploadDelay: .seconds(5),
            definitionPages: Self.definitionScopePages(count: 24).map(Self.jsonResponse),
            onUploadStarted: { defStarted.yield() }
        )
        let digest = String(repeating: "a", count: 64)
        let defClient = AppObservationReportClient(
            currentGeneration: { Self.generation(version: 1) },
            sessionAcquirer: ConcurrencySessionAcquirer(credentials: [try Self.makeCredential(seed: 6)]),
            transport: defTransport,
            definitionFileReader: ConcurrencyDefinitionFileReader { paths in
                paths.map { ObservedDefinitionFile(path: $0, size: 3, sha256: digest) }
            },
            now: { Self.sampledAt }
        )
        let defStart = clock.now
        let defTask = Task {
            defer { defStarted.finish() }
            return try await defClient.reportDefinitionFilesOnce()
        }
        var defIterator = defStream.makeAsyncIterator()
        #expect(await defIterator.next() != nil)
        defTask.cancel()
        do {
            _ = try await defTask.value
            Issue.record("expected cancellation for reportDefinitionFilesOnce")
        } catch is CancellationError {
        } catch AppObservationReportError.cancelled {
        }
        #expect(defStart.duration(to: clock.now) < .seconds(2))
        #expect(await defTransport.snapshot().totalUploads < 24)
    }

    @Test("missing route and unavailable status stop remaining uploads early")
    func earlyStopOnMissingRouteAndUnavailable() async throws {
        let firstAppScope = Self.uuid(prefix: "10000000", index: 1)
        let missingAppTransport = DelayedAppReportingTransport(
            uploadDelay: .milliseconds(35),
            scopePages: [Self.jsonResponse(Self.pendingScopePageData(count: 24))],
            statusByScopeID: [firstAppScope: 404]
        )
        let missingAppClient = AppObservationReportClient(
            currentGeneration: { Self.generation(version: 1) },
            sessionAcquirer: ConcurrencySessionAcquirer(credentials: [try Self.makeCredential(seed: 7)]),
            transport: missingAppTransport,
            pendingAppObserver: ConcurrencyPendingObserver(),
            patcherProgressObserver: ConcurrencyPatcherObserver(),
            now: { Self.sampledAt }
        )
        let missingAppSummary = try await missingAppClient.reportOnce()
        #expect(missingAppSummary.disposition == .routeUnavailable)
        #expect(await missingAppClient.retainedScopeIdentifiers().isEmpty)
        #expect(await missingAppTransport.snapshot().totalUploads < 24)

        let unavailableAppTransport = DelayedAppReportingTransport(
            uploadDelay: .milliseconds(35),
            scopePages: [Self.jsonResponse(Self.pendingScopePageData(count: 24))],
            statusByScopeID: [firstAppScope: 503]
        )
        let unavailableAppClient = AppObservationReportClient(
            currentGeneration: { Self.generation(version: 1) },
            sessionAcquirer: ConcurrencySessionAcquirer(credentials: [try Self.makeCredential(seed: 8)]),
            transport: unavailableAppTransport,
            pendingAppObserver: ConcurrencyPendingObserver(),
            patcherProgressObserver: ConcurrencyPatcherObserver(),
            now: { Self.sampledAt }
        )
        let unavailableAppSummary = try await unavailableAppClient.reportOnce()
        #expect(unavailableAppSummary.disposition == .unavailable)
        #expect(await unavailableAppClient.retainedScopeIdentifiers().count == 24)
        #expect(await unavailableAppTransport.snapshot().totalUploads < 24)

        let firstDefScope = Self.uuid(prefix: "30000000", index: 1)
        let digest = String(repeating: "a", count: 64)
        for (status, expectedDisposition) in [
            (404, AppObservationReportDisposition.routeUnavailable),
            (429, AppObservationReportDisposition.unavailable),
        ] {
            let defTransport = DelayedAppReportingTransport(
                uploadDelay: .milliseconds(60),
                definitionPages: Self.definitionScopePages(count: 24).map(Self.jsonResponse),
                statusByScopeID: [firstDefScope: status]
            )
            let defClient = AppObservationReportClient(
                currentGeneration: { Self.generation(version: 1) },
                sessionAcquirer: ConcurrencySessionAcquirer(credentials: [try Self.makeCredential(seed: 9)]),
                transport: defTransport,
                definitionFileReader: ConcurrencyDefinitionFileReader { paths in
                    paths.map { ObservedDefinitionFile(path: $0, size: 3, sha256: digest) }
                },
                now: { Self.sampledAt }
            )
            let defSummary = try await defClient.reportDefinitionFilesOnce()
            #expect(defSummary.disposition == expectedDisposition)
            #expect(await defTransport.snapshot().totalUploads < 24)
        }
    }

    @Test("a terminal upload cancels its sibling while the next host read is blocked",
          .timeLimit(.minutes(1)), arguments: [false, true])
    func earlyStopWhilePreparingNextReceipt(definitionFiles: Bool) async throws {
        let scopeCount = 4
        let prefix = definitionFiles ? "30000000" : "10000000"
        let failingScope = Self.uuid(prefix: prefix, index: 1)
        let suspendedScope = Self.uuid(prefix: prefix, index: 2)
        let (readStarted, signalReadStarted) = AsyncStream<Void>.makeStream()
        let (uploadStarted, signalUploadStarted) = AsyncStream<Void>.makeStream()
        let (heldResponse, releaseResponse) = AsyncStream<Void>.makeStream()
        defer {
            signalReadStarted.finish()
            signalUploadStarted.finish()
            releaseResponse.finish()
        }
        let siblingCancelled = DispatchSemaphore(value: 0)
        let hostReads = Mutex(0)
        let cancelledDuringRead = Mutex(false)
        let onRead: @Sendable () -> Void = {
            let count = hostReads.withLock { reads in
                reads += 1
                return reads
            }
            if count == 3 {
                signalReadStarted.yield()
                // The timeout lets the broken scheduler finish instead of hanging the red proof.
                let cancelled = siblingCancelled.wait(timeout: .now() + .seconds(5)) == .success
                cancelledDuringRead.withLock { $0 = cancelled }
            }
        }
        let transport = DelayedAppReportingTransport(
            uploadDelay: .zero,
            scopePages: [Self.jsonResponse(Self.pendingScopePageData(count: scopeCount))],
            definitionPages: Self.definitionScopePages(count: scopeCount).map(Self.jsonResponse),
            statusByScopeID: [failingScope: definitionFiles ? 503 : 404],
            beforeUploadResponse: { scopeID in
                if scopeID == failingScope {
                    var upload = uploadStarted.makeAsyncIterator()
                    var read = readStarted.makeAsyncIterator()
                    _ = await upload.next()
                    _ = await read.next()
                } else if scopeID == suspendedScope {
                    try await withTaskCancellationHandler {
                        signalUploadStarted.yield()
                        var response = heldResponse.makeAsyncIterator()
                        _ = await response.next()
                        try Task.checkCancellation()
                    } onCancel: {
                        siblingCancelled.signal()
                    }
                }
            }
        )
        let client = AppObservationReportClient(
            currentGeneration: { Self.generation(version: 1) },
            sessionAcquirer: ConcurrencySessionAcquirer(credentials: [try Self.makeCredential(seed: 11)]),
            transport: transport,
            pendingAppObserver: ConcurrencyPendingObserver(onRead: onRead),
            definitionFileReader: ConcurrencyDefinitionFileReader { paths in
                onRead()
                let digest = String(repeating: "a", count: 64)
                return paths.map { ObservedDefinitionFile(path: $0, size: 3, sha256: digest) }
            },
            now: { Self.sampledAt }
        )

        if definitionFiles {
            let summary = try await client.reportDefinitionFilesOnce()
            #expect(summary.disposition == .unavailable)
        } else {
            let summary = try await client.reportOnce()
            #expect(summary.disposition == .routeUnavailable)
            #expect(await client.retainedScopeIdentifiers().isEmpty)
        }
        #expect(cancelledDuringRead.withLock { $0 }, "in-flight receipt was not cancelled during the blocked host read")
        #expect(hostReads.withLock { $0 } == 3, "another host read started after the terminal response")
        #expect(await transport.snapshot().totalUploads == 2)
    }

    private static func pendingScopePageData(count: Int) -> Data {
        let scopes = (1 ... count).map { index in
            """
            {"scopeId":"\(uuid(prefix: "10000000", index: index))",\
            "itemId":"\(uuid(prefix: "20000000", index: index))","kind":"pending-app",\
            "bundleIdentifier":"example.invalid.app\(index)","targetVersion":"1.2.0","issuedAt":\(issuedAt)}
            """
        }
        return Data(#"{"protocolVersion":1,"scopes":[\#(scopes.joined(separator: ","))],"nextAfter":null}"#.utf8)
    }

    private static func definitionScopePages(count: Int) -> [Data] {
        let pageSize = 16
        var pages: [Data] = []
        var start = 1
        while start <= count {
            let end = min(start + pageSize - 1, count)
            let scopes = (start ... end).map { index in
                """
                {"scopeId":"\(uuid(prefix: "30000000", index: index))",\
                "itemId":"\(uuid(prefix: "40000000", index: index))",\
                "attemptId":"\(uuid(prefix: "50000000", index: index))",\
                "kind":"definition-files","root":"\(DefinitionFileLocations.root)",\
                "paths":["Installomator.sh"],"issuedAt":\(issuedAt)}
                """
            }
            let nextAfter = end < count ? "\"\(uuid(prefix: "40000000", index: end))\"" : "null"
            pages.append(Data("""
            {"schemaId":"urn:brewmdm:protocol:definition-file-scope-page:v1","protocolVersion":1,\
            "scopes":[\(scopes.joined(separator: ","))],"nextAfter":\(nextAfter)}
            """.utf8))
            start = end + 1
        }
        return pages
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
    var onRead: @Sendable () -> Void = {}

    func observeRunningState(bundleIdentifier _: String, sampledAt: UInt64) -> PendingAppEvidenceV1 {
        onRead()
        return PendingAppEvidenceV1(result: .observed, observedAt: sampledAt, runningState: .running)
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
    private var statusSequenceByScopeID: [String: [Int]]
    private let onUploadStarted: (@Sendable () -> Void)?
    private let beforeUploadResponse: (@Sendable (String) async throws -> Void)?
    private var inFlight = 0
    private var peakInFlight = 0
    private var totalUploads = 0
    private var pendingBodies: [Data] = []
    private var patcherBodies: [Data] = []
    private var definitionBodies: [Data] = []
    private var bodiesByScope: [String: [Data]] = [:]

    init(
        uploadDelay: Duration,
        scopePages: [AgentHTTPResponse] = [],
        definitionPages: [AgentHTTPResponse] = [],
        statusByScopeID: [String: Int] = [:],
        statusSequenceByScopeID: [String: [Int]] = [:],
        onUploadStarted: (@Sendable () -> Void)? = nil,
        beforeUploadResponse: (@Sendable (String) async throws -> Void)? = nil
    ) {
        self.uploadDelay = uploadDelay
        self.scopePages = scopePages
        self.definitionPages = definitionPages
        self.statusByScopeID = statusByScopeID
        self.statusSequenceByScopeID = statusSequenceByScopeID
        self.onUploadStarted = onUploadStarted
        self.beforeUploadResponse = beforeUploadResponse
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

    func bodies(forScopeID scopeID: String) -> [Data] {
        bodiesByScope[scopeID] ?? []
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
        onUploadStarted?()
        let scopeID = ((try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["scopeId"] as? String) ?? ""
        bodiesByScope[scopeID, default: []].append(body)
        try await beforeUploadResponse?(scopeID)
        if uploadDelay > .zero {
            try await Task.sleep(for: uploadDelay)
        }
        let status: Int
        if var sequence = statusSequenceByScopeID[scopeID], !sequence.isEmpty {
            status = sequence.removeFirst()
            statusSequenceByScopeID[scopeID] = sequence
        } else {
            status = statusByScopeID[scopeID] ?? 204
        }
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
