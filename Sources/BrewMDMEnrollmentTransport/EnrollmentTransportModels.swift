import BrewMDMDeviceIdentity
import BrewMDMProtocol
import Foundation

public enum EnrollmentTransportCanonicalUUID {
  public static func validate(_ value: String) -> Bool {
    UUID(uuidString: value)?.uuidString.lowercased() == value
  }
}

public struct EnrollmentOrigin: Equatable, Hashable, Sendable {
  public let url: URL

  public init(_ url: URL) throws {
    guard Self.isExactHTTPSOrigin(url) else {
      throw EnrollmentTransportError.invalidInput
    }
    self.url = url
  }

  static func isExactHTTPSOrigin(_ url: URL) -> Bool {
    guard url.baseURL == nil,
      let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
      components.scheme?.lowercased() == "https",
      let host = components.host,
      !host.isEmpty,
      components.user == nil,
      components.password == nil,
      components.percentEncodedPath.isEmpty,
      components.query == nil,
      components.fragment == nil
    else {
      return false
    }
    return true
  }
}

/// The browser origin on which an owner approves an interactive claim.
///
/// Local configuration is its only source: it is never read from a response and
/// never selects transport. It is a separate type from `EnrollmentOrigin` so
/// that neither can stand in for the other.
public struct EnrollmentApprovalOrigin: Equatable, Sendable {
  private static let approvalPath = "/activate-device"

  private let origin: String

  public init(_ origin: String) throws {
    guard EffectivePolicyProtocolV2.isCanonicalHTTPSOrigin(origin) else {
      throw EnrollmentTransportError.invalidInput
    }
    self.origin = origin
  }

  /// Diagnostic comparison only. Both origins are HTTPS; do not change how
  /// the request origin or the exact approval URL is validated.
  func isSeparate(from apiOrigin: EnrollmentOrigin) -> Bool {
    guard let approval = URLComponents(string: origin),
      let api = URLComponents(url: apiOrigin.url, resolvingAgainstBaseURL: false),
      let approvalHost = approval.host,
      let apiHost = api.host
    else { return false }
    return approvalHost.lowercased() != apiHost.lowercased()
      || (approval.port ?? 443) != (api.port ?? 443)
  }

  /// Whether `text` is this origin's approval page for `locatorCode`. The only
  /// accepted spelling is compared byte for byte, without parsing or decoding:
  /// `String` equality would also accept canonically equivalent characters.
  func isVerificationURI(_ text: String, locatorCode: String) -> Bool {
    text.utf8.elementsEqual("\(origin)\(Self.approvalPath)?code=\(locatorCode)".utf8)
  }
}

public struct EnrollmentPresentation: Equatable, Sendable {
  public let verificationURI: URL
  public let locatorCode: String
  public let expiresAt: UInt64

  public init(verificationURI: URL, locatorCode: String, expiresAt: UInt64) {
    self.verificationURI = verificationURI
    self.locatorCode = locatorCode
    self.expiresAt = expiresAt
  }
}

public struct EnrollmentReceipt: Equatable, Sendable {
  public let instanceId: String
  public let deviceId: String
  public let keyId: String
  public let deviceName: String
  public let placement: String?
  public let deviceAuthorityVersion: UInt64
  public let expectedPolicyKeyEpoch: UInt64?
  public let enrolledAt: String

  public init(
    instanceId: String,
    deviceId: String,
    keyId: String,
    deviceName: String,
    placement: String?,
    deviceAuthorityVersion: UInt64,
    expectedPolicyKeyEpoch: UInt64?,
    enrolledAt: String
  ) {
    self.instanceId = instanceId
    self.deviceId = deviceId
    self.keyId = keyId
    self.deviceName = deviceName
    self.placement = placement
    self.deviceAuthorityVersion = deviceAuthorityVersion
    self.expectedPolicyKeyEpoch = expectedPolicyKeyEpoch
    self.enrolledAt = enrolledAt
  }
}

public enum EnrollmentCredentialState: Equatable, Sendable {
  case issued
  case notReissued
}

public struct EnrollmentResult: Equatable, Sendable {
  public let receipt: EnrollmentReceipt
  public let platformPrefix: EnrollmentPlatformPrefixBinding
  public let credentialState: EnrollmentCredentialState
  public let sessionCredential: DeviceSessionCredential?
  public let approvalProvenance: EnrollmentApprovalProvenance
  package let bindingV5: DeviceEnrollmentBindingV5?

