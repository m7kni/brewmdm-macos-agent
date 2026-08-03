import BrewMDMDeviceIdentity
import BrewMDMProtocol
import Foundation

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
  public let organizationId: String
  public let deviceId: String
  public let keyId: String
  public let deviceName: String
  public let placement: String?
  public let enrolledAt: String

  public init(
    organizationId: String,
    deviceId: String,
    keyId: String,
    deviceName: String,
    placement: String?,
    enrolledAt: String
  ) {
    self.organizationId = organizationId
    self.deviceId = deviceId
    self.keyId = keyId
    self.deviceName = deviceName
    self.placement = placement
    self.enrolledAt = enrolledAt
  }
}

public struct EnrollmentResult: Equatable, Sendable {
  public let receipt: EnrollmentReceipt

  public init(receipt: EnrollmentReceipt) {
    self.receipt = receipt
  }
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

public enum EnrollmentTransportError: Error, Equatable, Sendable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  case invalidInput
  case terminal
  case cancelled
  case retryable(EnrollmentRetryState)
  case preapprovalOutcomeUnknown
  case concurrentAction

  public var description: String {
    switch self {
    case .invalidInput: "invalid-input"
    case .terminal: "terminal"
    case .cancelled: "cancelled"
    case .retryable(let state): "retryable-\(state)"
    case .preapprovalOutcomeUnknown: "preapproval-outcome-unknown"
    case .concurrentAction: "concurrent-action"
    }
  }

  public var debugDescription: String { description }
}

protocol EnrollmentCapabilityBacking: Sendable {
  func provePreapproval() async throws
  func complete() async throws -> EnrollmentResult
}

public final class PendingEnrollmentCapability: CustomStringConvertible,
  CustomDebugStringConvertible, CustomReflectable, @unchecked Sendable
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

  public var description: String { "PendingEnrollmentCapability(<redacted>)" }
  public var debugDescription: String { description }
  public var customMirror: Mirror {
    Mirror(self, children: ["value": "<redacted>"], displayStyle: .class)
  }
}

struct CreatedClaim: Sendable {
  let claimId: String
  let claimSecret: DeviceClaimSecret
  let deviceId: String
  let keyId: String
  let presentation: EnrollmentPresentation
  let preapprovalEnvelope: DeviceAuthenticationSignedEnvelopeV1
}

struct ExpectedEnrollmentReceipt: Equatable, Sendable {
  let claimId: String
  let deviceId: String
  let keyId: String
  let deviceName: String
  let placement: String?

  init(
    claimId: String,
    deviceId: String,
    keyId: String,
    deviceName: String,
    placement: String?
  ) {
    self.claimId = claimId
    self.deviceId = deviceId
    self.keyId = keyId
    self.deviceName = deviceName
    self.placement = placement
  }
}

enum EnrollmentApplicationModels {
  private static let maximumBodyBytes = 8_192
  private static let maximumUnixSeconds: UInt64 = 253_402_300_799
  private static let completionRoute = "/agent/v1/enrollment/complete"

  static func validateHumanInput(deviceName: String, placement: String?) throws {
    guard isHumanText(deviceName, maximumBytes: 128) else {
      throw EnrollmentTransportError.invalidInput
    }
    if let placement, !isHumanText(placement, maximumBytes: 256) {
      throw EnrollmentTransportError.invalidInput
    }
  }

