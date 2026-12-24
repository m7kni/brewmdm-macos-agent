import BrewMDMDeviceIdentity
import BrewMDMEndpointLogStreaming
import BrewMDMLogging
import BrewMDMProtocol
import BrewMDMReportingTransport
import BrewMDMXPC
import CryptoKit
import Darwin
import Foundation
import Testing

@testable import BrewMDMDaemon
@testable import BrewMDMDaemonExecutable

@Suite("Daemon endpoint log stream composition", .serialized)
struct BrewMDMDaemonEndpointLogStreamCompositionTests {
    @Test("authenticated configuration and an exact receipt retire one immutable gzip batch")
    func acceptedBatch() async throws {
        let outbox = try EndpointLogStreamOutbox(
            location: try temporaryDirectory().appendingPathComponent("outbox.json"),
            signingKey: EndpointLogCompositionTestKey()
        )
        try await outbox.apply(configuration: configuration(), now: 10)
        try await outbox.record(
            .init(component: .daemon, event: .daemonStarted),
            atUnixNanoseconds: 1,
            now: 10
        )
        let pending = try #require(try await outbox.pendingBatch(now: 10))
        let transport = EndpointLogCompositionTestTransport(
            configurations: [.success(configurationResponse())],
            batches: [.success(receiptResponse(pending: pending))]
        )
        let sessions = EndpointLogCompositionTestSessions()
        let status = BrewMDMDaemonStatusStore(operationProjection: { nil })
        let composition = BrewMDMDaemonEndpointLogStreamComposition(
            outbox: outbox,
            sessionAcquirer: sessions,
            transport: transport,
            statusStore: status,
            now: { 10 }
        )

        #expect(await composition.runOnce() == .progressed)
        #expect(await transport.batchBodies() == [pending.requestBytes])
        #expect(await sessions.acquisitions() == 2)
        #expect(try await outbox.retainedRecordCount() == 0)
        #expect(try await outbox.deliveryHealth().lastAcknowledgedSequence == 1)
        #expect(status.daemonStatus().endpointLogStream.state == .enabled)
        #expect(status.daemonStatus().endpointLogStream.expiresAt == 100)
        #expect(status.daemonStatus().endpointLogStream.lastAcknowledgedSequence == 1)
    }

    @Test("configuration refresh remints once after 401 without rebuilding a batch")
    func refreshesOneRejectedSession() async throws {
        let outbox = try EndpointLogStreamOutbox(
            location: try temporaryDirectory().appendingPathComponent("outbox.json"),
            signingKey: EndpointLogCompositionTestKey()
        )
        let transport = EndpointLogCompositionTestTransport(
            configurations: [
                .success(.init(statusCode: 401, retryAfter: nil, body: Data())),
                .success(configurationResponse()),
            ],
            batches: []
        )
        let sessions = EndpointLogCompositionTestSessions()
        let status = BrewMDMDaemonStatusStore(operationProjection: { nil })
        let composition = BrewMDMDaemonEndpointLogStreamComposition(
            outbox: outbox,
            sessionAcquirer: sessions,
            transport: transport,
            statusStore: status,
            now: { 10 }
        )

        #expect(await composition.runOnce() == .idle)
        #expect(await sessions.acquisitions() == 2)
        #expect(await sessions.invalidations() == 1)
        #expect(status.daemonStatus().endpointLogStream.state == .enabled)
    }

