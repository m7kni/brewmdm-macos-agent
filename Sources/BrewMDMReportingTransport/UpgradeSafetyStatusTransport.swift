import BrewMDMDeviceIdentity
import BrewMDMProtocol
import Foundation

package enum UpgradeSafetyStatusDeliveryResult: Equatable, Sendable {
  case accepted(UpgradeSafetyReceiptV1, replayed: Bool)
  case conflict
  case expired
}

extension URLSessionAgentHTTPTransport {
  private static let upgradeSafetyStatusPath = "/agent/v1/upgrade-safety/status"
  private static let upgradeSafetyStatusBodyLimit = Int(UpgradeSafetyLimitsV1.statusIngressBytes)
  private static let upgradeSafetyReceiptResponseBodyLimit =
    Int(UpgradeSafetyLimitsV1.receiptIngressBytes) + 512

  /// Reports one canonical upgrade-safety status event and verifies the control plane's receipt.
  package func reportUpgradeSafetyStatus(
    _ body: Data,
    credential: DeviceSessionCredential
  ) async throws -> UpgradeSafetyStatusDeliveryResult {
    let status: UpgradeSafetyStatusV1
    do {
      status = try UpgradeSafetyProtocolV1.decodeStatus(body)
    } catch {
      throw AgentHTTPTransportError.invalidRequest
    }
    let response = try await send(
      body: body,
      bodyLimit: Self.upgradeSafetyStatusBodyLimit,
      responseBodyLimit: Self.upgradeSafetyReceiptResponseBodyLimit,
      path: Self.upgradeSafetyStatusPath,
      idempotencyKey: nil,
      credential: credential
    )
    switch response.statusCode {
    case 200
      where response.contentType == "application/json"
        && response.contentEncoding == nil
        && response.cacheControl == "no-store":
      return try Self.decodeUpgradeSafetyStatusResponse(response.body, matching: status)
    case 401:
      throw AgentOperationAuthenticationError.unauthorized
    // The route answers 400 only for a status it has judged, and 503 when it
    // cannot judge. Retrying either refusal would hold up every later offer.
    case 400, 409:
      return .conflict
    case 410:
      return .expired
    default:
      throw AgentHTTPTransportError.invalidResponse
    }
  }

  private static func decodeUpgradeSafetyStatusResponse(
    _ body: Data,
    matching status: UpgradeSafetyStatusV1
  ) throws -> UpgradeSafetyStatusDeliveryResult {
    guard
      body.count <= upgradeSafetyReceiptResponseBodyLimit,
      String(data: body, encoding: .utf8) != nil
    else {
      throw AgentHTTPTransportError.invalidResponse
    }
    do {
      guard
        let root = try JSONSerialization.jsonObject(with: body) as? [String: Any],
        Set(root.keys) == ["status", "receipt"],
        let disposition = root["status"] as? String,
        disposition == "committed" || disposition == "replayed",
        let receiptObject = root["receipt"] as? [String: Any]
      else {
        throw AgentHTTPTransportError.invalidResponse
      }
      let receiptBytes = try JSONSerialization.data(
        withJSONObject: receiptObject,
        options: [.sortedKeys, .withoutEscapingSlashes]
      )
      let receipt = try UpgradeSafetyProtocolV1.decodeReceipt(receiptBytes)
      guard
        receipt.deferralId == status.deferralId,
        receipt.sequence == status.sequence,
        receipt.statusDigest == status.statusDigest,
        receipt.acceptedState == status.state
      else {
        throw AgentHTTPTransportError.invalidResponse
      }
      return .accepted(receipt, replayed: disposition == "replayed")
    } catch let error as AgentHTTPTransportError {
      throw error
    } catch {
      throw AgentHTTPTransportError.invalidResponse
    }
  }
}
