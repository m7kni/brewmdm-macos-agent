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

    init(
        selfInstallResponse: AgentHTTPResponse,
        catalogueResponse: AgentHTTPResponse,
        requestResponse: AgentHTTPResponse,
        catalogueError: AgentHTTPTransportError? = nil
    ) {
        self.selfInstallResponse = selfInstallResponse
        self.catalogueResponse = catalogueResponse
        self.requestResponse = requestResponse
        self.catalogueError = catalogueError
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

    func recordedCalls() -> [CatalogueTransportCall] { calls }
}

private struct CatalogueTransportCall: Equatable, Sendable {
    enum Route: Equatable, Sendable {
        case catalogue
        case request
        case selfInstall
    }

    let route: Route
    let body: Data
    let idempotencyKey: String?
}