    @Test("a malformed receipt retries and preserves the immutable batch")
    func malformedReceiptRetriesWithoutRelease() async throws {
        let outbox = try EndpointLogStreamOutbox(
            location: try temporaryDirectory().appendingPathComponent("outbox.json"),
            signingKey: EndpointLogCompositionTestKey()
        )
        try await outbox.apply(configuration: configuration(), now: 10)
        try await outbox.record(
            .init(component: .daemon, event: .daemonStarted),
            atUnixNanoseconds: 1,
            now: 10
        )
        _ = try #require(try await outbox.pendingBatch(now: 10))
        let malformed = AgentHTTPResponse(
            statusCode: 200,
            retryAfter: nil,
            body: Data(#"{"disposition":"accepted"}"#.utf8),
            contentType: "application/json",
            cacheControl: "no-store"
        )
        let transport = EndpointLogCompositionTestTransport(
            configurations: [.success(configurationResponse())],
            batches: [.success(malformed)]
        )
        let composition = BrewMDMDaemonEndpointLogStreamComposition(
            outbox: outbox,
            sessionAcquirer: EndpointLogCompositionTestSessions(),
            transport: transport,
            statusStore: BrewMDMDaemonStatusStore(operationProjection: { nil }),
            now: { 10 }
        )

        #expect(await composition.runOnce() == .retrying)
        #expect(try await outbox.retainedRecordCount() == 1)
        #expect(try await outbox.losses().isEmpty)
        #expect(try await outbox.deliveryHealth().state == .transportRetrying)
    }

    @Test("expiry between a rejected session and remint prevents a second body from leaving the endpoint")
    func expiryStopsAuthenticatedRetry() async throws {
        let outbox = try EndpointLogStreamOutbox(
            location: try temporaryDirectory().appendingPathComponent("outbox.json"),
            signingKey: EndpointLogCompositionTestKey()
        )
        try await outbox.apply(configuration: configuration(), now: 10)
        try await outbox.record(
            .init(component: .daemon, event: .daemonStarted),
            atUnixNanoseconds: 1,
            now: 10
        )
        let pending = try #require(try await outbox.pendingBatch(now: 10))
        let transport = EndpointLogCompositionTestTransport(
            configurations: [.success(configurationResponse())],
            batches: [
                .success(.init(statusCode: 401, retryAfter: nil, body: Data())),
                .success(receiptResponse(pending: pending)),
            ]
        )
        let sessions = EndpointLogCompositionTestSessions()
        let clock = EndpointLogCompositionTestClock(values: [10, 10, 10, 100])
        let composition = BrewMDMDaemonEndpointLogStreamComposition(
            outbox: outbox,
            sessionAcquirer: sessions,
            transport: transport,
            statusStore: BrewMDMDaemonStatusStore(operationProjection: { nil }),
            now: { clock.next() }
        )

        #expect(await composition.runOnce() == .idle)
        #expect(await transport.batchBodies() == [pending.requestBytes])
        #expect(await sessions.acquisitions() == 3)
        #expect(await sessions.invalidations() == 1)
        #expect(try await outbox.retainedRecordCount() == 0)
        #expect(try await outbox.status(now: 100) == .expired(at: 100))
    }

    @Test("valid enable disable and shortened-expiry persistence failures fail closed")
    func configurationPersistenceFailureFailsClosed() async throws {
        let configurations = [
            configurationResponse(state: .enabled, expiresAt: 200),
            configurationResponse(state: .disabled, expiresAt: 100),
            configurationResponse(state: .enabled, expiresAt: 50),
        ]

        for response in configurations {
            let fsync = EndpointLogCompositionFsync()
            let outbox = try EndpointLogStreamOutbox(
                location: try temporaryDirectory().appendingPathComponent("outbox.json"),
                signingKey: EndpointLogCompositionTestKey(),
                fsyncCall: { descriptor in fsync.call(descriptor) }
            )
            try await outbox.apply(configuration: configuration(), now: 10)
            try await outbox.record(
                .init(component: .daemon, event: .daemonStarted),
                atUnixNanoseconds: 1,
                now: 10
            )
            let pending = try #require(try await outbox.pendingBatch(now: 10))
            fsync.failNext()
            let transport = EndpointLogCompositionTestTransport(
                configurations: [.success(response)],
                batches: [.success(receiptResponse(pending: pending))]
            )
            let composition = BrewMDMDaemonEndpointLogStreamComposition(
                outbox: outbox,
                sessionAcquirer: EndpointLogCompositionTestSessions(),
                transport: transport,
                statusStore: BrewMDMDaemonStatusStore(operationProjection: { nil }),
                now: { 10 }
            )

            #expect(await composition.runOnce() == .retrying)
            #expect(await transport.batchBodies().isEmpty)
            #expect(try await outbox.pendingBatch(now: 10) == pending)
        }
    }

    @Test("configuration transport auth and invalid-shape failures publish zero batch bodies")
    func configurationRefreshFailuresFailClosed() async throws {
        let responses: [[Result<AgentHTTPResponse, AgentHTTPTransportError>]] = [
            [.failure(.transportFailed)],
            [
                .success(.init(statusCode: 401, retryAfter: nil, body: Data())),
                .success(.init(statusCode: 401, retryAfter: nil, body: Data())),
            ],
            [.success(.init(
                statusCode: 200,
                retryAfter: nil,
                body: Data(#"{"state":"enabled"}"#.utf8),
                contentType: "application/json",
                cacheControl: "no-store"
            ))],
        ]

        for configurationResults in responses {
            let outbox = try EndpointLogStreamOutbox(
                location: try temporaryDirectory().appendingPathComponent("outbox.json"),
                signingKey: EndpointLogCompositionTestKey()
            )
            try await outbox.apply(configuration: configuration(), now: 10)
            try await outbox.record(
                .init(component: .daemon, event: .daemonStarted),
                atUnixNanoseconds: 1,
                now: 10
            )
            let pending = try #require(try await outbox.pendingBatch(now: 10))
            let transport = EndpointLogCompositionTestTransport(
                configurations: configurationResults,
                batches: [.success(receiptResponse(pending: pending))]
            )
            let composition = BrewMDMDaemonEndpointLogStreamComposition(
                outbox: outbox,
                sessionAcquirer: EndpointLogCompositionTestSessions(),
                transport: transport,
                statusStore: BrewMDMDaemonStatusStore(operationProjection: { nil }),
                now: { 10 }
            )

            #expect(await composition.runOnce() == .retrying)
            #expect(await transport.batchBodies().isEmpty)
            #expect(try await outbox.pendingBatch(now: 10) == pending)
        }
    }

    @Test("a first configuration refresh failure is not published as verified disablement")
    func firstConfigurationRefreshFailureIsNotVerifiedDisablement() async throws {
        let outbox = try EndpointLogStreamOutbox(
            location: try temporaryDirectory().appendingPathComponent("outbox.json"),
            signingKey: EndpointLogCompositionTestKey()
        )
        let status = BrewMDMDaemonStatusStore(operationProjection: { nil })
        let composition = BrewMDMDaemonEndpointLogStreamComposition(
            outbox: outbox,
            sessionAcquirer: EndpointLogCompositionTestSessions(),
            transport: EndpointLogCompositionTestTransport(
                configurations: [.failure(.transportFailed)],
                batches: []
            ),
            statusStore: status,
            now: { 10 }
        )

        #expect(await composition.runOnce() == .retrying)
        #expect(status.daemonStatus().endpointLogStream == .neverConfigured)
    }

    @Test("production endpoint-log outbox construction failure has a distinct local status")
    func productionOutboxConstructionFailureIsDistinctFromNeverConfiguredRefresh() async throws {
        let status = BrewMDMDaemonStatusStore(operationProjection: { nil })
        let rootHelperSigner = EndpointLogConstructionRootHelperSigner()
        let keyProvider = DarwinBrewMDMDaemonDeviceIdentityKeyProvider(
            rootHelperSigner: rootHelperSigner
        )
        // Construction must fail because this process cannot write the
        // production store's folder. On a CI host that runs the daemon itself
        // the folder exists, owned by the daemon's account, so absence is the
        // wrong precondition: what the test needs is that it is not writable.
        #expect(!FileManager.default.isWritableFile(
            atPath: BrewMDMEndpointLogStreamStore.location
                .deletingLastPathComponent().path
        ))

        _ = await constructEndpointLogStream(
            recorder: BrewMDMEndpointLogStreamRecorderCell(),
            keyProvider: keyProvider,
            statusStore: status
        )

        #expect(rootHelperSigner.identityLoadCount == 3)
        #expect(status.daemonStatus().endpointLogStream == .constructionFailed)
    }

    @Test("a refresh failure retains an already verified endpoint-log status")
    func refreshFailureRetainsVerifiedEndpointLogStatus() async throws {
        let outbox = try EndpointLogStreamOutbox(
            location: try temporaryDirectory().appendingPathComponent("outbox.json"),
            signingKey: EndpointLogCompositionTestKey()
        )
        try await outbox.apply(configuration: configuration(), now: 10)
        let status = BrewMDMDaemonStatusStore(operationProjection: { nil })
        let composition = BrewMDMDaemonEndpointLogStreamComposition(
            outbox: outbox,
            sessionAcquirer: EndpointLogCompositionTestSessions(),
            transport: EndpointLogCompositionTestTransport(
                configurations: [.failure(.transportFailed)],
                batches: []
            ),
            statusStore: status,
            now: { 10 }
        )

        #expect(await composition.runOnce() == .retrying)
        #expect(status.daemonStatus().endpointLogStream.state == .enabled)
        #expect(status.daemonStatus().endpointLogStream.expiresAt == 100)
        #expect(status.daemonStatus().endpointLogStream.deliveryHealth == .healthy)
    }

