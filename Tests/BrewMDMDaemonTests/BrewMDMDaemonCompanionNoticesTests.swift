import BrewMDMDeviceIdentity
import BrewMDMProtocol
import BrewMDMReportingTransport
import BrewMDMXPC
import Foundation
import Testing
import Synchronization

@testable import BrewMDMDaemon

struct BrewMDMDaemonCompanionNoticesTests {
  @Test("Notice reads and acknowledgements invalidate only a rejected session",
        arguments: [401, 503], [true, false])
  func rejectedSession(status: Int, acknowledging: Bool) async throws {
    let credential = try DeviceSessionCredential(bytes: Data(0..<32))
    let transport = NoticeTransportFixture(query: Data(), receipt: Data(), status: status)
    let invalidations = Mutex<[Bool]>([])
    let service = BrewMDMDaemonCompanionNotices(
      requestContext: { (transport, credential) },
      invalidateSession: { rejected in invalidations.withLock { $0.append(rejected === credential) } }
    )
    let user = BrewMDMLocalMacOSUser(uid: 501, auditSessionID: 23)
    await #expect(throws: AgentHTTPTransportError.invalidResponse) {
      if acknowledging {
        _ = try await service.reportNotice(
          "11111111-1111-4111-8111-111111111111", event: .acknowledged, for: user
        )
      } else {
        _ = try await service.notices(for: user)
      }
    }
    let calls = await transport.calls
    #expect(calls.query.count == (acknowledging ? 0 : 1))
    #expect(calls.receipt.count == (acknowledging ? 1 : 0))
    #expect(invalidations.withLock { $0 } == (status == 401 ? [true] : []))
  }

  @Test("the status service queries and acknowledges notices only for its authorised peer")
  func companionPeerCanReadAndAcknowledge() async throws {
    let vectors = try Self.vectors()
    let query = try Self.packet("queryResponse", vectors: vectors)
    let receipt = try Self.packet("receiptResponse", vectors: vectors)
    let transport = NoticeTransportFixture(query: query, receipt: receipt)
    let id = try #require(UUID(uuidString: "11111111-1111-4111-8111-111111111111"))

    for allowed in [false, true] {
      let service = try Self.statusService(transport: transport, allowed: allowed)
      let fetched: Data? = await withCheckedContinuation { continuation in
        service.companionNotices { continuation.resume(returning: $0) }
      }
      let acknowledged: Data? = await withCheckedContinuation { continuation in
        service.companionNoticeReceipt(id as NSUUID, acknowledged: true) {
          continuation.resume(returning: $0)
        }
      }
      #expect(fetched == (allowed ? query : nil))
      #expect(acknowledged == (allowed ? receipt : nil))
    }

    let calls = await transport.calls
    let expectedQuery = try CompanionNoticesProtocolV1.decodeQueryRequest(
      Self.packet("queryRequest", vectors: vectors))
    let expectedReceipt = try CompanionNoticesProtocolV1.decodeReceiptRequest(
      Self.packet("receiptRequest", vectors: vectors))
    try #require(calls.query.count == 1 && calls.receipt.count == 1)
    let actualQuery = calls.query[0]
    let actualReceipt = calls.receipt[0]
    #expect(try CompanionNoticesProtocolV1.decodeQueryRequest(actualQuery) == expectedQuery)
    #expect(try CompanionNoticesProtocolV1.decodeReceiptRequest(actualReceipt) == expectedReceipt)
  }

  @Test("an acknowledgement is not successful with a different message or a display-only receipt")
  func refusesUnconfirmedAcknowledgement() async throws {
    let vectors = try Self.vectors()
    let query = try Self.packet("queryResponse", vectors: vectors)
    let id = try #require(UUID(uuidString: "11111111-1111-4111-8111-111111111111"))
    let confirmed = try Self.packet("receiptResponse", vectors: vectors)
    let confirmedMessage = try #require(String(bytes: confirmed, encoding: .utf8))
    let wrongMessage = confirmedMessage.replacingOccurrences(
      of: id.uuidString.lowercased(), with: "22222222-2222-4222-8222-222222222222"
    )
    let onlyDisplayed =
      #"{"schemaVersion":1,"receipt":{"messageId":"11111111-1111-4111-8111-111111111111","displayedAt":"2032-02-29T12:00:00Z","acknowledgedAt":null}}"#
    for response in [wrongMessage, onlyDisplayed] {
      let transport = NoticeTransportFixture(query: query, receipt: Data(response.utf8))
      let service = try Self.statusService(transport: transport, allowed: true)
      let payload: Data? = await withCheckedContinuation { continuation in
        service.companionNoticeReceipt(id as NSUUID, acknowledged: true) {
          continuation.resume(returning: $0)
        }
      }
      #expect(payload == nil)
      #expect(await transport.calls.receipt.count == 1)
    }
  }

  private static func statusService(
    transport: NoticeTransportFixture, allowed: Bool
  ) throws -> any BrewMDMDaemonStatusXPCProtocol {
    let credential = try DeviceSessionCredential(bytes: Data(0..<32))
    let catalogue = BrewMDMDaemonSelfInstallSubmitter { (transport, credential) }
    return BrewMDMDaemonStatusService(
      provider: NoticeStatusFixture(),
      selfInstallSubmitter: catalogue,
      catalogueSubmitter: catalogue,
      noticesService: BrewMDMDaemonCompanionNotices(requestContext: { (transport, credential) }),
      peer: BrewMDMTrustedPeerIdentity(
        effectiveUserIdentifier: 501, effectiveGroupIdentifier: 20, processIdentifier: 123,
        auditSessionIdentifier: 23
      ),
      permitsSelfInstall: allowed
    )
  }

  private static func vectors() throws -> [String: Any] {
    let root = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let protocolRoot =
      ProcessInfo.processInfo.environment["BREWMDM_PROTOCOL_ROOT"]
      .map { URL(fileURLWithPath: $0) }
      ?? root.appendingPathComponent(".build/checkouts/brewmdm-protocol")
    let raw = try Data(
      contentsOf: protocolRoot.appendingPathComponent("vectors/companion-notices-v1.json"))
    let object = try #require(try JSONSerialization.jsonObject(with: raw) as? [String: Any])
    return try #require(object["valid"] as? [String: Any])
  }

  private static func packet(_ name: String, vectors: [String: Any]) throws -> Data {
    try JSONSerialization.data(withJSONObject: #require(vectors[name]))
  }
}

