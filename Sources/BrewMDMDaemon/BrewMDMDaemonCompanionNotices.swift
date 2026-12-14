import BrewMDMDeviceIdentity
import BrewMDMProtocol
import BrewMDMReportingTransport
import BrewMDMXPC
import Foundation

package struct BrewMDMDaemonCompanionNotices: BrewMDMCompanionNoticesServing {
  private let requestContext:
    @Sendable () async throws -> (any AgentHTTPTransport, DeviceSessionCredential)
  private let invalidateSession: @Sendable (DeviceSessionCredential) async -> Void

  package init(custodian: BrewMDMEnrollmentCustodian) {
    self.init(
      requestContext: {
        let origin = try await custodian.reportingOrigin()
        let credential = try await custodian.acquireSession()
        return (try URLSessionAgentHTTPTransport(baseOrigin: origin), credential)
      },
      invalidateSession: { await custodian.invalidateSession(rejectedCredential: $0) }
    )
  }

  init(
    requestContext:
      @escaping @Sendable () async throws -> (any AgentHTTPTransport, DeviceSessionCredential),
    invalidateSession: @escaping @Sendable (DeviceSessionCredential) async -> Void = { _ in }
  ) {
    self.requestContext = requestContext
    self.invalidateSession = invalidateSession
  }

  package func notices(for user: BrewMDMLocalMacOSUser) async throws -> Data {
    let body = try JSONEncoder().encode(
      CompanionNoticesQueryRequestV1(
        schemaVersion: CompanionNoticesLimitsV1.formatVersion,
        localUser: Self.wireUser(user)
      ))
    _ = try CompanionNoticesProtocolV1.decodeQueryRequest(body)
    let (transport, credential) = try await requestContext()
    let response = try await transport.companionNotices(body: body, credential: credential)
    let payload = try await checkedPayload(response, credential: credential)
    _ = try CompanionNoticesProtocolV1.decodeQueryResponse(payload)
    return payload
  }

  package func reportNotice(
    _ id: String, event: CompanionNoticesReceiptEventV1, for user: BrewMDMLocalMacOSUser
  ) async throws -> Data {
    let body = try JSONEncoder().encode(
      CompanionNoticesReceiptRequestV1(
        schemaVersion: CompanionNoticesLimitsV1.formatVersion,
        messageId: id,
        event: event,
        localUser: Self.wireUser(user)
      ))
    _ = try CompanionNoticesProtocolV1.decodeReceiptRequest(body)
    let (transport, credential) = try await requestContext()
    let response = try await transport.companionNoticeReceipt(body: body, credential: credential)
    let payload = try await checkedPayload(response, credential: credential)
    try BrewMDMCompanionNoticePayload.validateReceipt(payload, id: id, event: event)
    return payload
  }

  private func checkedPayload(_ response: AgentHTTPResponse, credential: DeviceSessionCredential)
    async throws -> Data
  {
    if response.statusCode == 401 {
      await invalidateSession(credential)
    }
    guard response.statusCode == 200, response.contentType == "application/json",
      response.contentEncoding == nil, response.cacheControl == "no-store"
    else { throw AgentHTTPTransportError.invalidResponse }
    return response.body
  }

  private static func wireUser(_ user: BrewMDMLocalMacOSUser) -> CatalogueLocalMacOSUserV1 {
    .init(uid: user.uid, auditSessionId: user.auditSessionID)
  }
}