    @Test("a contended verification read retains the last verified endpoint-log status")
    func contendedVerificationReadRetainsVerifiedEndpointLogStatus() async throws {
        let cases: [(EndpointLogStreamConfigurationV1, BrewMDMDaemonEndpointLogStreamStatus)] = [
            (configuration(), try .init(state: .enabled, expiresAt: 100, deliveryHealth: .healthy)),
            (
                .init(state: .disabled, issuedAt: 1, expiresAt: 100, retentionClass: .diagnostic),
                try .init(state: .disabled, deliveryHealth: .healthy)
            ),
            (
                .init(state: .enabled, issuedAt: 1, expiresAt: 5, retentionClass: .diagnostic),
                try .init(state: .expired, expiresAt: 5, deliveryHealth: .healthy)
            ),
        ]

        for (configuration, expected) in cases {
            let directory = try temporaryDirectory()
            let location = directory.appendingPathComponent("outbox.json")
            let outbox = try EndpointLogStreamOutbox(
                location: location,
                signingKey: EndpointLogCompositionTestKey()
            )
            try await outbox.apply(configuration: configuration, now: 10)
            let status = BrewMDMDaemonStatusStore(operationProjection: { nil })
            try status.recordEndpointLogStream(expected)
            let composition = BrewMDMDaemonEndpointLogStreamComposition(
                outbox: outbox,
                sessionAcquirer: EndpointLogCompositionTestSessions(),
                transport: EndpointLogCompositionTestTransport(
                    configurations: [.failure(.transportFailed)],
                    batches: []
                ),
                statusStore: status,
                now: { 10 }
            )
            let lock = directory.appendingPathComponent(".outbox.json.lock")
            let descriptor = open(lock.path, O_RDWR | O_CLOEXEC)
            guard descriptor >= 0 else { throw POSIXError(.EIO) }
            defer { _ = close(descriptor) }
            guard flock(descriptor, LOCK_EX) == 0 else { throw POSIXError(.EIO) }
            defer { _ = flock(descriptor, LOCK_UN) }

            #expect(await composition.runOnce() == .retrying)
            #expect(status.daemonStatus().endpointLogStream == expected)
        }
    }
}