  public init(
    receipt: EnrollmentReceipt,
    platformPrefix: EnrollmentPlatformPrefixBinding
  ) {
    self.receipt = receipt
    self.platformPrefix = platformPrefix
    approvalProvenance = .interactive
    bindingV5 = nil
    credentialState = .notReissued
    sessionCredential = nil
  }

  public init(
    receipt: EnrollmentReceipt,
    platformPrefix: EnrollmentPlatformPrefixBinding,
    sessionCredential: DeviceSessionCredential
  ) {
    self.receipt = receipt
    self.platformPrefix = platformPrefix
    approvalProvenance = .interactive
    bindingV5 = nil
    credentialState = .issued
    self.sessionCredential = sessionCredential
  }

  init(
    receipt: EnrollmentReceipt,
    platformPrefix: EnrollmentPlatformPrefixBinding,
    credentialState: EnrollmentCredentialState,
    sessionCredential: DeviceSessionCredential?,
    approvalProvenance: EnrollmentApprovalProvenance = .interactive,
    bindingV5: DeviceEnrollmentBindingV5? = nil
  ) {
    self.bindingV5 = bindingV5
    self.receipt = receipt
    self.platformPrefix = platformPrefix
    self.credentialState = credentialState
    self.sessionCredential = sessionCredential
    self.approvalProvenance = approvalProvenance
  }

  public static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.receipt == rhs.receipt && lhs.platformPrefix == rhs.platformPrefix
      && lhs.credentialState == rhs.credentialState
      && lhs.approvalProvenance == rhs.approvalProvenance && lhs.bindingV5 == rhs.bindingV5
  }
}

public enum EnrollmentApprovalProvenance: Equatable, Sendable {
  case interactive
  case organisationalAuthorisation
}

public enum EnrollmentRetryState: Equatable, Sendable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  case preapproval
  case completion

  public var description: String {
    switch self {
    case .preapproval: "preapproval"
    case .completion: "completion"
    }
  }

  public var debugDescription: String { description }
}

public enum EnrollmentBlockReason: Equatable, Sendable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  case activeNameConflict

  public var description: String {
    switch self {
    case .activeNameConflict: "active-name-conflict"
    }
  }

  public var debugDescription: String { description }
}

public enum EnrollmentTransportError: Error, Equatable, Sendable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  case invalidInput
  case terminal
  /// The server refused the enrolment token. No other failure says the token cannot be used.
  case tokenRefused
  case splitOriginInteractiveClaimNotFound
  case cancelled
  case retryable(EnrollmentRetryState)
  case blocked(EnrollmentBlockReason)
  case preapprovalOutcomeUnknown
  case concurrentAction

  public var description: String {
    switch self {
    case .invalidInput: "invalid-input"
    case .terminal: "terminal"
    case .tokenRefused: "token-refused"
    case .splitOriginInteractiveClaimNotFound: "split-origin-interactive-claim-not-found"
    case .cancelled: "cancelled"
    case .retryable(let state): "retryable-\(state)"
    case .blocked(let reason): "blocked-\(reason)"
    case .preapprovalOutcomeUnknown: "preapproval-outcome-unknown"
    case .concurrentAction: "concurrent-action"
    }
  }

  public var debugDescription: String { description }
}

protocol EnrollmentCapabilityBacking: Sendable {
  func provePreapproval() async throws
  func complete() async throws -> EnrollmentResult
  func completionWasSent() async -> Bool
}

public final class PendingEnrollmentCapability: CustomStringConvertible,
  CustomDebugStringConvertible, CustomReflectable, Sendable
{
  public let presentation: EnrollmentPresentation
  let backing: any EnrollmentCapabilityBacking

  init(presentation: EnrollmentPresentation, backing: any EnrollmentCapabilityBacking) {
    self.presentation = presentation
    self.backing = backing
  }

  public func provePreapproval() async throws {
    try await backing.provePreapproval()
  }

  public func complete() async throws -> EnrollmentResult {
    try await backing.complete()
  }

  /// Whether a completion has gone to the server. Until one has, this claim cannot have
  /// enrolled the Mac, so it can be dropped for another.
  public func completionWasSent() async -> Bool {
    await backing.completionWasSent()
  }

  public var description: String { "PendingEnrollmentCapability(<redacted>)" }
  public var debugDescription: String { description }
  public var customMirror: Mirror {
    Mirror(self, children: ["value": "<redacted>"], displayStyle: .class)
  }
}

