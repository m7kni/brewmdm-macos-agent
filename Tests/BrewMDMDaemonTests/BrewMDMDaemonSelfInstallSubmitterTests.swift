import BrewMDMDeviceIdentity
import BrewMDMLogging
import BrewMDMProtocol
import BrewMDMReportingTransport
import BrewMDMXPC
import Foundation
import Testing

@testable import BrewMDMDaemon

@Suite("daemon catalogue authenticated transport")
struct BrewMDMDaemonSelfInstallSubmitterTests {
    @Test("uses the device session for browse, request, and normal-pipeline self-install")
    func sendsStrictCatalogueRequests() async throws {
        let operationID = "50000000-0000-4000-8000-000000000005"
        let transport = CatalogueTransportRecorder(
            selfInstallResponse: AgentHTTPResponse(
                statusCode: 201,
                retryAfter: nil,
                body: Data("""
                    {"schemaVersion":1,"status":"accepted","operationId":"\(operationID)"}
                    """.utf8)
            ),
            catalogueResponse: AgentHTTPResponse(
                statusCode: 200,
                retryAfter: nil,
                body: Self.snapshotPayload
            ),
            requestResponse: AgentHTTPResponse(
                statusCode: 201,
                retryAfter: nil,
                body: Self.requestPayload
            )
        )
        let credential = try DeviceSessionCredential(bytes: Data(0 ..< 32))
        let logger = EndpointLogRecorder()
        let submitter = BrewMDMDaemonSelfInstallSubmitter(logger: logger) {
            (transport as any AgentHTTPTransport, credential)
        }
        let localUser = BrewMDMLocalMacOSUser(uid: 502, auditSessionID: 77)
        let selfInstallRequestID = UUID(uuidString: "10000000-0000-4000-8000-000000000001")!
        let requestID = UUID(uuidString: "20000000-0000-4000-8000-000000000002")!

        #expect(await submitter.catalogue(for: localUser) == .available(Self.snapshotPayload))
        #expect(await submitter.submitCatalogueRequest(
            BrewMDMDaemonCatalogueRequestSubmission(
                requestIdentifier: requestID,
                packageKind: .formula,
                packageIdentity: "homebrew/core/tree",
                justification: "Needed for directory listings.",
                localUser: localUser
            )
        ) == .available(Self.requestPayload))
        #expect(await submitter.submitSelfInstall(
            BrewMDMDaemonSelfInstallSubmission(
                requestIdentifier: selfInstallRequestID,
                packageKind: .formula,
                packageIdentity: "homebrew/core/tree",
                localUser: localUser
            )
        ) == .accepted(operationIdentifier: UUID(uuidString: operationID)!))

        let calls = await transport.recordedCalls()
        #expect(calls.map(\.route) == [.catalogue, .request, .selfInstall])
        #expect(calls[0].idempotencyKey == nil)
        #expect(calls[1].idempotencyKey == requestID.uuidString.lowercased())
        #expect(calls[2].idempotencyKey == selfInstallRequestID.uuidString.lowercased())
        let expectedCatalogueBody = try Self.encoded([
            "localUser": [
                "auditSessionId": 77,
                "kind": "local-macos-user",
                "uid": 502,
            ],
            "schemaVersion": 1,
        ])
        let expectedRequestBody = try Self.encoded([
            "justification": "Needed for directory listings.",
            "localUser": [
                "auditSessionId": 77,
                "kind": "local-macos-user",
                "uid": 502,
            ],
            "package": ["identity": "homebrew/core/tree", "kind": "formula"],
            "schemaVersion": 1,
        ])
        let expectedSelfInstallBody = try Self.encoded([
            "localUser": [
                "auditSessionId": 77,
                "kind": "local-macos-user",
                "uid": 502,
            ],
            "package": ["identity": "homebrew/core/tree", "kind": "formula"],
            "schemaVersion": 1,
        ])
        #expect(calls[0].body == expectedCatalogueBody)
        #expect(calls[1].body == expectedRequestBody)
        #expect(calls[2].body == expectedSelfInstallBody)
        #expect(logger.records.map(\.event) == [
            .catalogueQuerySucceeded,
            .catalogueRequestSucceeded,
            .selfInstallRequestSucceeded,
        ])
    }

    @Test("fails closed on invalid local-user authority before transport")
    func rejectsInvalidDerivedLocalUser() async throws {
        let transport = CatalogueTransportRecorder(
            selfInstallResponse: Self.unusedResponse,
            catalogueResponse: Self.unusedResponse,
            requestResponse: Self.unusedResponse
        )
        let credential = try DeviceSessionCredential(bytes: Data(0 ..< 32))
        let logger = EndpointLogRecorder()
        let submitter = BrewMDMDaemonSelfInstallSubmitter(logger: logger) {
            (transport as any AgentHTTPTransport, credential)
        }
        let invalidUser = BrewMDMLocalMacOSUser(uid: 0, auditSessionID: -1)

        #expect(await submitter.catalogue(for: invalidUser) == .unavailable(.transportFailure))
        #expect(await submitter.submitSelfInstall(
            BrewMDMDaemonSelfInstallSubmission(
                requestIdentifier: UUID(),
                packageKind: .formula,
                packageIdentity: "homebrew/core/tree",
                localUser: invalidUser
            )
        ) == .unavailable)
        #expect(await transport.recordedCalls().isEmpty)
    }

    @Test("preserves an exact valid HTTP status when catalogue browsing fails")
    func preservesCatalogueHTTPStatus() async throws {
        let response = AgentHTTPResponse(statusCode: 503, retryAfter: nil, body: Data())
        let transport = CatalogueTransportRecorder(
            selfInstallResponse: response,
            catalogueResponse: response,
            requestResponse: response
        )
        let credential = try DeviceSessionCredential(bytes: Data(0 ..< 32))
        let logger = EndpointLogRecorder()
        let submitter = BrewMDMDaemonSelfInstallSubmitter(logger: logger) {
            (transport as any AgentHTTPTransport, credential)
        }

        #expect(await submitter.catalogue(
            for: BrewMDMLocalMacOSUser(uid: 502, auditSessionID: 77)
        ) == .unavailable(.httpStatus(503)))
        #expect(logger.records == [BrewMDMEndpointLogRecord(
            component: .daemon,
            event: .catalogueQueryFailed,
            cause: .httpStatus(503)
        )])
    }

    @Test("reports an invalid successful catalogue response without exposing its body")
    func reportsInvalidCatalogueResponse() async throws {
        let response = AgentHTTPResponse(statusCode: 200, retryAfter: nil, body: Data())
        let transport = CatalogueTransportRecorder(
            selfInstallResponse: response,
            catalogueResponse: response,
            requestResponse: response
        )
        let credential = try DeviceSessionCredential(bytes: Data(0 ..< 32))
        let submitter = BrewMDMDaemonSelfInstallSubmitter {
            (transport as any AgentHTTPTransport, credential)
        }

        #expect(await submitter.catalogue(
            for: BrewMDMLocalMacOSUser(uid: 502, auditSessionID: 77)
        ) == .unavailable(.invalidResponse))
    }

    @Test("maps every catalogue transport error to its closed log cause")
    func mapsCatalogueTransportErrors() async throws {
        let cases: [(AgentHTTPTransportError, BrewMDMEndpointLogCause)] = [
            (.invalidOrigin, .invalidOrigin),
            (.invalidRequest, .invalidRequest),
            (.requestTooLarge, .requestTooLarge),
            (.responseTooLarge, .responseTooLarge),
            (.invalidResponse, .invalidResponse),
            (.transportFailed, .transportFailure),
            (.cancelled, .cancelled),
        ]
        let credential = try DeviceSessionCredential(bytes: Data(0 ..< 32))

        for (error, cause) in cases {
            let transport = CatalogueTransportRecorder(
                selfInstallResponse: Self.unusedResponse,
                catalogueResponse: Self.unusedResponse,
                requestResponse: Self.unusedResponse,
                catalogueError: error
            )
            let logger = EndpointLogRecorder()
            let submitter = BrewMDMDaemonSelfInstallSubmitter(logger: logger) {
                (transport as any AgentHTTPTransport, credential)
            }

            #expect(await submitter.catalogue(
                for: BrewMDMLocalMacOSUser(uid: 502, auditSessionID: 77)
            ) == .unavailable(.transportFailure))
            #expect(logger.records == [BrewMDMEndpointLogRecord(
                component: .daemon,
                event: .catalogueQueryFailed,
                cause: cause
            )])
        }
    }

    @Test("distinguishes catalogue request HTTP failures from malformed accepted bodies")
    func distinguishesCatalogueRequestFailures() async throws {
        let credential = try DeviceSessionCredential(bytes: Data(0 ..< 32))
        let submission = BrewMDMDaemonCatalogueRequestSubmission(
            requestIdentifier: UUID(uuidString: "20000000-0000-4000-8000-000000000002")!,
            packageKind: .formula,
            packageIdentity: "homebrew/core/tree",
            justification: "Needed for directory listings.",
            localUser: BrewMDMLocalMacOSUser(uid: 502, auditSessionID: 77)
        )
        let malformedAcceptedTransport = CatalogueTransportRecorder(
            selfInstallResponse: Self.unusedResponse,
            catalogueResponse: Self.unusedResponse,
            requestResponse: AgentHTTPResponse(statusCode: 201, retryAfter: nil, body: Data())
        )
        let malformedAcceptedLogger = EndpointLogRecorder()
        let malformedAcceptedSubmitter = BrewMDMDaemonSelfInstallSubmitter(logger: malformedAcceptedLogger) {
            (malformedAcceptedTransport as any AgentHTTPTransport, credential)
        }

        #expect(await malformedAcceptedSubmitter.submitCatalogueRequest(submission)
            == .unavailable(.invalidResponse))
        #expect(malformedAcceptedLogger.records == [BrewMDMEndpointLogRecord(
            component: .daemon,
            event: .catalogueRequestFailed,
            cause: .invalidResponse
        )])

        let rejectedTransport = CatalogueTransportRecorder(
            selfInstallResponse: Self.unusedResponse,
            catalogueResponse: Self.unusedResponse,
            requestResponse: AgentHTTPResponse(statusCode: 503, retryAfter: nil, body: Data())
        )
        let rejectedLogger = EndpointLogRecorder()
        let rejectedSubmitter = BrewMDMDaemonSelfInstallSubmitter(logger: rejectedLogger) {
            (rejectedTransport as any AgentHTTPTransport, credential)
        }

        #expect(await rejectedSubmitter.submitCatalogueRequest(submission)
            == .unavailable(.httpStatus(503)))
        #expect(rejectedLogger.records == [BrewMDMEndpointLogRecord(
            component: .daemon,
            event: .catalogueRequestFailed,
            cause: .httpStatus(503)
        )])
    }

    @Test("managed search and continuation use the device user; an exact request replays without changing its selection")
    func managedSearchPageAndReplay() async throws {
        let cursor = "012345678901234567890123456789012345678901234567890123456789abcdeQ"
        let row = """
            {"itemId":"11111111-1111-4111-8111-111111111111","displayName":"Synthetic Utility",
             "offerId":"22222222-2222-4222-8222-222222222222","revisionId":"33333333-3333-4333-8333-333333333333",
             "targetVersion":"2.1","approval":"required","requestAvailable":true,"request":null,
             "category":"Productivity"}
            """
        let first = Data("{\"schemaVersion\":2,\"items\":[\(row)],\"nextCursor\":\"\(cursor)\"}".utf8)
        let last = Data("""
            {"schemaVersion":2,"items":[],"nextCursor":null}
            """.utf8)
        let result = Data("""
            {"schemaVersion":1,"request":{"id":"44444444-4444-4444-8444-444444444444",
              "source":"signed-package","itemId":"11111111-1111-4111-8111-111111111111",
              "offerId":"22222222-2222-4222-8222-222222222222","revisionId":"33333333-3333-4333-8333-333333333333",
              "targetVersion":"2.1","state":"awaiting-approval","reason":null,
              "requestedAt":"2026-01-01T12:30:00Z","stateAt":"2026-01-01T12:30:00Z"}}
            """.utf8)
        let transport = CatalogueTransportRecorder(
            selfInstallResponse: Self.unusedResponse, catalogueResponse: Self.unusedResponse, requestResponse: Self.unusedResponse,
            managedQueryResponses: [Self.jsonResponse(200, first), Self.jsonResponse(200, last)],
            managedRequestResponses: [Self.jsonResponse(201, result), Self.jsonResponse(200, result), Self.jsonResponse(200, result)]
        )
        let credential = try DeviceSessionCredential(bytes: Data(0 ..< 32))
        let submitter = BrewMDMDaemonSelfInstallSubmitter { (transport, credential) }
        let user = BrewMDMLocalMacOSUser(uid: 502, auditSessionID: 77)
        let query = try BrewMDMManagedCatalogueQuery(
            search: " Synthetic ", category: "Productivity", cursor: nil, version: .packages)
        let firstResult = await submitter.managedCatalogue(query, for: user)
        try #require(firstResult == .available(first))
        let page = try BrewMDMManagedCataloguePayload.page(first, for: query)
        #expect(page.nextCursor == cursor)
        let next = try BrewMDMManagedCatalogueQuery(
            search: "Synthetic", category: "Productivity", cursor: page.nextCursor, version: .packages)
        #expect(await submitter.managedCatalogue(next, for: user) == .available(last))

        let selection = try BrewMDMManagedCatalogueSelection(#require(page.items.first))
        let key = UUID()
        #expect(await submitter.requestManagedPackage(selection, key: key, for: user) == .available(result))
        #expect(await submitter.requestManagedPackage(selection, key: key, for: user) == .available(result))
        let stale = try BrewMDMManagedCatalogueSelection(
            itemID: selection.itemID, offerID: selection.offerID,
            revisionID: "55555555-5555-4555-8555-555555555555", targetVersion: selection.targetVersion
        )
        #expect(await submitter.requestManagedPackage(stale, key: UUID(), for: user) == .unavailable(.invalidResponse))
        try await Self.checkManagedCalls(transport, cursor: cursor, key: key)
    }

    private static func checkManagedCalls(_ transport: CatalogueTransportRecorder, cursor: String, key: UUID) async throws {
        let calls = await transport.recordedCalls()
        #expect(calls.map(\.route) == [.managedQuery, .managedQuery, .managedRequest, .managedRequest, .managedRequest])
        try #require(calls.count == 5)
        let localUser: [String: Any] = ["kind": "local-macos-user", "uid": 502, "auditSessionId": 77]
        let first = try encoded([
            "schemaVersion": 2, "localUser": localUser, "search": "Synthetic", "category": "Productivity",
        ])
        let second = try encoded([
            "schemaVersion": 2, "localUser": localUser, "search": "Synthetic", "category": "Productivity", "cursor": cursor,
        ])
        let submission = try encoded([
            "schemaVersion": 1, "localUser": localUser, "source": "signed-package",
            "itemId": "11111111-1111-4111-8111-111111111111", "offerId": "22222222-2222-4222-8222-222222222222",
            "revisionId": "33333333-3333-4333-8333-333333333333",
        ])
        #expect(calls[0].body == first)
        #expect(calls[1].body == second)
        #expect(calls[2].body == submission)
        #expect(calls[3] == calls[2])
        #expect(calls[2].idempotencyKey == key.uuidString.lowercased())
    }

    private struct StoreBrowseCase {
        let query: BrewMDMManagedCatalogueQuery
        let responses: [AgentHTTPResponse]
        let versions: [Int]
        let expected: BrewMDMDaemonCataloguePayloadResult

        init(
            _ query: BrewMDMManagedCatalogueQuery, _ responses: [AgentHTTPResponse], _ versions: [Int],
            _ expected: BrewMDMDaemonCataloguePayloadResult
        ) {
            self.query = query
            self.responses = responses
            self.versions = versions
            self.expected = expected
        }
    }

    @Test("a browse asks for install state, then App Store items, then packages, only while the server refuses")
    func managedStoreBrowseFallsBack() async throws {
        let installs = Data(#"{"schemaVersion":4,"items":[],"storeItems":[],"nextCursor":null}"#.utf8)
        let both = Data(#"{"schemaVersion":3,"items":[],"storeItems":[],"nextCursor":null}"#.utf8)
        let packages = Data(#"{"schemaVersion":2,"items":[],"nextCursor":null}"#.utf8)
        let cursor = "012345678901234567890123456789012345678901234567890123456789abcdeQ"
        let first = try BrewMDMManagedCatalogueQuery(search: "Synthetic", cursor: nil)
        let later = try BrewMDMManagedCatalogueQuery(search: "Synthetic", cursor: cursor)
        let cases: [StoreBrowseCase] = [
            .init(first, [Self.jsonResponse(200, installs)], [4], .available(installs)),
            .init(first, [Self.jsonResponse(400, Data()), Self.jsonResponse(200, both)], [4, 3], .available(both)),
            .init(
                first, [Self.jsonResponse(400, Data()), Self.jsonResponse(400, Data()), Self.jsonResponse(200, packages)],
                [4, 3, 2], .available(packages)),
            .init(
                first, [Self.jsonResponse(400, Data()), Self.jsonResponse(400, Data()), Self.jsonResponse(400, Data())],
                [4, 3, 2], .unavailable(.httpStatus(400))),
            .init(later, [Self.jsonResponse(400, Data())], [4], .unavailable(.httpStatus(400))),
            .init(first, [Self.jsonResponse(503, Data())], [4], .unavailable(.httpStatus(503))),
            .init(first, [Self.jsonResponse(403, Data())], [4], .denied),
            // A server answers in the version it was asked for.
            .init(first, [Self.jsonResponse(200, both)], [4], .unavailable(.invalidResponse)),
        ]
        for browse in cases {
            let transport = CatalogueTransportRecorder(
                selfInstallResponse: Self.unusedResponse, catalogueResponse: Self.unusedResponse,
                requestResponse: Self.unusedResponse, managedQueryResponses: browse.responses
            )
            let credential = try DeviceSessionCredential(bytes: Data(0 ..< 32))
            let submitter = BrewMDMDaemonSelfInstallSubmitter { (transport, credential) }
            let result = await submitter.managedCatalogue(browse.query, for: .init(uid: 502, auditSessionID: 77))
            #expect(result == browse.expected)
            var sent: [Int] = []
            for call in await transport.recordedCalls() {
                let object = try JSONSerialization.jsonObject(with: call.body)
                let body = try #require(object as? [String: Any])
                sent.append(try #require(body["schemaVersion"] as? Int))
            }
            #expect(sent == browse.versions)
        }
    }

    @Test("a store request carries the item, offer, device user and key, and only its own answer is accepted")
    func managedStoreRequest() async throws {
        let result = Data("""
            {"schemaVersion":3,"request":{"id":"44444444-4444-4444-8444-444444444444","source":"licensed-store",
              "itemId":"11111111-1111-4111-8111-111111111111","offerId":"22222222-2222-4222-8222-222222222222",
              "appStoreId":"1234567890","state":"awaiting-licence","reason":null,
              "requestedAt":"2026-01-01T12:30:00Z","stateAt":"2026-01-01T12:30:00Z"}}
            """.utf8)
        let transport = CatalogueTransportRecorder(
            selfInstallResponse: Self.unusedResponse, catalogueResponse: Self.unusedResponse, requestResponse: Self.unusedResponse,
            managedRequestResponses: [
                Self.jsonResponse(201, result), Self.jsonResponse(200, result), Self.jsonResponse(200, result),
                Self.jsonResponse(409, Data()),
            ]
        )
        let credential = try DeviceSessionCredential(bytes: Data(0 ..< 32))
        let submitter = BrewMDMDaemonSelfInstallSubmitter { (transport, credential) }
        let user = BrewMDMLocalMacOSUser(uid: 502, auditSessionID: 77)
        let selection = try BrewMDMManagedCatalogueStoreSelection(
            itemID: "11111111-1111-4111-8111-111111111111", offerID: "22222222-2222-4222-8222-222222222222",
            appStoreID: "1234567890"
        )
        let other = try BrewMDMManagedCatalogueStoreSelection(
            itemID: selection.itemID, offerID: "55555555-5555-4555-8555-555555555555", appStoreID: selection.appStoreID
        )
        let key = UUID()
        #expect(await submitter.requestManagedStoreApp(selection, key: key, for: user) == .available(result))
        #expect(await submitter.requestManagedStoreApp(selection, key: key, for: user) == .available(result))
        #expect(await submitter.requestManagedStoreApp(other, key: UUID(), for: user) == .unavailable(.invalidResponse))
        #expect(await submitter.requestManagedStoreApp(selection, key: UUID(), for: user) == .unavailable(.httpStatus(409)))
        let calls = await transport.recordedCalls()
        try #require(calls.count == 4)
        let expected = try Self.encoded([
            "schemaVersion": 3, "source": "licensed-store", "itemId": selection.itemID, "offerId": selection.offerID,
            "localUser": ["kind": "local-macos-user", "uid": 502, "auditSessionId": 77] as [String: Any],
        ])
        #expect(calls[0] == .init(route: .managedRequest, body: expected, idempotencyKey: key.uuidString.lowercased()))
        #expect(calls[1] == calls[0])
    }

    private static func jsonResponse(_ code: Int, _ body: Data) -> AgentHTTPResponse {
        .init(statusCode: code, retryAfter: nil, body: body, contentType: "application/json")
    }

    private static let unusedResponse = AgentHTTPResponse(
        statusCode: 500,
        retryAfter: nil,
        body: Data()
    )

    private static let requestObject = """
        {
          "requestId":"30000000-0000-4000-8000-000000000003",
          "kind":"formula",
          "identity":"homebrew/core/tree",
          "creator":{
            "kind":"device-self-service",
            "deviceId":"40000000-0000-4000-8000-000000000004",
            "localUser":{"kind":"local-macos-user","uid":502,"auditSessionId":77}
          },
          "justification":"Needed for directory listings.",
          "state":"pending",
          "createdAt":1700000000,
          "stateChangedAt":1700000000,
          "stateChangedByUserId":null,
          "rejectionReason":null,
          "proposedPolicyRevisionId":null
        }
        """

    private static let snapshotPayload = Data("""
        {
          "schemaVersion":1,
          "entries":[{
            "identity":"homebrew/core/tree",
            "kind":"formula",
            "displayName":"tree",
            "description":null,
            "homepage":null,
            "availableVersion":"2.2.1",
            "required":false,
            "selfInstallable":true,
            "selfInstallUnavailableReason":null
          }],
          "requests":[\(requestObject)],
          "limits":{
            "justificationUtf8BytesMaximum":\(CatalogueLimitsV1.justificationUtf8BytesMaximum)
          }
        }
        """.utf8)

    private static let requestPayload = Data("""
        {"schemaVersion":1,"request":\(requestObject)}
        """.utf8)

    private static func encoded(_ value: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    }
}

private actor CatalogueTransportRecorder: AgentHTTPTransport {
    private let selfInstallResponse: AgentHTTPResponse
    private let catalogueResponse: AgentHTTPResponse
    private let requestResponse: AgentHTTPResponse
    private let catalogueError: AgentHTTPTransportError?
    private var calls: [CatalogueTransportCall] = []
    private var managedQueryResponses: [AgentHTTPResponse]
    private var managedRequestResponses: [AgentHTTPResponse]

    init(
        selfInstallResponse: AgentHTTPResponse,
        catalogueResponse: AgentHTTPResponse,
        requestResponse: AgentHTTPResponse,
        catalogueError: AgentHTTPTransportError? = nil,
        managedQueryResponses: [AgentHTTPResponse] = [],
        managedRequestResponses: [AgentHTTPResponse] = []
    ) {
        self.selfInstallResponse = selfInstallResponse
        self.catalogueResponse = catalogueResponse
        self.requestResponse = requestResponse
        self.catalogueError = catalogueError
        self.managedQueryResponses = managedQueryResponses
        self.managedRequestResponses = managedRequestResponses
    }

    func challenge(body _: Data) async throws -> AgentHTTPResponse {
        throw AgentHTTPTransportError.invalidRequest
    }

    func session(
        body _: Data,
        idempotencyKey _: String
    ) async throws -> AgentHTTPResponse {
        throw AgentHTTPTransportError.invalidRequest
    }

    func inventory(
        body _: Data,
        credential _: DeviceSessionCredential
    ) async throws -> AgentHTTPResponse {
        throw AgentHTTPTransportError.invalidRequest
    }

    func catalogueSelfInstall(
        body: Data,
        idempotencyKey: String,
        credential _: DeviceSessionCredential
    ) async throws -> AgentHTTPResponse {
        calls.append(CatalogueTransportCall(
            route: .selfInstall,
            body: body,
            idempotencyKey: idempotencyKey
        ))
        return selfInstallResponse
    }

    func catalogue(
        body: Data,
        credential _: DeviceSessionCredential
    ) async throws -> AgentHTTPResponse {
        calls.append(CatalogueTransportCall(
            route: .catalogue,
            body: body,
            idempotencyKey: nil
        ))
        if let catalogueError { throw catalogueError }
        return catalogueResponse
    }

    func catalogueRequest(
        body: Data,
        idempotencyKey: String,
        credential _: DeviceSessionCredential
    ) async throws -> AgentHTTPResponse {
        calls.append(CatalogueTransportCall(
            route: .request,
            body: body,
            idempotencyKey: idempotencyKey
        ))
        return requestResponse
    }

    func managedCatalogueQuery(body: Data, credential _: DeviceSessionCredential) async throws -> AgentHTTPResponse {
        calls.append(.init(route: .managedQuery, body: body, idempotencyKey: nil))
        guard !managedQueryResponses.isEmpty else { throw AgentHTTPTransportError.invalidRequest }
        return managedQueryResponses.removeFirst()
    }

    func managedCatalogueRequest(
        body: Data, idempotencyKey: String, credential _: DeviceSessionCredential
    ) async throws -> AgentHTTPResponse {
        calls.append(.init(route: .managedRequest, body: body, idempotencyKey: idempotencyKey))
        guard !managedRequestResponses.isEmpty else { throw AgentHTTPTransportError.invalidRequest }
        return managedRequestResponses.removeFirst()
    }

    func recordedCalls() -> [CatalogueTransportCall] { calls }
}

private struct CatalogueTransportCall: Equatable, Sendable {
    enum Route: Equatable, Sendable {
        case catalogue
        case request
        case selfInstall
        case managedQuery
        case managedRequest
    }

    let route: Route
    let body: Data
    let idempotencyKey: String?
}