extension BrewMDMDaemonEndpointLogStreamCompositionTests {
    @Test("production composition restores persisted enabled status when its first outbox read fails")
    func productionCompositionReadsPersistedStatusOnFirstReadFailure() async throws {
        let statusDirectory = try endpointLogStatusStoreTemporaryDirectory()
        let persistence = BrewMDMEndpointLogStatusStore(
            testDirectory: statusDirectory,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )
        let expected = try BrewMDMDaemonEndpointLogStreamStatus(
            state: .enabled,
            expiresAt: 100,
            deliveryHealth: .transportRetrying,
            lastAcknowledgedSequence: 7
        )
        try persistence.persist(expected)
        let status = BrewMDMDaemonStatusStore(
            operationProjection: { nil },
            endpointLogStatusStore: persistence
        )
        let directory = try temporaryDirectory()
        let outbox = try EndpointLogStreamOutbox(
            location: directory.appendingPathComponent("outbox.json"),
            signingKey: EndpointLogCompositionTestKey()
        )
        try await outbox.apply(configuration: configuration(), now: 10)
        let composition = BrewMDMDaemonEndpointLogStreamComposition(
            outbox: outbox,
            sessionAcquirer: EndpointLogCompositionTestSessions(),
            transport: EndpointLogCompositionTestTransport(
                configurations: [.failure(.transportFailed)],
                batches: []
            ),
            statusStore: status,
            now: { 10 }
        )
        let descriptor = open(
            directory.appendingPathComponent(".outbox.json.lock").path,
            O_RDWR | O_CLOEXEC
        )
        guard descriptor >= 0 else { throw POSIXError(.EIO) }
        defer { _ = close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else { throw POSIXError(.EIO) }
        defer { _ = flock(descriptor, LOCK_UN) }

        #expect(await composition.runOnce() == .retrying)
        #expect(status.daemonStatus().endpointLogStream == expected)
    }

    @Test("a persisted expired fallback with a future expiry fails closed")
    func persistedFutureExpiredFallbackIsUnavailable() throws {
        let statusDirectory = try endpointLogStatusStoreTemporaryDirectory()
        let persistence = BrewMDMEndpointLogStatusStore(
            testDirectory: statusDirectory,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )
        try persistence.persist(try BrewMDMDaemonEndpointLogStreamStatus(
            state: .expired,
            expiresAt: 100,
            deliveryHealth: .transportRetrying,
            lastAcknowledgedSequence: 7
        ))
        let status = BrewMDMDaemonStatusStore(
            operationProjection: { nil },
            endpointLogStatusStore: persistence
        )

        status.recordEndpointLogStreamReadFailure(now: 10)

        #expect(status.daemonStatus().endpointLogStream == .statusUnavailable)
    }

    @Test("a persisted expired fallback is accepted at and past its expiry")
    func persistedExpiredFallbackRespectsBoundary() throws {
        for now in [UInt64(100), 101] {
            let statusDirectory = try endpointLogStatusStoreTemporaryDirectory()
            let persistence = BrewMDMEndpointLogStatusStore(
                testDirectory: statusDirectory,
                expectedOwnerID: geteuid(),
                expectedGroupID: getegid()
            )
            let expected = try BrewMDMDaemonEndpointLogStreamStatus(
                state: .expired,
                expiresAt: 100,
                deliveryHealth: .transportRetrying,
                lastAcknowledgedSequence: 7
            )
            try persistence.persist(expected)
            let status = BrewMDMDaemonStatusStore(
                operationProjection: { nil },
                endpointLogStatusStore: persistence
            )

            status.recordEndpointLogStreamReadFailure(now: now)

            #expect(status.daemonStatus().endpointLogStream == expected)
        }
    }

    @Test("transient HTTP responses keep the immutable batch for retry")
    func dependencyFailureRetriesWithoutDataLoss() async throws {
        for statusCode in [408, 425, 429, 500, 503] {
            let outbox = try EndpointLogStreamOutbox(
                location: try temporaryDirectory().appendingPathComponent("outbox.json"),
                signingKey: EndpointLogCompositionTestKey()
            )
            try await outbox.apply(configuration: configuration(), now: 10)
            try await outbox.record(
                .init(component: .daemon, event: .daemonStarted),
                atUnixNanoseconds: 1,
                now: 10
            )
            let pending = try #require(try await outbox.pendingBatch(now: 10))
            let transport = EndpointLogCompositionTestTransport(
                configurations: [.success(configurationResponse())],
                batches: [.success(.init(statusCode: statusCode, retryAfter: nil, body: Data()))]
            )
            let composition = BrewMDMDaemonEndpointLogStreamComposition(
                outbox: outbox,
                sessionAcquirer: EndpointLogCompositionTestSessions(),
                transport: transport,
                statusStore: BrewMDMDaemonStatusStore(operationProjection: { nil }),
                now: { 10 }
            )

            #expect(await composition.runOnce() == .retrying, "status \(statusCode)")
            #expect(try await outbox.pendingBatch(now: 10) == pending, "status \(statusCode)")
            #expect(try await outbox.retainedRecordCount() == 1, "status \(statusCode)")
            #expect(try await outbox.deliveryHealth().state == .transportRetrying, "status \(statusCode)")
        }
    }

    @Test("generic non-lock pre-upload outbox failure preserves the batch and sends no body")
    func genericPreUploadOutboxFailureRetriesWithoutBody() async throws {
        let lock = EndpointLogCompositionLock()
        let outbox = try EndpointLogStreamOutbox(
            location: try temporaryDirectory().appendingPathComponent("outbox.json"),
            signingKey: EndpointLogCompositionTestKey(),
            fileOperations: .init(
                write: { data, descriptor in try writeTestData(data, to: descriptor) },
                rename: { renameat($0, $1, $2, $3) },
                lock: { descriptor in lock.call(descriptor) },
                fsync: { Darwin.fsync($0) }
            )
        )
        try await outbox.apply(configuration: configuration(), now: 10)
        try await outbox.record(
            .init(component: .daemon, event: .daemonStarted),
            atUnixNanoseconds: 1,
            now: 10
        )
        let pending = try #require(try await outbox.pendingBatch(now: 10))
        lock.failAfterNextOperations(4)
        let transport = EndpointLogCompositionTestTransport(
            configurations: [.success(configurationResponse())],
            batches: [.success(receiptResponse(pending: pending))]
        )
        let composition = BrewMDMDaemonEndpointLogStreamComposition(
            outbox: outbox,
            sessionAcquirer: EndpointLogCompositionTestSessions(),
            transport: transport,
            statusStore: BrewMDMDaemonStatusStore(operationProjection: { nil }),
            now: { 10 }
        )

        #expect(await composition.runOnce() == .retrying)
        #expect(await transport.batchBodies().isEmpty)
        #expect(try await outbox.pendingBatch(now: 10) == pending)
    }

    @Test("zero-byte transport failure preserves the immutable batch")
    func zeroByteTransportFailurePreservesBatch() async throws {
        let outbox = try EndpointLogStreamOutbox(
            location: try temporaryDirectory().appendingPathComponent("outbox.json"),
            signingKey: EndpointLogCompositionTestKey()
        )
        try await outbox.apply(configuration: configuration(), now: 10)
        try await outbox.record(
            .init(component: .daemon, event: .daemonStarted),
            atUnixNanoseconds: 1,
            now: 10
        )
        let pending = try #require(try await outbox.pendingBatch(now: 10))
        let transport = EndpointLogCompositionTestTransport(
            configurations: [.success(configurationResponse())],
            batches: [.failure(.transportFailed)]
        )
        let composition = BrewMDMDaemonEndpointLogStreamComposition(
            outbox: outbox,
            sessionAcquirer: EndpointLogCompositionTestSessions(),
            transport: transport,
            statusStore: BrewMDMDaemonStatusStore(operationProjection: { nil }),
            now: { 10 }
        )

        #expect(await composition.runOnce() == .retrying)
        #expect(try await outbox.pendingBatch(now: 10) == pending)
        #expect(try await outbox.retainedRecordCount() == 1)
        #expect(try await outbox.deliveryHealth().state == .transportRetrying)
    }

    @Test("authenticated terminal refusal accounts durably before releasing the batch")
    func authenticatedTerminalRefusalReleasesWithLoss() async throws {
        let outbox = try EndpointLogStreamOutbox(
            location: try temporaryDirectory().appendingPathComponent("outbox.json"),
            signingKey: EndpointLogCompositionTestKey()
        )
        try await outbox.apply(configuration: configuration(), now: 10)
        try await outbox.record(
            .init(component: .daemon, event: .daemonStarted),
            atUnixNanoseconds: 1,
            now: 10
        )
        let pending = try #require(try await outbox.pendingBatch(now: 10))
        let transport = EndpointLogCompositionTestTransport(
            configurations: [.success(configurationResponse())],
            batches: [.success(.init(statusCode: 400, retryAfter: nil, body: Data()))]
        )
        let composition = BrewMDMDaemonEndpointLogStreamComposition(
            outbox: outbox,
            sessionAcquirer: EndpointLogCompositionTestSessions(),
            transport: transport,
            statusStore: BrewMDMDaemonStatusStore(operationProjection: { nil }),
            now: { 10 }
        )

        #expect(await composition.runOnce() == .progressed)
        #expect(try await outbox.retainedRecordCount() == 0)
        #expect(try await outbox.losses().contains(where: { $0.reason == .serverRefused }))
        #expect(try await outbox.deliveryHealth().state == .terminalRefusal)
        #expect(await transport.batchBodies() == [pending.requestBytes])
    }

    @Test("pre-upload lock contention retains the immutable batch and sends no body")
    func contendedPreUploadLockRetriesWithoutBody() async throws {
        let directory = try temporaryDirectory()
        let location = directory.appendingPathComponent("outbox.json")
        let outbox = try EndpointLogStreamOutbox(location: location, signingKey: EndpointLogCompositionTestKey())
        try await outbox.apply(configuration: configuration(), now: 10)
        try await outbox.record(
            .init(component: .daemon, event: .daemonStarted),
            atUnixNanoseconds: 1,
            now: 10
        )
        let pending = try #require(try await outbox.pendingBatch(now: 10))
        let lock = directory.appendingPathComponent(".outbox.json.lock")
        let descriptor = open(lock.path, O_RDWR | O_CREAT | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw POSIXError(.EIO) }
        defer { _ = close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else { throw POSIXError(.EIO) }
        defer { _ = flock(descriptor, LOCK_UN) }

        let transport = EndpointLogCompositionTestTransport(
            configurations: [.success(configurationResponse())],
            batches: [.success(receiptResponse(pending: pending))]
        )
        let composition = BrewMDMDaemonEndpointLogStreamComposition(
            outbox: outbox,
            sessionAcquirer: EndpointLogCompositionTestSessions(),
            transport: transport,
            statusStore: BrewMDMDaemonStatusStore(operationProjection: { nil }),
            now: { 10 }
        )

        #expect(await composition.runOnce() == .retrying)
        #expect(await transport.batchBodies().isEmpty)
        _ = flock(descriptor, LOCK_UN)
        #expect(try await outbox.pendingBatch(now: 10) == pending)
    }

    @Test("saturated admission returns promptly and records durable buffer loss", .timeLimit(.minutes(1)))
    func saturatedAdmissionIsDurableAndNonblocking() async throws {
        let fsync = BlockingFsync()
        let outbox = try EndpointLogStreamOutbox(
            location: try temporaryDirectory().appendingPathComponent("outbox.json"),
            signingKey: EndpointLogCompositionTestKey(),
            fsyncCall: { descriptor in fsync.call(descriptor) }
        )
        try await outbox.apply(configuration: configuration(), now: 10)
        let cell = BrewMDMEndpointLogStreamRecorderCell(admissionCapacity: 1)
        await cell.install(outbox.makeRecorder(now: { 10 }, unixNanoseconds: { 1 }))
        let logger = BrewMDMEndpointLogStreamingLogger(
            base: BrewMDMDiscardingEndpointLogger(),
            recorder: cell
        )
        fsync.block()
        logger.record(.init(component: .daemon, event: .daemonStarted))
        #expect(await fsync.waitUntilBlocked())

        let started = Date()
        logger.record(.init(component: .daemon, event: .daemonStarted))
        logger.record(.init(component: .daemon, event: .daemonStarted))
        #expect(Date().timeIntervalSince(started) < 1)

        fsync.release()
        var foundLoss = false
        for _ in 0..<100 {
            if try await outbox.losses().contains(where: { $0.reason == .bufferPressure }) {
                foundLoss = true
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(foundLoss)
    }

    @Test("recorder failure requeues admitted records and saturation loss until retry succeeds", .timeLimit(.minutes(1)))
    func recorderFailureRequeuesUntilDurableSuccess() async throws {
        let recorder = FlakyEndpointLogStreamRecorder(failures: 1)
        let cell = BrewMDMEndpointLogStreamRecorderCell(admissionCapacity: 1)
        await cell.install(recorder)
        let logger = BrewMDMEndpointLogStreamingLogger(
            base: BrewMDMDiscardingEndpointLogger(),
            recorder: cell
        )

        logger.record(.init(component: .daemon, event: .daemonStarted))
        #expect(await recorder.waitUntilFirstCall())
        logger.record(.init(component: .daemon, event: .daemonStarted))
        logger.record(.init(component: .daemon, event: .daemonStarted))

        for _ in 0..<100 {
            let snapshot = await recorder.snapshot()
            if snapshot.records == 2 && snapshot.losses == [1] { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let snapshot = await recorder.snapshot()
        #expect(snapshot.records >= 1)
        #expect(snapshot.losses.count == 1)
        #expect(snapshot.records + Int(snapshot.losses.reduce(0, +)) == 3)
    }

    @Test("a slow recorder failure never grows admission past the aggregate capacity", .timeLimit(.minutes(1)))
    func slowRecorderFailureKeepsAdmissionBounded() async throws {
        // The growth window is the IN-FLIGHT window, not the retry backoff.
        // `requeue` runs before the 50 ms sleep and clears `inFlight`, so during
        // the sleep `records` already holds the requeued set and `admit` correctly
        // sheds to the loss ledger. Growth happens only while `take` has emptied
        // `records` and the drain is suspended inside `recorder.record`: `admit`
        // refills to capacity, then the failing requeue merges both sets.
        //
        // A recorder that throws immediately makes that window microseconds wide
        // and the defect unreachable — a test built on one passes with or without
        // the bound, which is why this one gates the recorder explicitly.
        let capacity = 4
        let recorder = GatedFailingEndpointLogStreamRecorder()
        let cell = BrewMDMEndpointLogStreamRecorderCell(admissionCapacity: capacity)
        await cell.install(recorder)
        let logger = BrewMDMEndpointLogStreamingLogger(
            base: BrewMDMDiscardingEndpointLogger(),
            recorder: cell
        )

        logger.record(.init(component: .daemon, event: .daemonStarted))
        #expect(await recorder.waitUntilArrived())

        // The drain is now suspended mid-record with `records` empty. Fill it past
        // capacity; the excess must land in the loss ledger, not in `records`.
        for _ in 0..<(capacity * 2) {
            logger.record(.init(component: .daemon, event: .daemonStarted))
        }
        #expect(cell.admissionDepth() <= capacity)

        // Releasing makes the in-flight record throw, so its suffix is requeued on
        // top of a buffer that is already full. Without the aggregate trim this is
        // where retention exceeds capacity.
        recorder.release()

        var maximumDepth = 0
        for _ in 0..<60 {
            maximumDepth = max(maximumDepth, cell.admissionDepth())
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(maximumDepth <= capacity)
    }

    @Test("record-loss drain failure requeues loss after the record succeeds", .timeLimit(.minutes(1)))
    func recorderLossFailureRequeuesUntilDurableSuccess() async throws {
        let recorder = RecordLossFailingEndpointLogStreamRecorder()
        let cell = BrewMDMEndpointLogStreamRecorderCell(admissionCapacity: 1)
        await cell.install(recorder)
        let logger = BrewMDMEndpointLogStreamingLogger(
            base: BrewMDMDiscardingEndpointLogger(),
            recorder: cell
        )

        logger.record(.init(component: .daemon, event: .daemonStarted))
        #expect(await recorder.waitUntilFirstRecordCall())
        logger.record(.init(component: .daemon, event: .daemonStarted))
        logger.record(.init(component: .daemon, event: .daemonStarted))
        await recorder.releaseFirstRecord()

        for _ in 0..<100 {
            let snapshot = await recorder.snapshot()
            if snapshot.records == 2 && snapshot.losses == [1] { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let snapshot = await recorder.snapshot()
        #expect(snapshot.records == 2)
        #expect(snapshot.lossAttempts >= 2)
        #expect(snapshot.losses == [1])
    }

    @Test("root-helper vocabulary remains excluded from daemon producer admission")
    func rootHelperIsNotAProducer() async throws {
        let recorder = FlakyEndpointLogStreamRecorder(failures: 0)
        let cell = BrewMDMEndpointLogStreamRecorderCell(admissionCapacity: 1)
        await cell.install(recorder)
        let logger = BrewMDMEndpointLogStreamingLogger(
            base: BrewMDMDiscardingEndpointLogger(),
            recorder: cell
        )

        logger.record(.init(component: .rootHelper, event: .rootHelperStarted))
        try await Task.sleep(for: .milliseconds(100))
        let snapshot = await recorder.snapshot()
        #expect(snapshot.records == 0)
        #expect(snapshot.losses.isEmpty)
    }

    @Test("optional endpoint-log setup failure cannot escape into primary daemon work")
    func setupFailureIsOutOfBand() async {
        let setup = OptionalEndpointLogOperationProbe(failures: 1)
        let primaryWork = EndpointLogPrimaryWorkProbe()
        _ = await constructOptionalEndpointLogStream(
            {
                try await setup.attempt()
                return ()
            },
            retryPolicy: .testing(maximumAttempts: 2, wallClockBudget: .seconds(1)),
            sleep: { _ in }
        )
        await primaryWork.run()
        #expect(await setup.attempts() == 2)
        #expect(await primaryWork.didRun)
    }

    @Test("optional endpoint-log failures retry with capped exponential backoff")
    func optionalEndpointLogFailuresRetryWithCappedBackoff() async {
        let operation = OptionalEndpointLogOperationProbe(failures: 3)
        let sleep = OptionalEndpointLogSleepProbe()
        let faults = OptionalEndpointLogFaultProbe()

        let result: Int? = await constructOptionalEndpointLogStream(
            {
                try await operation.attempt()
                return 1
            },
            retryPolicy: .testing(
                maximumAttempts: 3,
                wallClockBudget: .seconds(2),
                initialRetryDelay: .milliseconds(10)
            ),
            sleep: { delay in
                await sleep.record(delay)
            },
            persistentFailure: { await faults.record() }
        )

        let expected: [Duration] = [.milliseconds(10), .milliseconds(20)]
        #expect(result == nil)
        #expect(await operation.attempts() == 3)
        #expect(await sleep.delays() == expected)
        #expect(await faults.count() == 1)
    }

    @Test("the daemon resumes log delivery when storage recovers after the startup budget")
    func outboxRecoversAfterStartupBudget() async {
        let operation = OptionalEndpointLogOperationProbe(failures: 3)
        let pauses = OptionalEndpointLogSleepProbe()
        let faults = OptionalEndpointLogFaultProbe()
        let result: Int? = await acquireEndpointLogStream(construct: {
            await constructOptionalEndpointLogStream({
                try await operation.attempt()
                return 1
            }, sleep: { _ in }, persistentFailure: { await faults.record() })
        }, sleep: { delay in
            await pauses.record(delay)
            guard await operation.attempts() == 3 else { throw CancellationError() }
        })

        #expect(result == 1)
        #expect(await operation.attempts() == 4)
        #expect(await faults.count() == 1)
        let delays = await pauses.delays()
        #expect(delays.count == 1)
        #expect(delays.allSatisfy { $0 >= .seconds(240) && $0 <= .seconds(300) })
    }

    @Test("shutdown interrupts the pause between attempts to reopen log storage")
    func cancelBetweenOutboxAttempts() async {
        let openings = OptionalEndpointLogFaultProbe()
        let pauses = OptionalEndpointLogSleepProbe()
        let result: Int? = await acquireEndpointLogStream(construct: {
            await openings.record()
            return nil
        }, sleep: { delay in
            await pauses.record(delay)
            throw CancellationError()
        })
        #expect(result == nil)
        #expect(await openings.count() == 1)
        #expect(await pauses.delays().count == 1)
    }

    @Test("a suspended construction attempt reaches its wall-clock fault boundary")
    func suspendedConstructionAttemptTimesOut() async {
        let operation = OptionalEndpointLogSuspendedOperationProbe()
        let faults = OptionalEndpointLogFaultProbe()
        let clock = ContinuousClock()
        let started = clock.now

        let result: Int? = await constructOptionalEndpointLogStream(
            {
                try await operation.attempt()
            },
            retryPolicy: .testing(
                maximumAttempts: 1,
                wallClockBudget: .milliseconds(25),
                attemptTimeout: .milliseconds(25)
            ),
            persistentFailure: { await faults.record() }
        )

        #expect(result == nil)
        #expect(await faults.count() == 1)
        #expect(started.duration(to: clock.now) < .seconds(1))
    }

    @Test("optional endpoint-log retry returns when cancellation interrupts backoff", .timeLimit(.minutes(1)))
    func optionalEndpointLogRetryReturnsOnCancellation() async {
        let operation = OptionalEndpointLogOperationProbe(failures: Int.max)
        let sleep = OptionalEndpointLogCancellationSleepProbe()
        let task = Task {
            _ = await constructOptionalEndpointLogStream(
                {
                    try await operation.attempt()
                    return ()
                },
                retryPolicy: .testing(maximumAttempts: 3, wallClockBudget: .seconds(1)),
                sleep: { delay in
                    try await sleep.wait(delay)
                }
            )
        }

        #expect(await sleep.waitUntilStarted())
        task.cancel()
        await task.value
        #expect(await operation.attempts() == 1)
        #expect(sleep.callCount() == 1)
    }
}

private final class EndpointLogConstructionRootHelperSigner: DeviceIdentityRootHelperSigning,
    @unchecked Sendable
{
    private let key = P256.Signing.PrivateKey()
    private let lock = NSLock()
    private var loads = 0

    var identityLoadCount: Int { lock.withLock { loads } }

    func loadOrCreateDeviceIdentityPublicKeyX963() async throws -> Data {
        lock.withLock { loads += 1 }
        return key.publicKey.x963Representation
    }

    func signDeviceIdentity(
        _ message: Data,
        purpose _: DeviceIdentitySigningPurpose
    ) async throws -> Data {
        try key.signature(for: message).rawRepresentation
    }
}

private actor EndpointLogPrimaryWorkProbe {
    private(set) var didRun = false

    func run() {
        didRun = true
    }
}

private actor OptionalEndpointLogOperationProbe {
    private let failures: Int
    private var attemptCount = 0

    init(failures: Int) {
        self.failures = failures
    }

    func attempt() throws {
        attemptCount += 1
        if attemptCount <= failures {
            throw EndpointLogStreamError.persistence
        }
    }

    func attempts() -> Int { attemptCount }
}

private actor OptionalEndpointLogSleepProbe {
    private var recordedDelays: [Duration] = []

    func record(_ delay: Duration) {
        recordedDelays.append(delay)
    }

    func delays() -> [Duration] { recordedDelays }
}

private actor OptionalEndpointLogFaultProbe {
    private var faults = 0

    func record() { faults += 1 }
    func count() -> Int { faults }
}

private actor OptionalEndpointLogSuspendedOperationProbe {
    func attempt() async throws -> Int {
        try await Task.sleep(for: .seconds(30))
        return 1
    }
}

private final class OptionalEndpointLogCancellationSleepProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let started = DaemonTestSignal()
    private var continuation: CheckedContinuation<Void, Error>?
    private var calls = 0

    func wait(_: Duration) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.withLock {
                    self.continuation = continuation
                    calls += 1
                    started.send()
                }
            }
        } onCancel: {
            self.cancel()
        }
    }

    func waitUntilStarted() async -> Bool {
        await started.received()
    }

    func callCount() -> Int {
        lock.withLock { calls }
    }

    private func cancel() {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Error>? in
            let continuation = self.continuation
            self.continuation = nil
            return continuation
        }
        continuation?.resume(throwing: CancellationError())
    }
}

private actor EndpointLogCompositionTestSessions: DeviceSessionAcquiring {
    private var acquired = 0
    private var invalidated = 0

    func acquireSession() throws -> DeviceSessionCredential {
        acquired += 1
        return try DeviceSessionCredential(bytes: Data(repeating: UInt8(acquired), count: 32))
    }

    func invalidateSession(rejectedCredential _: DeviceSessionCredential) {
        invalidated += 1
    }

    func acquisitions() -> Int { acquired }
    func invalidations() -> Int { invalidated }
}

private actor EndpointLogCompositionTestTransport: AgentHTTPTransport {
    private var configurations: [Result<AgentHTTPResponse, AgentHTTPTransportError>]
    private var batches: [Result<AgentHTTPResponse, AgentHTTPTransportError>]
    private var capturedBatchBodies: [Data] = []

    init(
        configurations: [Result<AgentHTTPResponse, AgentHTTPTransportError>],
        batches: [Result<AgentHTTPResponse, AgentHTTPTransportError>]
    ) {
        self.configurations = configurations
        self.batches = batches
    }

    func challenge(body _: Data) throws -> AgentHTTPResponse {
        throw AgentHTTPTransportError.invalidRequest
    }

    func session(body _: Data, idempotencyKey _: String) throws -> AgentHTTPResponse {
        throw AgentHTTPTransportError.invalidRequest
    }

    func inventory(
        body _: Data,
        credential _: DeviceSessionCredential
    ) throws -> AgentHTTPResponse {
        throw AgentHTTPTransportError.invalidRequest
    }

    func endpointLogStreamConfiguration(
        credential _: DeviceSessionCredential
    ) throws -> AgentHTTPResponse {
        guard !configurations.isEmpty else { throw AgentHTTPTransportError.transportFailed }
        return try configurations.removeFirst().get()
    }

    func endpointLogBatch(
        body: Data,
        credential _: DeviceSessionCredential
    ) throws -> AgentHTTPResponse {
        capturedBatchBodies.append(body)
        guard !batches.isEmpty else { throw AgentHTTPTransportError.transportFailed }
        return try batches.removeFirst().get()
    }

    func batchBodies() -> [Data] { capturedBatchBodies }
}

private final class EndpointLogCompositionTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UInt64]

    init(values: [UInt64]) { self.values = values }

    func next() -> UInt64 {
        lock.withLock { values.isEmpty ? 100 : values.removeFirst() }
    }
}

private final class BlockingFsync: @unchecked Sendable {
    private let lock = NSLock()
    private let entered = DaemonTestSignal()
    private let releaseSignal = DispatchSemaphore(value: 0)
    private var blocked = false

    func block() {
        lock.withLock { blocked = true }
    }

    func call(_ descriptor: Int32) -> Int32 {
        let shouldBlock = lock.withLock { blocked }
        if shouldBlock {
            entered.send()
            releaseSignal.wait()
            lock.withLock { blocked = false }
        }
        return Darwin.fsync(descriptor)
    }

    func waitUntilBlocked() async -> Bool {
        await entered.received()
    }

    func release() {
        releaseSignal.signal()
    }
}

private final class EndpointLogCompositionTestKey: DeviceIdentitySigningKey, @unchecked Sendable {
    let backing: DeviceIdentityKeyBacking = .systemKeychainRootHelper
    private let key = P256.Signing.PrivateKey()

    func publicKeyX963() -> Data { key.publicKey.x963Representation }

    func sign(
        _ message: Data,
        purpose _: DeviceIdentitySigningPurpose
    ) throws -> Data {
        try key.signature(for: message).rawRepresentation
    }
}

private func configuration() -> EndpointLogStreamConfigurationV1 {
    .init(state: .enabled, issuedAt: 1, expiresAt: 100, retentionClass: .diagnostic)
}

private func configurationResponse(
    state: EndpointLogStreamStateV1 = .enabled,
    expiresAt: UInt64 = 100
) -> AgentHTTPResponse {
    let body = try! JSONSerialization.data(withJSONObject: [
        "schemaId": EndpointLogStreamV1Constants.configurationSchemaId,
        "protocolVersion": EndpointLogStreamV1Constants.protocolVersion,
        "state": state.rawValue,
        "issuedAt": 1,
        "expiresAt": expiresAt,
        "retentionClass": "diagnostic",
    ], options: [.sortedKeys])
    return .init(
        statusCode: 200,
        retryAfter: nil,
        body: body,
        contentType: "application/json",
        cacheControl: "no-store"
    )
}

private func receiptResponse(pending: EndpointLogPendingBatch) -> AgentHTTPResponse {
    let body = try! JSONSerialization.data(withJSONObject: [
        "schemaId": EndpointLogStreamV1Constants.receiptSchemaId,
        "protocolVersion": EndpointLogStreamV1Constants.protocolVersion,
        "batchId": pending.batchID,
        "firstSequence": String(pending.firstSequence),
        "lastSequence": String(pending.lastSequence),
        "receivedAt": 10,
        "streamReceiptId": "10000000-0000-4000-8000-000000000001",
        "disposition": "accepted",
    ], options: [.sortedKeys])
    return .init(
        statusCode: 200,
        retryAfter: nil,
        body: body,
        contentType: "application/json",
        cacheControl: "no-store"
    )
}

private func temporaryDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(
        at: directory,
        withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700]
    )
    return directory
}