struct CreatedClaim: Sendable {
  let instanceId: String
  let claimId: String
  let claimSecret: DeviceClaimSecret
  let deviceId: String
  let keyId: String
  let presentation: EnrollmentPresentation
  let preapprovalEnvelope: DeviceAuthenticationSignedEnvelopeV2
}

struct ExpectedEnrollmentReceipt: Equatable, Sendable {
  let instanceId: String
  let claimId: String
  let deviceId: String
  let keyId: String
  let deviceName: String
  let placement: String?
  let deviceAuthorityVersion: UInt64
  let expectedPolicyKeyEpoch: UInt64?
  let approvalProvenance: EnrollmentApprovalProvenance

  init(
    instanceId: String,
    claimId: String,
    deviceId: String,
    keyId: String,
    deviceName: String,
    placement: String?,
    deviceAuthorityVersion: UInt64,
    expectedPolicyKeyEpoch: UInt64?,
    approvalProvenance: EnrollmentApprovalProvenance = .interactive
  ) {
    self.instanceId = instanceId
    self.claimId = claimId
    self.deviceId = deviceId
    self.keyId = keyId
    self.deviceName = deviceName
    self.placement = placement
    self.deviceAuthorityVersion = deviceAuthorityVersion
    self.expectedPolicyKeyEpoch = expectedPolicyKeyEpoch
    self.approvalProvenance = approvalProvenance
  }
}

enum EnrollmentApplicationModels {
  private static let completionRoute = "/agent/v1/enrollment/complete"

  static func validateHumanInput(deviceName: String, placement: String?) throws {
    guard isHumanText(
      deviceName,
      maximumBytes: DeviceAuthenticationV2Limits.deviceNameUtf8Bytes
    ) else {
      throw EnrollmentTransportError.invalidInput
    }
    if let placement,
      !isHumanText(
        placement,
        maximumBytes: DeviceAuthenticationV2Limits.placementUtf8Bytes
      )
    {
      throw EnrollmentTransportError.invalidInput
    }
  }

  static func decodeCreatedClaim(
    _ data: Data,
    trustedOrigin: EnrollmentOrigin,
    approvalOrigin: EnrollmentApprovalOrigin? = nil
  ) throws -> CreatedClaim {
    do {
      let value = try DeviceAuthenticationProtocolV2.decodeEnrollmentTransport(data)
      guard value["messageType"] as? String == "interactive-claim-created" else {
        throw EnrollmentTransportError.terminal
      }
      let instanceId = try uuid(value, "instanceId")
      let claimId = try uuid(value, "claimId")
      let deviceId = try uuid(value, "deviceId")
      let keyId = try uuid(value, "keyId")
      let locatorCode = try text(
        value,
        "locatorCode",
        maximumBytes: DeviceAuthenticationV2Limits.locatorCodeCharacters
      )
      guard isLocatorCode(locatorCode) else { throw EnrollmentTransportError.terminal }
      let verificationText = try text(
        value,
        "verificationUri",
        maximumBytes: DeviceAuthenticationV2Limits.verificationUriUtf8Bytes
      )
      guard let verificationURI = URL(string: verificationText),
        verificationURI.absoluteString == verificationText,
        isTrustedVerification(
          verificationURI,
          text: verificationText,
          locatorCode: locatorCode,
          trustedOrigin: trustedOrigin,
          approvalOrigin: approvalOrigin
        )
      else {
        throw EnrollmentTransportError.terminal
      }
      let claimSecretBytes = try DeviceAuthenticationProtocolV2.decodeCanonicalBase64URL(
        try text(
          value,
          "claimSecret",
          maximumBytes: DeviceAuthenticationV2Limits.registeredRouteUtf8Bytes
        ),
        expectedByteCount: DeviceAuthenticationV2Limits.credentialBytes
      )
      let claimSecret = try DeviceClaimSecret(bytes: claimSecretBytes)
      let envelope = DeviceAuthenticationSignedEnvelopeV2(
        instanceId: instanceId,
        proofKind: .enrollmentKeyPossession,
        challenge: try text(
          value,
          "challenge",
          maximumBytes: DeviceAuthenticationV2Limits.registeredRouteUtf8Bytes
        ),
        challengeId: try uuid(value, "challengeId"),
        deviceId: deviceId,
        keyId: keyId,
        method: try text(
          value,
          "method",
          maximumBytes: DeviceAuthenticationV2Limits.methodAsciiBytes
        ),
        registeredRoute: try text(
          value,
          "registeredRoute",
          maximumBytes: DeviceAuthenticationV2Limits.registeredRouteUtf8Bytes
        ),
        issuedAt: try integer(value, "issuedAt"),
        expiresAt: try integer(value, "challengeExpiresAt"),
        bodyDigest: try text(
          value,
          "bodyDigest",
          maximumBytes: DeviceAuthenticationV2Limits.registeredRouteUtf8Bytes
        )
      )
      _ = try DeviceAuthenticationProtocolV2.buildSignedBytes(envelope)
      return CreatedClaim(
        instanceId: instanceId,
        claimId: claimId,
        claimSecret: claimSecret,
        deviceId: deviceId,
        keyId: keyId,
        presentation: EnrollmentPresentation(
          verificationURI: verificationURI,
          locatorCode: locatorCode,
          expiresAt: try integer(value, "expiresAt")
        ),
        preapprovalEnvelope: envelope
      )
    } catch let error as EnrollmentTransportError {
      throw error
    } catch {
      throw EnrollmentTransportError.terminal
    }
  }

