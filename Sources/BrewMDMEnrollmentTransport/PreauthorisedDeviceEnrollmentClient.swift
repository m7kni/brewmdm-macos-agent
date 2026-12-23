import BrewMDMBuild
import BrewMDMDeviceIdentity
import BrewMDMProtocol
import Foundation

public final class PreauthorisedPendingEnrollmentCapability:
  CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable,
  Sendable
{
  let backing: any EnrollmentCapabilityBacking

  init(backing: any EnrollmentCapabilityBacking) {
    self.backing = backing
  }

  public func provePreapproval() async throws {
    try await backing.provePreapproval()
  }

  public func complete() async throws -> EnrollmentResult {
    try await backing.complete()
  }

  public var description: String {
    "PreauthorisedPendingEnrollmentCapability(<redacted>)"
  }
  public var debugDescription: String { description }
  public var customMirror: Mirror {
    Mirror(self, children: ["value": "<redacted>"], displayStyle: .class)
  }
}

enum PreauthorisedDeviceEnrollmentClient {
  // One-device and reusable tokens use the same claim projection and device proof.
  static func initiateClaim(
    transport: any EnrollmentHTTPTransport, unixSeconds: @Sendable () -> UInt64,
    capability: Data, publicKey: String, proposal: EnrollmentClaimProposal
  ) async throws -> EnrollmentTrustedClaim {
    var initiation: [String: Any] = [
      "messageType": "preauthorized-claim-initiation", "protocolVersion": 2,
      "endpointUpdateVariant": BrewMDMAgentBuild.variant.rawValue,
      "proposedDeviceName": proposal.deviceName, "publicKey": publicKey,
      "preAuthorization": DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(capability),
    ]
    for (name, value) in proposal.macIdentity?.claimMembers ?? [:] { initiation[name] = value }
    let body = try JSONSerialization.data(
      withJSONObject: initiation, options: [.sortedKeys, .withoutEscapingSlashes])
    _ = try PreauthorisedEnrollmentProtocolV2.decodeTransport(body)
    let response = try await transport.createClaim(body: body)
    if response.statusCode == 403 || response.isTemporarilyUnavailable {
      // The server's own refusal ends the claim. A 403 without it can come from a proxy, so it
      // settles nothing about the token.
      if response.statusCode == 403,
        let refusal = try? PreauthorisedEnrollmentProtocolV2.decodeTransport(response.body),
        refusal["messageType"] as? String == "preauthorized-claim-refused"
      {
        throw EnrollmentTransportError.terminal
      }
      throw EnrollmentTransportError.retryable(.preapproval)
    }
    guard [200, 201].contains(response.statusCode) else { throw EnrollmentTransportError.terminal }
    let value = try PreauthorisedEnrollmentProtocolV2.decodeTransport(response.body)
    let claim = try EnrollmentApplicationModels.decodePreauthorisedCreatedClaim(
      value, expectedPublicKey: publicKey,
      expectedDeviceName: proposal.deviceName, expectedPlacement: proposal.placement,
      macIdentity: proposal.macIdentity, replayed: response.statusCode == 200
    )
    guard try DeviceAuthenticationProtocolV2.isFresh(
      claim.preapprovalEnvelope, serverUnixSeconds: unixSeconds()),
      claim.expiresAt > unixSeconds() else { throw EnrollmentTransportError.terminal }
    return claim
  }
}