private func endpointLogStatusStoreTemporaryDirectory() throws -> URL {
    let directory = URL(fileURLWithPath: "/private/var/tmp").appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(
        at: directory,
        withIntermediateDirectories: false,
        attributes: nil
    )
    guard chown(directory.path, geteuid(), getegid()) == 0 else { throw POSIXError(.EPERM) }
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    return directory
}

private func writeTestData(_ data: Data, to descriptor: Int32) throws {
    try data.withUnsafeBytes { raw in
        guard let baseAddress = raw.baseAddress else { throw EndpointLogStreamError.persistence }
        var offset = 0
        while offset < raw.count {
            let count = Darwin.write(descriptor, baseAddress.advanced(by: offset), raw.count - offset)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw EndpointLogStreamError.persistence }
            offset += count
        }
    }
}

private final class EndpointLogCompositionFsync: @unchecked Sendable {
    private let lock = NSLock()
    private var failNextCall = false

    func call(_ descriptor: Int32) -> Int32 {
        lock.withLock {
            if failNextCall {
                failNextCall = false
                return -1
            }
            return Darwin.fsync(descriptor)
        }
    }

    func failNext() {
        lock.withLock { failNextCall = true }
    }
}

private final class EndpointLogCompositionLock: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private var failAt: Int?

    func call(_ descriptor: Int32) -> Int32 {
        lock.withLock {
            calls += 1
            if let failAt, calls == failAt { return -1 }
            return flock(descriptor, LOCK_EX | LOCK_NB)
        }
    }

    func failAfterNextOperations(_ count: Int) {
        lock.withLock { failAt = calls + count }
    }
}