private struct NoticeStatusFixture: BrewMDMDaemonStatusProviding {
  func daemonStatus() -> BrewMDMDaemonStatusSnapshot { .init(state: .starting) }
}

private actor NoticeTransportFixture: AgentHTTPTransport {
  private let query: Data
  private let receipt: Data
  private(set) var calls: (query: [Data], receipt: [Data]) = ([], [])

  private let status: Int

  init(query: Data, receipt: Data, status: Int = 200) {
    self.status = status
    self.query = query
    self.receipt = receipt
  }

  func companionNotices(body: Data, credential _: DeviceSessionCredential) async throws
    -> AgentHTTPResponse
  {
    calls.query.append(body)
    return response(query)
  }

  func companionNoticeReceipt(body: Data, credential _: DeviceSessionCredential) async throws
    -> AgentHTTPResponse
  {
    calls.receipt.append(body)
    return response(receipt)
  }

  private func response(_ data: Data) -> AgentHTTPResponse {
    .init(
      statusCode: status, retryAfter: nil, body: data, contentType: "application/json",
      cacheControl: "no-store")
  }

  func challenge(body _: Data) async throws -> AgentHTTPResponse {
    throw AgentHTTPTransportError.invalidRequest
  }
  func session(body _: Data, idempotencyKey _: String) async throws -> AgentHTTPResponse {
    throw AgentHTTPTransportError.invalidRequest
  }
  func inventory(body _: Data, credential _: DeviceSessionCredential) async throws
    -> AgentHTTPResponse
  {
    throw AgentHTTPTransportError.invalidRequest
  }
  func containment(body _: Data, credential _: DeviceSessionCredential) async throws
    -> AgentHTTPResponse
  {
    throw AgentHTTPTransportError.invalidRequest
  }
  func commandAnalytics(body _: Data, credential _: DeviceSessionCredential) async throws
    -> AgentHTTPResponse
  {
    throw AgentHTTPTransportError.invalidRequest
  }
}
