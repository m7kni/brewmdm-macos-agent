import BrewMDMDeviceIdentity
import BrewMDMProtocol
import Foundation
import Testing
@testable import BrewMDMReportingTransport

@Suite("Homebrew inventory report client")
struct HomebrewInventoryReportClientTests {
    @Test("collection cancellation is surfaced before session acquisition or upload")
    func collectionCancellationIsSurfaced() async {
        let sessions = ReportTestSessions()
        let transport = ReportTestTransport(inventoryResults: [])
        let client = HomebrewInventoryReportClient(
            collect: { throw CancellationError() },
            sessionAcquirer: sessions,
            transport: transport,
            sleep: { _ in }
        )

        await #expect(throws: HomebrewInventoryReportError.cancelled) {
            _ = try await client.report()
        }
        #expect(await sessions.count == 0)
        #expect(await transport.inventoryBodies.isEmpty)
    }

    @Test("collects and verifies once then retries the exact retained bytes")
    func retainsExactBytesAcrossRetry() async throws {
        let collection = ReportTestCollection(snapshot: try reportSnapshot())
        let sessions = ReportTestSessions()
        let transport = ReportTestTransport(
            inventoryResults: [
                .failure(AgentHTTPTransportError.transportFailed),
                .success(AgentHTTPResponse(statusCode: 200, retryAfter: nil, body: try committedResponse())),
            ]
        )
        let sleeps = ReportTestSleeps()
        let client = HomebrewInventoryReportClient(
            collect: { await collection.collect() },
            sessionAcquirer: sessions,
            transport: transport,
            retryPolicy: ReportingRetryPolicy(
                now: { Date(timeIntervalSince1970: 1_785_744_000) },
                random: { 0.5 }
            ),
            sleep: { delay in await sleeps.record(delay) }
        )

        let result = try await client.report()

        #expect(result.status == .committed)
        #expect(result.receipt.id == "123e4567-e89b-42d3-a456-426614174001")
        #expect(await collection.count == 1)
        #expect(await sessions.count == 1)
        #expect(await transport.inventoryBodies.count == 2)
        #expect(await transport.inventoryBodies[0] == transport.inventoryBodies[1])
        #expect(await sleeps.values == [2.5])
    }

    @Test("reacquires once after an upload 401 without recollecting or changing bytes")
    func reacquiresOnceAfterUnauthorized() async throws {
        let collection = ReportTestCollection(snapshot: try reportSnapshot())
        let sessions = ReportTestSessions()
        let transport = ReportTestTransport(
            inventoryResults: [
                .success(AgentHTTPResponse(statusCode: 401, retryAfter: nil, body: Data())),
                .success(AgentHTTPResponse(statusCode: 200, retryAfter: nil, body: try replayedResponse())),
            ]
        )
        let client = HomebrewInventoryReportClient(
            collect: { await collection.collect() },
            sessionAcquirer: sessions,
            transport: transport,
            sleep: { _ in }
        )

        let result = try await client.report()

        #expect(result.status == .replayed)
        #expect(await collection.count == 1)
        #expect(await sessions.count == 2)
        #expect(await sessions.invalidationCount == 1)
        #expect(await transport.inventoryBodies.count == 2)
        #expect(await transport.inventoryBodies[0] == transport.inventoryBodies[1])
    }

    @Test("counts every ambiguous upload against the five attempt budget")
    func uploadAttemptBudget() async throws {
        let collection = ReportTestCollection(snapshot: try reportSnapshot())
        let sessions = ReportTestSessions()
        let transport = ReportTestTransport(
            inventoryResults: Array(
                repeating: .failure(AgentHTTPTransportError.transportFailed),
                count: 5
            )
        )
        let sleeps = ReportTestSleeps()
        let client = HomebrewInventoryReportClient(
            collect: { await collection.collect() },
            sessionAcquirer: sessions,
            transport: transport,
            sleep: { delay in await sleeps.record(delay) }
        )

        await #expect(throws: HomebrewInventoryReportError.unavailable) {
            _ = try await client.report()
        }
        #expect(await collection.count == 1)
        #expect(await sessions.count == 1)
        let bodies = await transport.inventoryBodies
        let delays = await sleeps.values
        #expect(bodies.count == 5)
        #expect(delays.count == 4)
    }

    @Test("rejects a success receipt with unknown or missing fields")
    func strictReceipt() async throws {
        let malformed = try JSONSerialization.data(
            withJSONObject: [
                "status": "committed",
                "receipt": [
                    "id": "123e4567-e89b-42d3-a456-426614174001",
                    "unexpected": true,
                ],
            ],
            options: [.sortedKeys]
        )
        let client = HomebrewInventoryReportClient(
            collect: { try reportSnapshot() },
            sessionAcquirer: ReportTestSessions(),
            transport: ReportTestTransport(
                inventoryResults: [
                    .success(AgentHTTPResponse(statusCode: 200, retryAfter: nil, body: malformed)),
                ]
            ),
            sleep: { _ in }
        )

        await #expect(throws: HomebrewInventoryReportError.terminal) {
            _ = try await client.report()
        }

        let duplicate = Data(
            #"{"status":"committed","receipt":{"id":"123e4567-e89b-42d3-a456-426614174001","id":"123e4567-e89b-42d3-a456-426614174001","collectedAt":"2026-08-03T08:00:00.000Z","acceptedAt":"2026-08-03T08:00:01.000Z","becameCurrent":true}}"#.utf8
        )
        let duplicateClient = HomebrewInventoryReportClient(
            collect: { try reportSnapshot() },
            sessionAcquirer: ReportTestSessions(),
            transport: ReportTestTransport(
                inventoryResults: [
                    .success(AgentHTTPResponse(statusCode: 200, retryAfter: nil, body: duplicate)),
                ]
            ),
            sleep: { _ in }
        )
        await #expect(throws: HomebrewInventoryReportError.terminal) {
            _ = try await duplicateClient.report()
        }
    }

    @Test("preserves genuine JSON booleans in the receipt", arguments: [false, true])
    func receiptBooleanFlag(_ flag: Bool) async throws {
        let client = try clientWithReceipt(committedResponse(becameCurrent: flag))
        let result = try await client.report()
        #expect(result.receipt.becameCurrent == flag)
    }

    @Test("rejects numeric becameCurrent as terminal", arguments: [0, 1])
    func receiptNumericFlag(_ flag: Int) async throws {
        let client = try clientWithReceipt(committedResponse(becameCurrent: flag))
        await #expect(throws: HomebrewInventoryReportError.terminal, "Numeric becameCurrent must be terminal") {
            _ = try await client.report()
        }
    }

    @Test("rejects impossible receipt calendar dates", arguments: ["collectedAt", "acceptedAt"])
    func receiptImpossibleDate(_ field: String) async throws {
        let impossible = "2026-02-30T08:00:00.000Z"
        let client = try clientWithReceipt(committedResponse(
            collectedAt: field == "collectedAt" ? impossible : "2026-08-03T08:00:00Z",
            acceptedAt: field == "acceptedAt" ? impossible : "2026-08-03T08:00:01.123456Z"
        ))
        await #expect(throws: HomebrewInventoryReportError.terminal, "Impossible receipt dates must be terminal") {
            _ = try await client.report()
        }
    }

    @Test("rejects an over-nested inventory receipt as terminal")
    func receiptOverNested() async throws {
        let nested = (0..<24).reduce(true as Any) { value, _ in [value] }
        let client = try clientWithReceipt(committedResponse(becameCurrent: nested))
        await #expect(throws: HomebrewInventoryReportError.terminal) {
            _ = try await client.report()
        }
    }

    @Test("counts containers for depth and containers and values for the node budget")
    func receiptPreflightBounds() throws {
        func validate(_ json: String) throws {
            try HomebrewInventoryReceiptJSONPreflight.validate(
                Data(json.utf8),
                maximumNestingDepth: 2,
                maximumNodes: 4
            )
        }

        try validate(#"{"a":[0,0]}"#)
        #expect(throws: HomebrewInventoryReportError.terminal) {
            try validate(#"{"a":[[0]]}"#)
        }
        #expect(throws: HomebrewInventoryReportError.terminal) {
            try validate(#"{"a":[0,0,0]}"#)
        }
    }

    @Test("retries bounded session acquisition and upload 503 using Retry-After")
    func retriesAcquisitionAndServiceUnavailable() async throws {
        let credential = try DeviceSessionCredential(bytes: Data(0 ..< 32))
        let sessions = ReportTestRetryingSessions(
            results: [
                .failure(.retryable(
                    retryAfter: DeviceSessionRetryAfter(delaySeconds: 600)
                )),
                .success(credential),
            ]
        )
        let transport = ReportTestTransport(
            inventoryResults: [
                .success(AgentHTTPResponse(statusCode: 503, retryAfter: "600", body: Data())),
                .success(AgentHTTPResponse(statusCode: 200, retryAfter: nil, body: try committedResponse())),
            ]
        )
        let sleeps = ReportTestSleeps()
        let client = HomebrewInventoryReportClient(
            collect: { try reportSnapshot() },
            sessionAcquirer: sessions,
            transport: transport,
            retryPolicy: ReportingRetryPolicy(
                now: { Date(timeIntervalSince1970: 1_785_744_000) },
                random: { 0 }
            ),
            sleep: { delay in await sleeps.record(delay) }
        )

        _ = try await client.report()

        #expect(await sessions.count == 2)
        let bodies = await transport.inventoryBodies
        let delays = await sleeps.values
        #expect(bodies.count == 2)
        #expect(delays == [600, 600])
    }

    @Test("a gateway failure retries the exact retained bytes with backoff", arguments: [502, 504])
    func gatewayFailureRetriesInventory(_ status: Int) async throws {
        let transport = ReportTestTransport(
            inventoryResults: [
                .success(AgentHTTPResponse(statusCode: status, retryAfter: nil, body: Data())),
                .success(AgentHTTPResponse(statusCode: 200, retryAfter: nil, body: try replayedResponse())),
            ]
        )
        let sleeps = ReportTestSleeps()
        let client = HomebrewInventoryReportClient(
            collect: { try reportSnapshot() },
            sessionAcquirer: ReportTestSessions(),
            transport: transport,
            retryPolicy: ReportingRetryPolicy(random: { 0.5 }),
            sleep: { delay in await sleeps.record(delay) }
        )

        let result = try await client.report()

        #expect(result.status == .replayed)
        let bodies = await transport.inventoryBodies
        try #require(bodies.count == 2)
        #expect(bodies[0] == bodies[1])
        #expect(await sleeps.values == [2.5])
    }

    @Test("repeated gateway failures stop at the five attempt budget", arguments: [502, 504])
    func gatewayFailureInventoryBudget(_ status: Int) async throws {
        let transport = ReportTestTransport(
            inventoryResults: Array(
                repeating: .success(AgentHTTPResponse(statusCode: status, retryAfter: nil, body: Data())),
                count: 5
            )
        )
        let sleeps = ReportTestSleeps()
        let client = HomebrewInventoryReportClient(
            collect: { try reportSnapshot() },
            sessionAcquirer: ReportTestSessions(),
            transport: transport,
            sleep: { delay in await sleeps.record(delay) }
        )

        await #expect(throws: HomebrewInventoryReportError.unavailable) {
            _ = try await client.report()
        }
        #expect(await transport.inventoryBodies.count == 5)
        #expect(await sleeps.values.count == 4)
    }

    @Test("non-ambiguous transport failures are terminal fixed errors")
    func terminalTransportFailure() async throws {
        let client = HomebrewInventoryReportClient(
            collect: { try reportSnapshot() },
            sessionAcquirer: ReportTestSessions(),
            transport: ReportTestTransport(
                inventoryResults: [.failure(AgentHTTPTransportError.invalidRequest)]
            ),
            sleep: { _ in }
        )

        await #expect(throws: HomebrewInventoryReportError.terminal) {
            _ = try await client.report()
        }
    }

    @Test("a second upload unauthorized response is terminal")
    func secondUnauthorizedIsTerminal() async throws {
        let sessions = ReportTestSessions()
        let transport = ReportTestTransport(
            inventoryResults: [
                .success(AgentHTTPResponse(statusCode: 401, retryAfter: nil, body: Data())),
                .success(AgentHTTPResponse(statusCode: 401, retryAfter: nil, body: Data())),
            ]
        )
        let client = HomebrewInventoryReportClient(
            collect: { try reportSnapshot() },
            sessionAcquirer: sessions,
            transport: transport,
            sleep: { _ in }
        )

        await #expect(throws: HomebrewInventoryReportError.terminal) {
            _ = try await client.report()
        }
        #expect(await sessions.count == 2)
        #expect(await sessions.invalidationCount == 2)
        #expect(await transport.inventoryBodies.count == 2)
    }

}