  static func validateProofSubmission(_ data: Data) throws {
    do {
      let value = try DeviceAuthenticationProtocolV2.decodeAuthenticationTransport(data)
      guard value["messageType"] as? String == "proof-submission" else {
        throw EnrollmentTransportError.terminal
      }
    } catch let error as EnrollmentTransportError {
      throw error
    } catch {
      throw EnrollmentTransportError.terminal
    }
  }

  /// A v3 claim always covers the exact presenter and custody, including on replay.
  static func decodePreauthorisedCreatedClaim(
    _ value: [String: Any], initiation: PreauthorisedClaimInitiationV3, expectedPlacement: String?
  ) throws -> EnrollmentTrustedClaim {
    do {
      guard value["messageType"] as? String == "preauthorized-claim-created" else {
        throw EnrollmentTransportError.terminal
      }
      let instanceId = try uuid(value, "instanceId")
      let claimId = try uuid(value, "claimId")
      let authorizationUseId = try uuid(value, "authorizationUseId")
      let challengeId = try uuid(value, "challengeId")
      let deviceId = try uuid(value, "deviceId")
      let keyId = try uuid(value, "keyId")
      let bodyDigest = try text(
        value, "bodyDigest",
        maximumBytes: DeviceAuthenticationV2Limits.registeredRouteUtf8Bytes
      )
      guard try bodyDigest == PreauthorisedEnrollmentProtocolV2.claimProofDigestV3(
        initiation, coordinates: .init(
          authorizationUseId: authorizationUseId, claimId: claimId, challengeId: challengeId,
          deviceId: deviceId, keyId: keyId)
      ) else {
        throw EnrollmentTransportError.terminal
      }
      let claimSecret = try DeviceClaimSecret(bytes:
        DeviceAuthenticationProtocolV2.decodeCanonicalBase64URL(
          try text(value, "claimSecret", maximumBytes: 64),
          expectedByteCount: DeviceAuthenticationV2Limits.credentialBytes
        ))
      let envelope = DeviceAuthenticationSignedEnvelopeV2(
        instanceId: instanceId,
        proofKind: .enrollmentKeyPossession,
        challenge: try text(value, "challenge", maximumBytes: 64),
        challengeId: challengeId,
        deviceId: deviceId,
        keyId: keyId,
        method: try text(value, "method", maximumBytes: 8),
        registeredRoute: try text(value, "registeredRoute", maximumBytes: 128),
        issuedAt: try integer(value, "issuedAt"),
        expiresAt: try integer(value, "challengeExpiresAt"),
        bodyDigest: bodyDigest
      )
      _ = try DeviceAuthenticationProtocolV2.buildSignedBytes(envelope)
      return EnrollmentTrustedClaim(
        claimId: claimId,
        instanceId: instanceId,
        claimSecret: claimSecret,
        deviceId: deviceId,
        keyId: keyId,
        publicKey: initiation.publicKey,
        deviceName: initiation.proposedDeviceName,
        placement: expectedPlacement,
        expiresAt: try integer(value, "expiresAt"),
        preapprovalEnvelope: envelope,
        approvalProvenance: .organisationalAuthorisation
      )
    } catch let error as EnrollmentTransportError {
      throw error
    } catch {
      throw EnrollmentTransportError.terminal
    }
  }