/// Blocks inside `record` until released, then fails. Holding the drain suspended
/// mid-record is what opens the in-flight window the aggregate-capacity defect
/// needs; a recorder that throws immediately closes it too fast to observe.
private final class GatedFailingEndpointLogStreamRecorder: EndpointLogStreamRecording,
    @unchecked Sendable
{
    private let arrived = DaemonTestSignal()
    private let proceed = DaemonTestSignal()
    private let lock = NSLock()
    private var signalledArrival = false

    func record(_ source: BrewMDMEndpointLogRecord) async throws {
        let shouldSignal = lock.withLock {
            guard !signalledArrival else { return false }
            signalledArrival = true
            return true
        }
        if shouldSignal {
            arrived.send()
            await proceed.wait()
        }
        throw EndpointLogStreamError.persistence
    }

    func recordLoss(_ source: BrewMDMEndpointLogRecord) async throws {
        throw EndpointLogStreamError.persistence
    }

    func recordLoss(_ source: BrewMDMEndpointLogRecord, count: UInt64) async throws {
        throw EndpointLogStreamError.persistence
    }

    func waitUntilArrived() async -> Bool {
        await arrived.received()
    }

    func release() {
        proceed.send()
    }
}

private actor FlakyEndpointLogStreamRecorder: EndpointLogStreamRecording {
    private var remainingFailures: Int
    private var records = 0
    private var losses: [UInt64] = []
    private let firstCallSignal = DaemonTestSignal()
    private var signalledFirstCall = false

    init(failures: Int) { remainingFailures = failures }

    func record(_ source: BrewMDMEndpointLogRecord) async throws {
        if !signalledFirstCall {
            signalledFirstCall = true
            firstCallSignal.send()
        }
        if remainingFailures > 0 {
            remainingFailures -= 1
            throw EndpointLogStreamError.persistence
        }
        records += 1
    }

    func recordLoss(_ source: BrewMDMEndpointLogRecord) async throws {
        try await recordLoss(source, count: 1)
    }

    func recordLoss(_ source: BrewMDMEndpointLogRecord, count: UInt64) async throws {
        if remainingFailures > 0 {
            remainingFailures -= 1
            throw EndpointLogStreamError.persistence
        }
        losses.append(count)
    }

    func snapshot() -> (records: Int, losses: [UInt64]) {
        (records, losses)
    }

    nonisolated func waitUntilFirstCall() async -> Bool {
        await firstCallSignal.received()
    }
}