private actor ReportTestCollection {
    private let snapshot: HomebrewInventorySnapshotV2
    private(set) var count = 0

    init(snapshot: HomebrewInventorySnapshotV2) {
        self.snapshot = snapshot
    }

    func collect() -> HomebrewInventorySnapshotV2 {
        count += 1
        return snapshot
    }
}

private actor ReportTestSessions: DeviceSessionAcquiring {
    private let credential = try! DeviceSessionCredential(bytes: Data(0 ..< 32))
    private(set) var count = 0
    private(set) var invalidationCount = 0

    func acquireSession() -> DeviceSessionCredential {
        count += 1
        return credential
    }

    func invalidateSession(rejectedCredential: DeviceSessionCredential) {
        #expect(rejectedCredential === credential)
        invalidationCount += 1
    }
}

private actor ReportTestRetryingSessions: DeviceSessionAcquiring {
    private var results: [Result<DeviceSessionCredential, DeviceSessionAcquisitionError>]
    private(set) var count = 0

    init(results: [Result<DeviceSessionCredential, DeviceSessionAcquisitionError>]) {
        self.results = results
    }

    func acquireSession() throws -> DeviceSessionCredential {
        count += 1
        return try results.removeFirst().get()
    }
}

private actor ReportTestTransport: AgentHTTPTransport {
    private var inventoryResults: [Result<AgentHTTPResponse, any Error>]
    private(set) var inventoryBodies: [Data] = []

    init(inventoryResults: [Result<AgentHTTPResponse, any Error>]) {
        self.inventoryResults = inventoryResults
    }

    func challenge(body: Data) async throws -> AgentHTTPResponse {
        throw AgentHTTPTransportError.invalidRequest
    }

    func session(body: Data, idempotencyKey: String) async throws -> AgentHTTPResponse {
        throw AgentHTTPTransportError.invalidRequest
    }

    func inventory(
        body: Data,
        credential: DeviceSessionCredential
    ) throws -> AgentHTTPResponse {
        inventoryBodies.append(body)
        return try inventoryResults.removeFirst().get()
    }
}

