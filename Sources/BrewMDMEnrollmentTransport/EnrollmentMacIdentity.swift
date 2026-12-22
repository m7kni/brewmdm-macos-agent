import BrewMDMProtocol
import Foundation

/// The Mac an agent says it runs on. A pre-authorised claim carries both values or
/// neither. A server uses them to refuse a token it sent to another Mac. The agent
/// reports them itself, so they do not prove the hardware.
public struct EnrollmentMacIdentity: Equatable, Sendable {
  public let serialNumber: String
  /// Lower case, as the protocol requires.
  public let hardwareUUID: String

  /// Returns nil unless both values are present and the protocol accepts them, so a Mac
  /// that cannot say what it is claims without an identity instead of failing.
  public init?(serialNumber: String?, hardwareUUID: String?) {
    guard let serialNumber, let hardwareUUID,
      !serialNumber.isEmpty,
      serialNumber.utf8.count <= DeviceAuthenticationV2Limits.enrollmentPresenterSerialNumberUtf8Bytes,
      serialNumber.unicodeScalars.allSatisfy({ $0.properties.generalCategory != .control }),
      let uuid = UUID(uuidString: hardwareUUID)
    else { return nil }
    self.serialNumber = serialNumber
    self.hardwareUUID = uuid.uuidString.lowercased()
  }

  /// The members a claim carries, which are also the ones its proof covers.
  var claimMembers: [String: String] {
    ["hardwareUuid": hardwareUUID, "serialNumber": serialNumber]
  }
}

/// What the agent says about its Mac when it starts a token claim. The placement stays
/// local: a token claim does not send it.
struct EnrollmentClaimProposal: Sendable {
  let deviceName: String
  let placement: String?
  let macIdentity: EnrollmentMacIdentity?
}