private actor RecordLossFailingEndpointLogStreamRecorder: EndpointLogStreamRecording {
    private var records = 0
    private var losses: [UInt64] = []
    private var lossAttempts = 0
    private var firstRecordCall = true
    private var firstRecordRelease: CheckedContinuation<Void, Never>?
    private let firstRecordSignal = DaemonTestSignal()

    func record(_ source: BrewMDMEndpointLogRecord) async throws {
        if firstRecordCall {
            firstRecordCall = false
            firstRecordSignal.send()
            await withCheckedContinuation { continuation in
                firstRecordRelease = continuation
            }
        }
        records += 1
    }

    func recordLoss(_ source: BrewMDMEndpointLogRecord) async throws {
        try await recordLoss(source, count: 1)
    }

    func recordLoss(_ source: BrewMDMEndpointLogRecord, count: UInt64) async throws {
        lossAttempts += 1
        if lossAttempts == 1 { throw EndpointLogStreamError.persistence }
        losses.append(count)
    }

    func snapshot() -> (records: Int, losses: [UInt64], lossAttempts: Int) {
        (records, losses, lossAttempts)
    }

    nonisolated func waitUntilFirstRecordCall() async -> Bool {
        await firstRecordSignal.received()
    }

    func releaseFirstRecord() {
        firstRecordRelease?.resume()
        firstRecordRelease = nil
    }
}