private actor ReportTestSleeps {
    private(set) var values: [TimeInterval] = []

    func record(_ value: TimeInterval) {
        values.append(value)
    }
}

private func reportSnapshot() throws -> HomebrewInventorySnapshotV2 {
    let installed = HomebrewInventoryContentV1(
        hashRevision: HomebrewInventoryProtocolV1.contentHashRevision,
        sourceFormat: HomebrewInventoryProtocolV1.sourceFormat,
        formulae: [],
        casks: []
    )
    let content = HomebrewInventoryContentV2(
        hashRevision: HomebrewInventoryProtocolV2.contentHashRevision,
        installed: installed,
        outdated: .init(
            sourceFormat: HomebrewInventoryProtocolV2.outdatedSourceFormat,
            formulae: [],
            casks: []
        ),
        catalogueMetadata: []
    )
    return HomebrewInventorySnapshotV2(
        collectedAt: "2026-08-03T08:00:00.000Z",
        agentVersion: "1.0.0",
        endpointUpdateVariant: .production,
        sourceVersions: .init(homebrewVersion: "6.0.14", workbrewVersion: nil),
        content: content,
        contentHash: try HomebrewInventoryConformance.contentHash(for: content)
    )
}

private func clientWithReceipt(_ body: Data) -> HomebrewInventoryReportClient {
    HomebrewInventoryReportClient(
        collect: { try reportSnapshot() },
        sessionAcquirer: ReportTestSessions(),
        transport: ReportTestTransport(inventoryResults: [
            .success(AgentHTTPResponse(statusCode: 200, retryAfter: nil, body: body)),
        ]),
        sleep: { _ in }
    )
}

private func committedResponse(
    collectedAt: String = "2026-08-03T08:00:00Z",
    acceptedAt: String = "2026-08-03T08:00:01.123456Z",
    becameCurrent: Any = true
) throws -> Data {
    try JSONSerialization.data(
        withJSONObject: [
            "status": "committed",
            "receipt": [
                "id": "123e4567-e89b-42d3-a456-426614174001",
                "collectedAt": collectedAt,
                "acceptedAt": acceptedAt,
                "becameCurrent": becameCurrent,
            ],
        ],
        options: [.sortedKeys]
    )
}

private func replayedResponse() throws -> Data {
    try JSONSerialization.data(
        withJSONObject: [
            "status": "replayed",
            "receipt": [
                "id": "123e4567-e89b-42d3-a456-426614174001",
                "collectedAt": "2026-08-03T08:00:00.000Z",
                "acceptedAt": "2026-08-03T08:00:01.000Z",
                "becameCurrent": true,
            ],
        ],
        options: [.sortedKeys]
    )
}
