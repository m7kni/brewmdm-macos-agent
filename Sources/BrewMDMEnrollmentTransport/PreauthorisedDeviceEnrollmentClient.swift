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
      "messageType": "preauthorized-claim-initiation", "protocolVersion": PreauthorisedClaimInitiationV3.protocolVersion,
      "platform": "macos", "deviceIdentityCustody": DeviceIdentityKeyBacking.systemKeychainRootHelper.rawValue,
      "endpointUpdateVariant": BrewMDMAgentBuild.variant.rawValue,
      "proposedDeviceName": proposal.deviceName, "publicKey": publicKey,
      "preAuthorization": DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(capability),
    ]
    for (name, value) in proposal.macIdentity?.claimMembers ?? [:] { initiation[name] = value }
    let body = try JSONSerialization.data(
      withJSONObject: initiation, options: [.sortedKeys, .withoutEscapingSlashes])
    let held = try PreauthorisedEnrollmentProtocolV2.decodeClaimInitiationV3(body)
    let response = try await transport.createClaim(body: body)
    if response.statusCode == 403,
      let refusal = try? PreauthorisedEnrollmentProtocolV2.decodeTransport(response.body),
      refusal["messageType"] as? String == "preauthorized-claim-refused"
    {
      throw EnrollmentTransportError.tokenRefused
    }
    // Any other answer, such as a proxy's 403, a 404 or a malformed claim, settles nothing about
    // the token, and the server returns the same claim to an equal request.
    guard [200, 201].contains(response.statusCode),
      let value = try? PreauthorisedEnrollmentProtocolV2.decodeTransport(response.body),
      let claim = try? EnrollmentApplicationModels.decodePreauthorisedCreatedClaim(
        value, initiation: held, expectedPlacement: proposal.placement
      ),
      (try? DeviceAuthenticationProtocolV2.isFresh(
        claim.preapprovalEnvelope, serverUnixSeconds: unixSeconds())) == true,
      claim.expiresAt > unixSeconds()
    else { throw EnrollmentTransportError.retryable(.preapproval) }
    return claim
  }
}