  static func decodeCreatedClaim(
    _ data: Data,
    trustedOrigin: EnrollmentOrigin
  ) throws -> CreatedClaim {
    do {
      let value = try object(data)
      try exactKeys(value, [
        "messageType", "protocolVersion", "claimId", "claimSecret", "locatorCode",
        "verificationUri", "expiresAt", "challenge", "challengeId", "deviceId", "keyId",
        "method", "registeredRoute", "issuedAt", "challengeExpiresAt", "bodyDigest",
      ])
      guard try text(value, "messageType", maximumBytes: 64) == "interactive-claim-created",
        try integer(value, "protocolVersion") == 1
      else {
        throw EnrollmentTransportError.terminal
      }
      let claimId = try uuid(value, "claimId")
      let deviceId = try uuid(value, "deviceId")
      let keyId = try uuid(value, "keyId")
      let locatorCode = try text(value, "locatorCode", maximumBytes: 8)
      guard isLocatorCode(locatorCode) else { throw EnrollmentTransportError.terminal }
      let verificationText = try text(value, "verificationUri", maximumBytes: 2_048)
      guard let verificationURI = URL(string: verificationText),
        verificationURI.absoluteString == verificationText,
        isTrustedVerificationURI(verificationURI, origin: trustedOrigin, locatorCode: locatorCode)
      else {
        throw EnrollmentTransportError.terminal
      }
      let claimSecretBytes = try DeviceAuthenticationProtocolV1.decodeCanonicalBase64URL(
        text(value, "claimSecret", maximumBytes: 43),
        expectedByteCount: 32
      )
      let claimSecret = try DeviceClaimSecret(bytes: claimSecretBytes)
      let envelope = DeviceAuthenticationSignedEnvelopeV1(
        proofKind: .enrollmentKeyPossession,
        challenge: try text(value, "challenge", maximumBytes: 43),
        challengeId: try uuid(value, "challengeId"),
        deviceId: deviceId,
        keyId: keyId,
        method: try text(value, "method", maximumBytes: 16),
        registeredRoute: try text(value, "registeredRoute", maximumBytes: 128),
        issuedAt: try integer(value, "issuedAt"),
        expiresAt: try integer(value, "challengeExpiresAt"),
        bodyDigest: try text(value, "bodyDigest", maximumBytes: 43)
      )
      _ = try DeviceAuthenticationProtocolV1.buildSignedBytes(envelope)
      return CreatedClaim(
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
      let value = try object(data)
      try exactKeys(value, [
        "messageType", "protocolVersion", "proofKind", "challenge", "challengeId", "deviceId",
        "keyId", "method", "registeredRoute", "issuedAt", "expiresAt", "bodyDigest",
        "signature",
      ])
      guard try text(value, "messageType", maximumBytes: 64) == "proof-submission",
        try integer(value, "protocolVersion") == 1,
        try text(value, "proofKind", maximumBytes: 25) == "enrollment-key-possession"
      else {
        throw EnrollmentTransportError.terminal
      }
      let envelope = DeviceAuthenticationSignedEnvelopeV1(
        proofKind: .enrollmentKeyPossession,
        challenge: try text(value, "challenge", maximumBytes: 43),
        challengeId: try uuid(value, "challengeId"),
        deviceId: try uuid(value, "deviceId"),
        keyId: try uuid(value, "keyId"),
        method: try text(value, "method", maximumBytes: 16),
        registeredRoute: try text(value, "registeredRoute", maximumBytes: 128),
        issuedAt: try integer(value, "issuedAt"),
        expiresAt: try integer(value, "expiresAt"),
        bodyDigest: try text(value, "bodyDigest", maximumBytes: 43)
      )
      _ = try DeviceAuthenticationProtocolV1.buildSignedBytes(envelope)
      _ = try DeviceAuthenticationProtocolV1.validateP1363Signature(
        text(value, "signature", maximumBytes: 86)
      )
    } catch let error as EnrollmentTransportError {
      throw error
    } catch {
      throw EnrollmentTransportError.terminal
    }
  }

  static func decodeCompletion(
    _ data: Data,
    expected: ExpectedEnrollmentReceipt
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
        "organizationId", "claimId", "deviceId", "keyId", "sessionId", "deviceName",
        "placement", "enrolledAt", "sessionIdleExpiresAt", "sessionAbsoluteExpiresAt",
      ])
      let organizationId = try uuid(receiptValue, "organizationId")
      let claimId = try uuid(receiptValue, "claimId")
      let deviceId = try uuid(receiptValue, "deviceId")
      let keyId = try uuid(receiptValue, "keyId")
      _ = try uuid(receiptValue, "sessionId")
      let deviceName = try humanText(receiptValue, "deviceName", maximumBytes: 128)
      let placement = try nullableHumanText(receiptValue, "placement", maximumBytes: 256)
      guard claimId == expected.claimId,
        deviceId == expected.deviceId,
        keyId == expected.keyId,
        deviceName == expected.deviceName,
        placement == expected.placement
      else {
        throw EnrollmentTransportError.terminal
      }

