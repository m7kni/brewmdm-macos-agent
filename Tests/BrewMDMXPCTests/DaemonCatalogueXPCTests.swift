import BrewMDMProtocol
import Foundation
import Testing

@testable import BrewMDMXPC

private actor NoticeProviderRecorder: BrewMDMDaemonNoticeProviding {
    struct Receipt: Equatable {
        let handle: UUID
        let acknowledge: Bool
        let user: BrewMDMLocalMacOSUser
    }

    private(set) var queries: [BrewMDMLocalMacOSUser] = []
    private(set) var receipts: [Receipt] = []

    func noticePayload(for user: BrewMDMLocalMacOSUser) async -> Data? {
        queries.append(user)
        return Data("query".utf8)
    }

    func noticeReceiptPayload(_ handle: UUID, acknowledge: Bool, for user: BrewMDMLocalMacOSUser) async -> Data? {
        receipts.append(.init(handle: handle, acknowledge: acknowledge, user: user))
        return Data("receipt".utf8)
    }
}

@Suite("companion-only catalogue XPC contract")
struct BrewMDMDaemonCatalogueXPCTests {
    @Test("strictly decodes the policy-derived catalogue and local-user request outcome")
    func decodesStrictCataloguePayloads() throws {
        let snapshot = try BrewMDMDaemonCataloguePayloadDecoder.snapshot(Self.snapshotPayload)

        #expect(snapshot.entries.count == 1)
        #expect(snapshot.entries.first?.identity == "homebrew/core/tree")
        #expect(snapshot.entries.first?.selfInstallable == true)
        #expect(snapshot.requests.count == 1)
        #expect(snapshot.requests.first?.creator == .deviceSelfService(
            deviceId: Self.deviceID,
            localUser: CatalogueLocalMacOSUserV1(uid: 502, auditSessionId: 77)
        ))
        #expect(
            snapshot.justificationUTF8BytesMaximum
                == CatalogueLimitsV1.justificationUtf8BytesMaximum
        )

        let request = try BrewMDMDaemonCataloguePayloadDecoder.request(Self.requestPayload)
        #expect(request.requestId == Self.requestID)
        #expect(request.state == .pending)
    }

    @Test("rejects unknown fields, unit mismatches, and invalid local-user authority")
    func rejectsNonCanonicalCataloguePayloads() {
        for payload in [
            Self.payloadReplacing(
                "\"schemaVersion\":1",
                with: "\"schemaVersion\":1,\"unexpected\":true",
                in: Self.snapshotPayload
            ),
            Self.payloadReplacing(
                "\"justificationUtf8BytesMaximum\":"
                    + String(CatalogueLimitsV1.justificationUtf8BytesMaximum),
                with: "\"justificationUtf8BytesMaximum\":"
                    + String(CatalogueLimitsV1.justificationUtf8BytesMaximum - 1),
                in: Self.snapshotPayload
            ),
            Self.payloadReplacing(
                "\"uid\":502",
                with: "\"uid\":0",
                in: Self.snapshotPayload
            ),
            Self.payloadReplacing(
                "\"auditSessionId\":77",
                with: "\"auditSessionId\":-1",
                in: Self.snapshotPayload
            ),
        ] {
            #expect(throws: BrewMDMDaemonCatalogueClientError.invalidReply) {
                try BrewMDMDaemonCataloguePayloadDecoder.snapshot(payload)
            }
        }
    }

    @Test("browse and request reach the submitter only with companion mutation authority")
    func requiresCompanionAuthorityAndDerivesLocalUser() async {
        let recorder = CatalogueSubmitterRecorder(
            catalogueResult: .available(Self.snapshotPayload),
            requestResult: .available(Self.requestPayload)
        )
        let peer = BrewMDMTrustedPeerIdentity(
            effectiveUserIdentifier: 502,
            effectiveGroupIdentifier: 20,
            processIdentifier: 123,
            auditSessionIdentifier: 77
        )
        let browse = BrewMDMDaemonCatalogueXPCRequest(requestIdentifier: UUID())
        let request = BrewMDMDaemonCatalogueRequestXPCRequest(
            requestIdentifier: UUID(),
            packageKind: .formula,
            packageIdentity: "homebrew/core/tree",
            justification: "Needed for directory listings."
        )
        let denied = BrewMDMDaemonStatusService(
            provider: CatalogueStatusProvider(),
            selfInstallSubmitter: UnusedSelfInstallSubmitter(),
            catalogueSubmitter: recorder,
            peer: peer,
            permitsSelfInstall: false
        )

        #expect(await catalogueReply(from: denied, request: browse).outcome == .denied)
        #expect(await catalogueRequestReply(from: denied, request: request).outcome == .denied)
        #expect(await recorder.browsedUsers().isEmpty)
        #expect(await recorder.requestedItems().isEmpty)

        let permitted = BrewMDMDaemonStatusService(
            provider: CatalogueStatusProvider(),
            selfInstallSubmitter: UnusedSelfInstallSubmitter(),
            catalogueSubmitter: recorder,
            peer: peer,
            permitsSelfInstall: true
        )
        #expect(await catalogueReply(from: permitted, request: browse).outcome == .available)
        #expect(
            await catalogueRequestReply(from: permitted, request: request).outcome == .available
        )
        #expect(await recorder.browsedUsers() == [
            BrewMDMLocalMacOSUser(uid: 502, auditSessionID: 77),
        ])
        #expect(await recorder.requestedItems() == [
            BrewMDMDaemonCatalogueRequestSubmission(
                requestIdentifier: request.requestIdentifier,
                packageKind: .formula,
                packageIdentity: "homebrew/core/tree",
                justification: "Needed for directory listings.",
                localUser: BrewMDMLocalMacOSUser(uid: 502, auditSessionID: 77)
            ),
        ])
    }

    @Test("the existing companion gate attests the user of a managed selection")
    func managedSelectionUsesAttestedPeer() async throws {
        let recorder = CatalogueSubmitterRecorder(catalogueResult: .denied, requestResult: .available(Data()))
        let peer = BrewMDMTrustedPeerIdentity(
            effectiveUserIdentifier: 502, effectiveGroupIdentifier: 20, processIdentifier: 123, auditSessionIdentifier: 77
        )
        let selection = try BrewMDMManagedCatalogueSelection(
            itemID: "11111111-1111-4111-8111-111111111111", offerID: "22222222-2222-4222-8222-222222222222",
            revisionID: "33333333-3333-4333-8333-333333333333", targetVersion: "2.1"
        )
        let key = UUID()
        let request = BrewMDMManagedCatalogueSelectionXPC(identifier: UUID(), key: key, selection: selection)
        for allowed in [false, true] {
            let service = BrewMDMDaemonStatusService(
                provider: CatalogueStatusProvider(), selfInstallSubmitter: UnusedSelfInstallSubmitter(),
                catalogueSubmitter: recorder, peer: peer, permitsSelfInstall: allowed
            )
            let outcome: BrewMDMDaemonCatalogueXPCOutcome = await withCheckedContinuation { continuation in
                service.managedCatalogueRequest(request) { continuation.resume(returning: $0.outcome) }
            }
            #expect(outcome == (allowed ? .available : .denied))
        }
        let calls = await recorder.managedSelections()
        #expect(calls == [.init(selection: selection, key: key, user: .init(uid: 502, auditSessionID: 77))])
    }

    @Test("notices reuse the companion-only gate and attest the peer for both exchanges")
    func noticeExchangesUseAttestedPeer() async {
        let notices = NoticeProviderRecorder()
        let catalogue = CatalogueSubmitterRecorder(catalogueResult: .denied, requestResult: .denied)
        let peer = BrewMDMTrustedPeerIdentity(
            effectiveUserIdentifier: 502, effectiveGroupIdentifier: 20, processIdentifier: 123, auditSessionIdentifier: 77
        )
        let handle = UUID()
        for allowed in [false, true] {
            let service = BrewMDMDaemonStatusService(
                provider: CatalogueStatusProvider(), selfInstallSubmitter: UnusedSelfInstallSubmitter(),
                catalogueSubmitter: catalogue, peer: peer, permitsSelfInstall: allowed, noticeProvider: notices
            )
            let query: Data? = await withCheckedContinuation { continuation in
                service.notices { continuation.resume(returning: $0.map { $0 as Data }) }
            }
            let receipt: Data? = await withCheckedContinuation { continuation in
                service.noticeReceipt(handle as NSUUID, acknowledge: true) {
                    continuation.resume(returning: $0.map { $0 as Data })
                }
            }
            #expect(query == (allowed ? Data("query".utf8) : nil))
            #expect(receipt == (allowed ? Data("receipt".utf8) : nil))
        }
        let user = BrewMDMLocalMacOSUser(uid: 502, auditSessionID: 77)
        #expect(await notices.queries == [user])
        #expect(await notices.receipts == [.init(handle: handle, acknowledge: true, user: user)])
    }

    @Test("catalogue XPC requests cannot carry caller-supplied user authority")
    func requestObjectsCarryIntentOnly() {
        let browse = BrewMDMDaemonCatalogueXPCRequest(requestIdentifier: UUID())
        let request = BrewMDMDaemonCatalogueRequestXPCRequest(
            requestIdentifier: UUID(),
            packageKind: .formula,
            packageIdentity: "homebrew/core/tree",
            justification: "Needed for directory listings."
        )

        #expect(Self.propertyNames(browse) == ["requestIdentifier"])
        #expect(Self.propertyNames(request) == [
            "justification", "packageIdentity", "packageKind", "requestIdentifier",
        ])
    }

    @Test("reply correlation and closed outcomes fail closed")
    func validatesCatalogueReplies() throws {
        let identifier = UUID()
        let available = BrewMDMDaemonCatalogueXPCReply(
            requestIdentifier: identifier,
            outcome: .available,
            payload: Self.snapshotPayload
        )
        #expect(
            try BrewMDMDaemonCatalogueReplyValidator.snapshot(
                available,
                for: identifier
            ).entries.count == 1
        )
        #expect(throws: BrewMDMDaemonCatalogueClientError.replyMismatch) {
            try BrewMDMDaemonCatalogueReplyValidator.snapshot(available, for: UUID())
        }
        let serverFailure = BrewMDMDaemonCatalogueXPCReply(
            requestIdentifier: identifier,
            outcome: .unavailable,
            payload: nil,
            failureReason: .httpStatus(503)
        )
        #expect(throws: BrewMDMDaemonCatalogueClientError.unavailable(.httpStatus(503))) {
            try BrewMDMDaemonCatalogueReplyValidator.snapshot(serverFailure, for: identifier)
        }
        for outcome in [
            BrewMDMDaemonCatalogueXPCOutcome.denied,
            BrewMDMDaemonCatalogueXPCOutcome.unavailable,
        ] {
            let reply = BrewMDMDaemonCatalogueXPCReply(
                requestIdentifier: identifier,
                outcome: outcome,
                payload: nil
            )
            #expect(throws: (any Error).self) {
                try BrewMDMDaemonCatalogueReplyValidator.snapshot(reply, for: identifier)
            }
        }
    }

    @Test("carries a bounded catalogue failure through the existing daemon XPC service")
    func carriesCatalogueFailureReasonThroughXPC() async {
        let recorder = CatalogueSubmitterRecorder(
            catalogueResult: .unavailable(.httpStatus(503)),
            requestResult: .available(Self.requestPayload)
        )
        let service = BrewMDMDaemonStatusService(
            provider: CatalogueStatusProvider(),
            selfInstallSubmitter: UnusedSelfInstallSubmitter(),
            catalogueSubmitter: recorder,
            peer: BrewMDMTrustedPeerIdentity(
                effectiveUserIdentifier: 502,
                effectiveGroupIdentifier: 20,
                processIdentifier: 123,
                auditSessionIdentifier: 77
            ),
            permitsSelfInstall: true
        )

        let reply = await catalogueReply(
            from: service,
            request: BrewMDMDaemonCatalogueXPCRequest(requestIdentifier: UUID())
        )

        #expect(reply.outcome == .unavailable)
        #expect(reply.failureReason == .httpStatus(503))
    }

    @Test("accepts only bounded HTTP status codes as catalogue failure reasons")
    func boundsCatalogueHTTPFailureReasons() {
        #expect(BrewMDMDaemonCatalogueFailureReason(httpStatusCode: 100) == .httpStatus(100))
        #expect(BrewMDMDaemonCatalogueFailureReason(httpStatusCode: 599) == .httpStatus(599))
        #expect(BrewMDMDaemonCatalogueFailureReason(httpStatusCode: 99) == nil)
        #expect(BrewMDMDaemonCatalogueFailureReason(httpStatusCode: 600) == nil)
    }

    @Test("secure coding retains only the closed catalogue failure reason")
    func securelyCodesCatalogueFailureReason() throws {
        let reply = BrewMDMDaemonCatalogueXPCReply(
            requestIdentifier: UUID(),
            outcome: .unavailable,
            payload: nil,
            failureReason: .transportFailure
        )

        let data = try NSKeyedArchiver.archivedData(
            withRootObject: reply,
            requiringSecureCoding: true
        )
        let decoded = try NSKeyedUnarchiver.unarchivedObject(
            ofClass: BrewMDMDaemonCatalogueXPCReply.self,
            from: data
        )

        #expect(decoded?.failureReason == .transportFailure)
        #expect(decoded?.payload == nil)
    }

    private static let deviceID = "44444444-4444-4444-8444-444444444444"
    private static let requestID = "22222222-2222-4222-8222-222222222222"

    private static let requestObject = """
        {
          "requestId":"\(requestID)",
          "kind":"formula",
          "identity":"homebrew/core/tree",
          "creator":{
            "kind":"device-self-service",
            "deviceId":"\(deviceID)",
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

    private static func payloadReplacing(
        _ oldValue: String,
        with newValue: String,
        in payload: Data
    ) -> Data {
        let value = String(decoding: payload, as: UTF8.self)
        return Data(value.replacingOccurrences(of: oldValue, with: newValue).utf8)
    }

    private static func propertyNames(_ value: Any) -> [String] {
        Mirror(reflecting: value).children.compactMap(\.label).sorted()
    }
}

private struct CatalogueStatusProvider: BrewMDMDaemonStatusProviding {
    func daemonStatus() -> BrewMDMDaemonStatusSnapshot {
        BrewMDMDaemonStatusSnapshot(state: .enrolled)
    }
}

private struct UnusedSelfInstallSubmitter: BrewMDMDaemonSelfInstallSubmitting {
    func submitSelfInstall(
        _: BrewMDMDaemonSelfInstallSubmission
    ) async -> BrewMDMDaemonSelfInstallResult {
        .unavailable
    }
}

private struct ManagedSelectionCall: Equatable, Sendable {
    let selection: BrewMDMManagedCatalogueSelection
    let key: UUID
    let user: BrewMDMLocalMacOSUser
}

private actor CatalogueSubmitterRecorder: BrewMDMDaemonCatalogueSubmitting, BrewMDMManagedCatalogueSubmitting {
    private let catalogueResult: BrewMDMDaemonCataloguePayloadResult
    private let requestResult: BrewMDMDaemonCataloguePayloadResult
    private var users: [BrewMDMLocalMacOSUser] = []
    private var requests: [BrewMDMDaemonCatalogueRequestSubmission] = []
    private var managedRequests: [ManagedSelectionCall] = []

    init(
        catalogueResult: BrewMDMDaemonCataloguePayloadResult,
        requestResult: BrewMDMDaemonCataloguePayloadResult
    ) {
        self.catalogueResult = catalogueResult
        self.requestResult = requestResult
    }

    func catalogue(
        for localUser: BrewMDMLocalMacOSUser
    ) async -> BrewMDMDaemonCataloguePayloadResult {
        users.append(localUser)
        return catalogueResult
    }

    func submitCatalogueRequest(
        _ submission: BrewMDMDaemonCatalogueRequestSubmission
    ) async -> BrewMDMDaemonCataloguePayloadResult {
        requests.append(submission)
        return requestResult
    }

    func managedCatalogue(_: BrewMDMManagedCatalogueQuery, for _: BrewMDMLocalMacOSUser) async -> BrewMDMDaemonCataloguePayloadResult {
        .denied
    }

    func requestManagedPackage(
        _ selection: BrewMDMManagedCatalogueSelection, key: UUID, for user: BrewMDMLocalMacOSUser
    ) async -> BrewMDMDaemonCataloguePayloadResult {
        managedRequests.append(.init(selection: selection, key: key, user: user))
        return requestResult
    }

    func managedSelections() -> [ManagedSelectionCall] { managedRequests }

    func browsedUsers() -> [BrewMDMLocalMacOSUser] { users }

    func requestedItems() -> [BrewMDMDaemonCatalogueRequestSubmission] { requests }
}

private struct CatalogueReplyValue: Sendable {
    let outcome: BrewMDMDaemonCatalogueXPCOutcome
    let payload: Data?
    let failureReason: BrewMDMDaemonCatalogueFailureReason?
}

private func catalogueReply(
    from service: BrewMDMDaemonStatusService,
    request: BrewMDMDaemonCatalogueXPCRequest
) async -> CatalogueReplyValue {
    await withCheckedContinuation { continuation in
        service.catalogue(request) { reply in
            continuation.resume(returning: CatalogueReplyValue(
                outcome: reply.outcome,
                payload: reply.payload,
                failureReason: reply.failureReason
            ))
        }
    }
}

private func catalogueRequestReply(
    from service: BrewMDMDaemonStatusService,
    request: BrewMDMDaemonCatalogueRequestXPCRequest
) async -> CatalogueReplyValue {
    await withCheckedContinuation { continuation in
        service.catalogueRequest(request) { reply in
            continuation.resume(returning: CatalogueReplyValue(
                outcome: reply.outcome,
                payload: reply.payload,
                failureReason: reply.failureReason
            ))
        }
    }
}