  static func decodeTokenCompletion(
    _ data: Data, claim: EnrollmentTrustedClaim, commitment: DeviceEnrollmentCommitmentSignedEnvelopeV2,
    origin: String, platformPrefix: EnrollmentPlatformPrefixBinding
  ) throws -> EnrollmentResult {
    let completion = try DeviceEnrollmentReceiptProtocolV2.decodeCompletion(data)
    let receipt = completion.receipt
    // The server alone knows the token placement. No decision relies on it.
    let held = DeviceEnrollmentHeldClaimV2(
      claimId: claim.claimId, deviceName: claim.deviceName, placement: receipt.placement, commitment: commitment)
    let binding = try DeviceEnrollmentBindingProtocolV5.makeBinding(
      origin: origin, approvalSource: .preauthorized, publicKey: claim.publicKey, held: held, receipt: receipt)
    let credential = try completion.sessionToken.map { token in
      try DeviceSessionCredential(bytes: DeviceAuthenticationProtocolV2.decodeCanonicalBase64URL(
        token, expectedByteCount: DeviceAuthenticationV2Limits.credentialBytes))
    }
    let date = Date(timeIntervalSince1970: TimeInterval(receipt.enrolledAt))
    let timestamp = ISO8601DateFormatter()
    timestamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return EnrollmentResult(
      receipt: EnrollmentReceipt(
        instanceId: receipt.instanceId, deviceId: receipt.deviceId, keyId: receipt.keyId,
        deviceName: receipt.deviceName, placement: receipt.placement,
        deviceAuthorityVersion: receipt.deviceAuthorityVersion, expectedPolicyKeyEpoch: receipt.expectedPolicyKeyEpoch,
        enrolledAt: timestamp.string(from: date)),
      platformPrefix: platformPrefix, credentialState: credential == nil ? .notReissued : .issued,
      sessionCredential: credential, approvalProvenance: .organisationalAuthorisation, bindingV5: binding)
  }

  static func decodeCompletion(
    _ data: Data,
    expected: ExpectedEnrollmentReceipt,
    platformPrefix: EnrollmentPlatformPrefixBinding
  ) throws -> EnrollmentResult {
    do {
      let value = try object(data)
      let state = try text(value, "credentialState", maximumBytes: 16)
      switch state {
      case "issued":
        try exactKeys(value, ["credentialState", "receipt", "session"])
      case "not-reissued":
        try exactKeys(value, ["credentialState", "receipt"])
      default:
        throw EnrollmentTransportError.terminal
      }

      let receiptValue = try nestedObject(value, "receipt")
      try exactKeys(receiptValue, [
        "instanceId", "claimId", "deviceId", "keyId", "sessionId", "deviceName",
        "placement", "deviceAuthorityVersion", "expectedPolicyKeyEpoch", "enrolledAt",
        "sessionIdleExpiresAt", "sessionAbsoluteExpiresAt",
      ])
      let instanceId = try uuid(receiptValue, "instanceId")
      let claimId = try uuid(receiptValue, "claimId")
      let deviceId = try uuid(receiptValue, "deviceId")
      let keyId = try uuid(receiptValue, "keyId")
      _ = try uuid(receiptValue, "sessionId")
      let deviceName = try humanText(
        receiptValue,
        "deviceName",
        maximumBytes: DeviceAuthenticationV2Limits.deviceNameUtf8Bytes
      )
      let placement = try nullableHumanText(
        receiptValue,
        "placement",
        maximumBytes: DeviceAuthenticationV2Limits.placementUtf8Bytes
      )
      let deviceAuthorityVersion = try positiveSafeInteger(
        receiptValue,
        "deviceAuthorityVersion"
      )
      let expectedPolicyKeyEpoch = try nullablePositiveSafeInteger(
        receiptValue,
        "expectedPolicyKeyEpoch"
      )
      // The token fixes the placement, and only the receipt says what it is.
      let placementIsExpected =
        expected.approvalProvenance == .organisationalAuthorisation || placement == expected.placement
      guard instanceId == expected.instanceId,
        claimId == expected.claimId,
        deviceId == expected.deviceId,
        keyId == expected.keyId,
        deviceName == expected.deviceName,
        placementIsExpected,
        deviceAuthorityVersion == expected.deviceAuthorityVersion,
        expectedPolicyKeyEpoch == expected.expectedPolicyKeyEpoch
      else {
        throw EnrollmentTransportError.terminal
      }

      let enrolledAt = try timestamp(receiptValue, "enrolledAt")
      let idleExpiresAt = try timestamp(receiptValue, "sessionIdleExpiresAt")
      let absoluteExpiresAt = try timestamp(receiptValue, "sessionAbsoluteExpiresAt")
      guard idleExpiresAt.milliseconds
        == enrolledAt.milliseconds
          + Int64(DeviceAuthenticationV2Limits.deviceSessionIdleLifetimeSeconds) * 1_000,
        absoluteExpiresAt.milliseconds
          == enrolledAt.milliseconds
            + Int64(DeviceAuthenticationV2Limits.deviceSessionAbsoluteLifetimeSeconds) * 1_000
      else {
        throw EnrollmentTransportError.terminal
      }

      let sessionCredential: DeviceSessionCredential?
      if state == "issued" {
        let session = try nestedObject(value, "session")
        sessionCredential = try validateSession(
          session,
          enrolledAt: enrolledAt.milliseconds,
          idleExpiresAt: idleExpiresAt.milliseconds,
          absoluteExpiresAt: absoluteExpiresAt.milliseconds
        )
      } else {
        sessionCredential = nil
      }

      return EnrollmentResult(receipt: EnrollmentReceipt(
        instanceId: instanceId,
        deviceId: deviceId,
        keyId: keyId,
        deviceName: deviceName,
        placement: placement,
        deviceAuthorityVersion: deviceAuthorityVersion,
        expectedPolicyKeyEpoch: expectedPolicyKeyEpoch,
        enrolledAt: enrolledAt.text
      ), platformPrefix: platformPrefix,
        credentialState: state == "issued" ? .issued : .notReissued,
        sessionCredential: sessionCredential,
        approvalProvenance: expected.approvalProvenance)
    } catch let error as EnrollmentTransportError {
      throw error
    } catch {
      throw EnrollmentTransportError.terminal
    }
  }

