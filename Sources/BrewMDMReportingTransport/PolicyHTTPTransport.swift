import BrewMDMDeviceIdentity
import Foundation

/// Opaque receipt correlation, never an authority or part of a signed policy.
package struct PolicyDeliveryID: Codable, Equatable, Sendable, CustomDebugStringConvertible {
  package let wireValue: String

  package init?(wireValue: String) {
    let bytes = wireValue.utf8
    guard bytes.count == 36, wireValue != "00000000-0000-0000-0000-000000000000",
      bytes.enumerated().allSatisfy({ offset, byte in
        switch offset {
        case 8, 13, 18, 23: byte == 0x2d
        default: (0x30...0x39).contains(byte) || (0x61...0x66).contains(byte)
        }
      })
    else { return nil }
    self.wireValue = wireValue
  }

  package init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    guard let id = Self(wireValue: try container.decode(String.self)) else {
      throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid policy delivery ID")
    }
    self = id
  }

  package func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(wireValue)
  }

  package var debugDescription: String { "PolicyDeliveryID(<redacted>)" }
}

package enum PolicyDeliveryMetadata: Equatable, Sendable {
  static let header = "BrewMDM-Policy-Delivery-ID"
  case absent
  case valid(PolicyDeliveryID)
  case invalid

  // Read at receipt of the initial response, before consuming its body.
  // Foundation can combine repeated lines. Such values are not UUIDs.
  static func readInitialHeaders(_ response: HTTPURLResponse) -> Self {
    let fields = response.allHeaderFields.filter { key, _ in
      (key as? String)?.caseInsensitiveCompare(header) == .orderedSame
    }
    guard !fields.isEmpty else { return .absent }
    guard fields.count == 1, let value = fields.first?.value as? String,
      let id = PolicyDeliveryID(wireValue: value)
    else { return .invalid }
    return .valid(id)
  }
}

package protocol PolicyHTTPTransport: Sendable {
  func policyTrustBootstrap(
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse

  func effectivePolicy(
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse

}

package protocol PolicyApplicationAcknowledgementTransport: Sendable {
  func policyApplicationAcknowledgement(
    body: Data,
    deliveryID: PolicyDeliveryID?,
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse
}