      let enrolledAt = try timestamp(receiptValue, "enrolledAt")
      let idleExpiresAt = try timestamp(receiptValue, "sessionIdleExpiresAt")
      let absoluteExpiresAt = try timestamp(receiptValue, "sessionAbsoluteExpiresAt")
      guard idleExpiresAt.milliseconds == enrolledAt.milliseconds + 300_000,
        absoluteExpiresAt.milliseconds == enrolledAt.milliseconds + 900_000
      else {
        throw EnrollmentTransportError.terminal
      }

      if state == "issued" {
        let session = try nestedObject(value, "session")
        try validateSession(
          session,
          enrolledAt: enrolledAt.milliseconds,
          idleExpiresAt: idleExpiresAt.milliseconds,
          absoluteExpiresAt: absoluteExpiresAt.milliseconds
        )
      }

      return EnrollmentResult(receipt: EnrollmentReceipt(
        organizationId: organizationId,
        deviceId: deviceId,
        keyId: keyId,
        deviceName: deviceName,
        placement: placement,
        enrolledAt: enrolledAt.text
      ))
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
  ) throws {
    try exactKeys(value, [
      "messageType", "protocolVersion", "authorizationScheme", "sessionToken", "issuedAt",
      "idleExpiresAt", "expiresAt",
    ])
    guard try text(value, "messageType", maximumBytes: 64) == "device-session",
      try integer(value, "protocolVersion") == 1,
      try text(value, "authorizationScheme", maximumBytes: 16) == "Bearer"
    else {
      throw EnrollmentTransportError.terminal
    }
    _ = try DeviceAuthenticationProtocolV1.decodeCanonicalBase64URL(
      text(value, "sessionToken", maximumBytes: 43),
      expectedByteCount: 32
    )
    guard try integer(value, "issuedAt") * 1_000 == enrolledAt,
      try integer(value, "idleExpiresAt") * 1_000 == idleExpiresAt,
      try integer(value, "expiresAt") * 1_000 == absoluteExpiresAt
    else {
      throw EnrollmentTransportError.terminal
    }
  }

  private static func object(_ data: Data) throws -> [String: Any] {
    guard data.count <= maximumBodyBytes else { throw EnrollmentTransportError.terminal }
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
      number.doubleValue <= Double(maximumUnixSeconds)
    else {
      throw EnrollmentTransportError.terminal
    }
    return number.uint64Value
  }

  private static func uuid(_ value: [String: Any], _ key: String) throws -> String {
    let field = try text(value, key, maximumBytes: 36)
    guard let parsed = UUID(uuidString: field), parsed.uuidString.lowercased() == field else {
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
  private static let maximumNestingDepth = 8
  private static let maximumNodes = 4_096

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
    guard nodeCount < Self.maximumNodes else { throw EnrollmentTransportError.terminal }
    nodeCount += 1
    guard index < source.endIndex else { throw EnrollmentTransportError.terminal }
    switch source[index] {
    case "{":
      let nextDepth = containerDepth + 1
      guard nextDepth <= Self.maximumNestingDepth else { throw EnrollmentTransportError.terminal }
      try parseObject(containerDepth: nextDepth)
    case "[":
      let nextDepth = containerDepth + 1
      guard nextDepth <= Self.maximumNestingDepth else { throw EnrollmentTransportError.terminal }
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