  private static func validateSession(
    _ value: [String: Any],
    enrolledAt: Int64,
    idleExpiresAt: Int64,
    absoluteExpiresAt: Int64
  ) throws -> DeviceSessionCredential {
    try exactKeys(value, [
      "messageType", "protocolVersion", "authorizationScheme", "sessionToken", "issuedAt",
      "idleExpiresAt", "expiresAt",
    ])
    let encoded = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    let validated = try DeviceAuthenticationProtocolV2.decodeAuthenticationTransport(encoded)
    guard validated["messageType"] as? String == "device-session",
      let token = validated["sessionToken"] as? String
    else {
      throw EnrollmentTransportError.terminal
    }
    guard try integer(value, "issuedAt") * 1_000 == enrolledAt,
      try integer(value, "idleExpiresAt") * 1_000 == idleExpiresAt,
      try integer(value, "expiresAt") * 1_000 == absoluteExpiresAt
    else {
      throw EnrollmentTransportError.terminal
    }
    return try DeviceSessionCredential(
      bytes: DeviceAuthenticationProtocolV2.decodeCanonicalBase64URL(
        token,
        expectedByteCount: DeviceAuthenticationV2Limits.credentialBytes
      )
    )
  }

  private static func object(_ data: Data) throws -> [String: Any] {
    guard data.count <= DeviceAuthenticationV2Limits.authenticationIngressBytes else {
      throw EnrollmentTransportError.terminal
    }
    try EnrollmentJSONPreflight.validate(data)
    guard let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw EnrollmentTransportError.terminal
    }
    return value
  }

  private static func exactKeys(_ value: [String: Any], _ keys: [String]) throws {
    guard Set(value.keys) == Set(keys) else { throw EnrollmentTransportError.terminal }
  }

  private static func nestedObject(_ value: [String: Any], _ key: String) throws -> [String: Any] {
    guard let nested = value[key] as? [String: Any] else {
      throw EnrollmentTransportError.terminal
    }
    return nested
  }

  private static func text(
    _ value: [String: Any],
    _ key: String,
    maximumBytes: Int
  ) throws -> String {
    guard let field = value[key] as? String,
      !field.isEmpty,
      field.utf8.count <= maximumBytes,
      hasNoControlCharacters(field)
    else {
      throw EnrollmentTransportError.terminal
    }
    return field
  }

  private static func humanText(
    _ value: [String: Any],
    _ key: String,
    maximumBytes: Int
  ) throws -> String {
    let field = try text(value, key, maximumBytes: maximumBytes)
    guard isHumanText(field, maximumBytes: maximumBytes) else {
      throw EnrollmentTransportError.terminal
    }
    return field
  }

  private static func nullableHumanText(
    _ value: [String: Any],
    _ key: String,
    maximumBytes: Int
  ) throws -> String? {
    if value[key] is NSNull { return nil }
    return try humanText(value, key, maximumBytes: maximumBytes)
  }

  private static func integer(_ value: [String: Any], _ key: String) throws -> UInt64 {
    guard let number = value[key] as? NSNumber,
      CFGetTypeID(number) != CFBooleanGetTypeID(),
      number.doubleValue >= 0,
      number.doubleValue.rounded(.towardZero) == number.doubleValue,
      number.doubleValue <= Double(DeviceAuthenticationV2Limits.maximumUnixSeconds)
    else {
      throw EnrollmentTransportError.terminal
    }
    return number.uint64Value
  }

  private static func positiveSafeInteger(
    _ value: [String: Any],
    _ key: String
  ) throws -> UInt64 {
    guard let number = value[key] as? NSNumber,
      CFGetTypeID(number) != CFBooleanGetTypeID(),
      number.doubleValue >= Double(DeviceEnrollmentCommitmentV1Limits.minimumPositiveInteger),
      number.doubleValue.rounded(.towardZero) == number.doubleValue,
      number.doubleValue <= Double(DeviceEnrollmentCommitmentV1Limits.maximumSafeInteger)
    else {
      throw EnrollmentTransportError.terminal
    }
    return number.uint64Value
  }

  private static func nullablePositiveSafeInteger(
    _ value: [String: Any],
    _ key: String
  ) throws -> UInt64? {
    if value[key] is NSNull { return nil }
    return try positiveSafeInteger(value, key)
  }

  private static func uuid(_ value: [String: Any], _ key: String) throws -> String {
    let field = try text(value, key, maximumBytes: 36)
    guard EnrollmentTransportCanonicalUUID.validate(field) else {
      throw EnrollmentTransportError.terminal
    }
    return field
  }

  private static func timestamp(
    _ value: [String: Any],
    _ key: String
  ) throws -> (text: String, milliseconds: Int64) {
    let field = try text(value, key, maximumBytes: 24)
    guard field.range(
      of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$"#,
      options: .regularExpression
    ) != nil
    else {
      throw EnrollmentTransportError.terminal
    }
    let formatter = DateFormatter()
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'"
    guard let date = formatter.date(from: field), formatter.string(from: date) == field else {
      throw EnrollmentTransportError.terminal
    }
    return (field, Int64((date.timeIntervalSince1970 * 1_000).rounded()))
  }

  private static func isHumanText(_ value: String, maximumBytes: Int) -> Bool {
    !value.isEmpty && value.utf8.count <= maximumBytes && hasNoControlCharacters(value)
  }

  private static func hasNoControlCharacters(_ value: String) -> Bool {
    value.unicodeScalars.allSatisfy {
      $0.value > 0x1f && !(0x7f...0x9f).contains($0.value)
    }
  }

  private static func isLocatorCode(_ value: String) -> Bool {
    value.range(of: #"^[0-9A-HJKMNP-TV-Z]{8}$"#, options: .regularExpression) != nil
  }

  /// Exactly one origin is trusted: a configured approval origin replaces the API
  /// origin, so a URI on the API origin is then refused like any other.
  private static func isTrustedVerification(
    _ url: URL,
    text: String,
    locatorCode: String,
    trustedOrigin: EnrollmentOrigin,
    approvalOrigin: EnrollmentApprovalOrigin?
  ) -> Bool {
    if let approvalOrigin {
      return approvalOrigin.isVerificationURI(text, locatorCode: locatorCode)
    }
    return isTrustedVerificationURI(url, origin: trustedOrigin, locatorCode: locatorCode)
  }

  private static func isTrustedVerificationURI(
    _ url: URL,
    origin: EnrollmentOrigin,
    locatorCode: String
  ) -> Bool {
    guard url.baseURL == nil,
      let candidate = URLComponents(url: url, resolvingAgainstBaseURL: false),
      let trusted = URLComponents(url: origin.url, resolvingAgainstBaseURL: false),
      candidate.scheme?.lowercased() == trusted.scheme?.lowercased(),
      candidate.host?.lowercased() == trusted.host?.lowercased(),
      candidate.port == trusted.port,
      candidate.user == nil,
      candidate.password == nil,
      candidate.fragment == nil,
      candidate.queryItems == [URLQueryItem(name: "code", value: locatorCode)]
    else {
      return false
    }
    return true
  }
}

struct EnrollmentJSONPreflight {
  private let source: String
  private var index: String.Index
  private var nodeCount = 0

  private init(source: String) {
    self.source = source
    index = source.startIndex
  }

  static func validate(_ data: Data) throws {
    guard let source = String(data: data, encoding: .utf8), !source.hasPrefix("\u{feff}") else {
      throw EnrollmentTransportError.terminal
    }
    var parser = Self(source: source)
    try parser.skipWhitespace()
    try parser.parseValue(containerDepth: 0)
    try parser.skipWhitespace()
    guard parser.index == source.endIndex else { throw EnrollmentTransportError.terminal }
  }

  private mutating func skipWhitespace() throws {
    while index < source.endIndex, source[index].isWhitespace {
      index = source.index(after: index)
    }
  }

  private mutating func parseValue(containerDepth: Int) throws {
    guard nodeCount < DeviceAuthenticationV2Limits.aggregateJsonNodes else {
      throw EnrollmentTransportError.terminal
    }
    nodeCount += 1
    guard index < source.endIndex else { throw EnrollmentTransportError.terminal }
    switch source[index] {
    case "{":
      let nextDepth = containerDepth + 1
      guard nextDepth <= DeviceAuthenticationV2Limits.nestingDepth else {
        throw EnrollmentTransportError.terminal
      }
      try parseObject(containerDepth: nextDepth)
    case "[":
      let nextDepth = containerDepth + 1
      guard nextDepth <= DeviceAuthenticationV2Limits.nestingDepth else {
        throw EnrollmentTransportError.terminal
      }
      try parseArray(containerDepth: nextDepth)
    case "\"": _ = try parseString()
    default:
      while index < source.endIndex,
        !source[index].isWhitespace,
        ![",", "]", "}"].contains(source[index])
      {
        index = source.index(after: index)
      }
    }
  }

  private mutating func parseObject(containerDepth: Int) throws {
    index = source.index(after: index)
    try skipWhitespace()
    var keys = Set<String>()
    if index < source.endIndex, source[index] == "}" {
      index = source.index(after: index)
      return
    }
    while true {
      let key = try parseString()
      guard keys.insert(key).inserted else { throw EnrollmentTransportError.terminal }
      try skipWhitespace()
      guard index < source.endIndex, source[index] == ":" else {
        throw EnrollmentTransportError.terminal
      }
      index = source.index(after: index)
      try skipWhitespace()
      try parseValue(containerDepth: containerDepth)
      try skipWhitespace()
      guard index < source.endIndex else { throw EnrollmentTransportError.terminal }
      if source[index] == "}" {
        index = source.index(after: index)
        return
      }
      guard source[index] == "," else { throw EnrollmentTransportError.terminal }
      index = source.index(after: index)
      try skipWhitespace()
    }
  }

  private mutating func parseArray(containerDepth: Int) throws {
    index = source.index(after: index)
    try skipWhitespace()
    if index < source.endIndex, source[index] == "]" {
      index = source.index(after: index)
      return
    }
    while true {
      try parseValue(containerDepth: containerDepth)
      try skipWhitespace()
      guard index < source.endIndex else { throw EnrollmentTransportError.terminal }
      if source[index] == "]" {
        index = source.index(after: index)
        return
      }
      guard source[index] == "," else { throw EnrollmentTransportError.terminal }
      index = source.index(after: index)
      try skipWhitespace()
    }
  }

  private mutating func parseString() throws -> String {
    guard index < source.endIndex, source[index] == "\"" else {
      throw EnrollmentTransportError.terminal
    }
    let start = index
    index = source.index(after: index)
    var escaped = false
    while index < source.endIndex {
      let character = source[index]
      index = source.index(after: index)
      if escaped {
        escaped = false
      } else if character == "\\" {
        escaped = true
      } else if character == "\"" {
        let literal = String(source[start..<index])
        guard let decoded = try? JSONDecoder().decode(String.self, from: Data(literal.utf8)) else {
          throw EnrollmentTransportError.terminal
        }
        return decoded
      }
    }
    throw EnrollmentTransportError.terminal
  }
}
