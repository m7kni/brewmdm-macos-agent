import BrewMDMDeviceIdentity
import BrewMDMPolicy
import BrewMDMProtocol
import CryptoKit
import Foundation

public protocol DeviceSessionAcquiring: Sendable {
  func acquireSession() async throws -> DeviceSessionCredential
  func invalidateSession(rejectedCredential: DeviceSessionCredential) async
}

extension DeviceSessionAcquiring {
  public func invalidateSession(rejectedCredential: DeviceSessionCredential) async {}
}

public struct DeviceSessionRetryAfter: Equatable, Sendable {
  public static let maximumDelaySeconds = UInt64(ReportingRetryPolicy.maximumDelay)

  public let delaySeconds: UInt64

  public init?(delaySeconds: UInt64) {
    guard delaySeconds <= Self.maximumDelaySeconds else { return nil }
    self.delaySeconds = delaySeconds
  }

  fileprivate init?(headerValue: String?, now: Date) {
    guard let headerValue else { return nil }
    if headerValue.utf8.allSatisfy({ (0x30 ... 0x39).contains($0) }),
      (headerValue == "0" || headerValue.first != "0"),
      let seconds = UInt64(headerValue),
      let retryAfter = Self(delaySeconds: seconds)
    {
      self = retryAfter
      return
    }

    let formatter = DateFormatter()
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
    formatter.isLenient = false
    guard let date = formatter.date(from: headerValue),
      formatter.string(from: date) == headerValue
    else {
      return nil
    }
    let delay = max(0, date.timeIntervalSince(now))
    guard delay <= TimeInterval(Self.maximumDelaySeconds) else { return nil }
    self.delaySeconds = UInt64(delay.rounded(.up))
  }
}

public enum DeviceSessionAcquisitionError: Error, Equatable, Sendable,
  CustomStringConvertible, CustomDebugStringConvertible
{
  case retryable(retryAfter: DeviceSessionRetryAfter?)
  case terminal
  case cancelled

  public var description: String {
    switch self {
    case .retryable:
      "retryable"
    case .terminal:
      "terminal"
    case .cancelled:
      "cancelled"
    }
  }

  public var debugDescription: String { description }
}

public struct DeviceSessionClient: DeviceSessionAcquiring, Sendable {
  private static let sessionRoute = "/agent/v1/authentication/session"

  private let instanceId: String
  private let deviceId: String
  private let keyId: String
  private let proofBuilder: DeviceIdentityProofBuilder
  private let transport: any AgentHTTPTransport
  private let idempotencyKey: @Sendable () throws -> String
  private let now: @Sendable () -> Date

  public init(
    instanceId: String,
    deviceId: String,
    keyId: String,
    proofBuilder: DeviceIdentityProofBuilder,
    transport: any AgentHTTPTransport,
    idempotencyKey: @escaping @Sendable () throws -> String,
    now: @escaping @Sendable () -> Date = Date.init
  ) {
    self.instanceId = instanceId
    self.deviceId = deviceId
    self.keyId = keyId
    self.proofBuilder = proofBuilder
    self.transport = transport
    self.idempotencyKey = idempotencyKey
    self.now = now
  }

  public func acquireSession() async throws -> DeviceSessionCredential {
    do {
      try Task.checkCancellation()
      guard Self.isCanonicalUUID(instanceId),
        Self.isCanonicalUUID(deviceId),
        Self.isCanonicalUUID(keyId)
      else {
        throw DeviceSessionAcquisitionError.terminal
      }

      var candidateBytes = try ReaderCandidateCodecV10.encode(
        ReaderCapabilityCandidateV10(deviceId: deviceId, keyId: keyId)
      )
      var challengeResponse = try await transport.challenge(body: candidateBytes)
      if Self.needsScriptReader(challengeResponse) {
        try Task.checkCancellation()
        candidateBytes = try ReaderCandidateCodecV9.encode(
          ReaderCapabilityCandidateV9(deviceId: deviceId, keyId: keyId)
        )
        challengeResponse = try await transport.challenge(body: candidateBytes)
      }
      guard challengeResponse.statusCode == 200 else {
        throw httpFailure(challengeResponse)
      }
      try Task.checkCancellation()
      let envelope = try challengeEnvelope(
        responseBody: challengeResponse.body,
        candidateBytes: candidateBytes
      )
      let proof = try await proofBuilder.makeProof(envelope: envelope)
      let submission = try Self.encodeJSON([
        "messageType": "proof-submission",
        "protocolVersion": DeviceAuthenticationV2Limits.protocolVersion,
        "challenge": envelope.challenge,
        "challengeId": envelope.challengeId,
        "deviceId": envelope.deviceId,
        "keyId": envelope.keyId,
        "bodyDigest": envelope.bodyDigest,
        "signature": proof.signature,
      ])
      let key = try idempotencyKey()
      guard Self.isCanonicalIdempotencyKey(key) else {
        throw DeviceSessionAcquisitionError.terminal
      }
      let sessionResponse = try await transport.session(
        body: submission,
        idempotencyKey: key
      )
      guard sessionResponse.statusCode == 200 else {
        throw sessionHTTPFailure(sessionResponse)
      }
      try Task.checkCancellation()
      return try issuedCredential(
        responseBody: sessionResponse.body,
        challengeId: envelope.challengeId
      )
    } catch let error as DeviceSessionAcquisitionError {
      throw error
    } catch let error as AgentHTTPTransportError {
      switch error {
      case .cancelled:
        throw DeviceSessionAcquisitionError.cancelled
      case .transportFailed:
        throw DeviceSessionAcquisitionError.retryable(retryAfter: nil)
      default:
        throw DeviceSessionAcquisitionError.terminal
      }
    } catch is CancellationError {
      throw DeviceSessionAcquisitionError.cancelled
    } catch {
      if Task.isCancelled {
        throw DeviceSessionAcquisitionError.cancelled
      }
      throw DeviceSessionAcquisitionError.terminal
    }
  }

  /// The v10 reader needs an enrolment pair the server has confirmed. Without
  /// one it answers 409 `reader-pair-required`, and a server older than v10
  /// answers 400 to a candidate it does not know. Either way the v9 reader still
  /// gets this Mac its policy and scripts, without managed tap trust. Each new
  /// session offers v10 again, so a later pair is picked up without a restart.
  private static func needsScriptReader(_ response: AgentHTTPResponse) -> Bool {
    if response.statusCode == 400 { return true }
    guard response.statusCode == 409,
      let object = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any]
    else { return false }
    return object["error"] as? String == "reader-pair-required"
  }

  private func challengeEnvelope(
    responseBody: Data,
    candidateBytes: Data
  ) throws -> DeviceAuthenticationSignedEnvelopeV2 {
    let value = try DeviceAuthenticationProtocolV2.decodeAuthenticationTransport(responseBody)
    guard value["messageType"] as? String == "proof-challenge",
      (value["protocolVersion"] as? NSNumber)?.intValue
        == DeviceAuthenticationV2Limits.protocolVersion,
      value["instanceId"] as? String == instanceId,
      value["proofKind"] as? String == DeviceAuthenticationProofKindV2.deviceSession.rawValue,
      let challenge = value["challenge"] as? String,
      let challengeId = value["challengeId"] as? String,
      value["deviceId"] as? String == deviceId,
      value["keyId"] as? String == keyId,
      value["method"] as? String == "POST",
      value["registeredRoute"] as? String == Self.sessionRoute,
      let issuedAt = (value["issuedAt"] as? NSNumber)?.uint64Value,
      let expiresAt = (value["expiresAt"] as? NSNumber)?.uint64Value,
      let bodyDigest = value["bodyDigest"] as? String,
      bodyDigest == Self.digest(candidateBytes)
    else {
      throw DeviceSessionAcquisitionError.terminal
    }
    return DeviceAuthenticationSignedEnvelopeV2(
      instanceId: instanceId,
      proofKind: .deviceSession,
      challenge: challenge,
      challengeId: challengeId,
      deviceId: deviceId,
      keyId: keyId,
      method: "POST",
      registeredRoute: Self.sessionRoute,
      issuedAt: issuedAt,
      expiresAt: expiresAt,
      bodyDigest: bodyDigest
    )
  }

  private func issuedCredential(
    responseBody: Data,
    challengeId: String
  ) throws -> DeviceSessionCredential {
    let decoded = try Self.decodeJSONObject(responseBody)
    guard Set(decoded.keys) == ["credentialState", "receipt", "session"],
      decoded["credentialState"] as? String == "issued",
      let receipt = decoded["receipt"] as? [String: Any],
      let session = decoded["session"] as? [String: Any],
      Set(receipt.keys) == [
        "instanceId", "deviceId", "keyId", "challengeId", "sessionId",
        "issuedAt", "idleExpiresAt", "absoluteExpiresAt",
      ],
      receipt["deviceId"] as? String == deviceId,
      receipt["keyId"] as? String == keyId,
      receipt["challengeId"] as? String == challengeId,
      receipt["instanceId"] as? String == instanceId,
      let sessionId = receipt["sessionId"] as? String,
      Self.isCanonicalUUID(sessionId),
      let receiptIssuedAt = Self.canonicalUnixSeconds(receipt["issuedAt"]),
      let receiptIdleExpiresAt = Self.canonicalUnixSeconds(receipt["idleExpiresAt"]),
      let receiptAbsoluteExpiresAt = Self.canonicalUnixSeconds(receipt["absoluteExpiresAt"]),
      receiptIdleExpiresAt
        == receiptIssuedAt
          + UInt64(DeviceAuthenticationV2Limits.deviceSessionIdleLifetimeSeconds),
      receiptAbsoluteExpiresAt
        == receiptIssuedAt
          + UInt64(DeviceAuthenticationV2Limits.deviceSessionAbsoluteLifetimeSeconds)
    else {
      throw DeviceSessionAcquisitionError.terminal
    }

    let sessionBytes = try Self.encodeJSON(session)
    let validated = try DeviceAuthenticationProtocolV2.decodeAuthenticationTransport(sessionBytes)
    guard validated["messageType"] as? String == "device-session",
      let token = validated["sessionToken"] as? String,
      let issuedAt = (validated["issuedAt"] as? NSNumber)?.uint64Value,
      let idleExpiresAt = (validated["idleExpiresAt"] as? NSNumber)?.uint64Value,
      let absoluteExpiresAt = (validated["expiresAt"] as? NSNumber)?.uint64Value,
      issuedAt == receiptIssuedAt,
      idleExpiresAt == receiptIdleExpiresAt,
      absoluteExpiresAt == receiptAbsoluteExpiresAt
    else {
      throw DeviceSessionAcquisitionError.terminal
    }
    return try DeviceSessionCredential(
      bytes: DeviceAuthenticationProtocolV2.decodeCanonicalBase64URL(
        token,
        expectedByteCount: DeviceAuthenticationV2Limits.credentialBytes
      )
    )
  }

  private func httpFailure(
    _ response: AgentHTTPResponse
  ) -> DeviceSessionAcquisitionError {
    // A retry starts again from a new challenge, so it never resends a used proof.
    guard response.isTemporarilyUnavailable else { return .terminal }
    return .retryable(retryAfter: DeviceSessionRetryAfter(
      headerValue: response.retryAfter,
      now: now()
    ))
  }

  private func sessionHTTPFailure(
    _ response: AgentHTTPResponse
  ) -> DeviceSessionAcquisitionError {
    if response.statusCode == 401 {
      return .retryable(retryAfter: nil)
    }
    return httpFailure(response)
  }

  private static func digest(_ data: Data) -> String {
    DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(SHA256.hash(data: data)))
  }

  private static func encodeJSON(_ object: Any) throws -> Data {
    try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
  }

  private static func decodeJSONObject(_ data: Data) throws -> [String: Any] {
    try StrictCompletionJSON.validate(data)
    guard let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw DeviceSessionAcquisitionError.terminal
    }
    return value
  }

  private static func canonicalUnixSeconds(_ value: Any?) -> UInt64? {
    guard let value = value as? String,
      value.range(
        of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$"#,
        options: .regularExpression
      ) != nil
    else {
      return nil
    }
    let formatter = DateFormatter()
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'"
    guard let date = formatter.date(from: value), formatter.string(from: date) == value else {
      return nil
    }
    let seconds = date.timeIntervalSince1970
    guard seconds >= 0, seconds.rounded(.towardZero) == seconds else { return nil }
    return UInt64(seconds)
  }

  private static func isCanonicalUUID(_ value: String) -> Bool {
    guard let uuid = UUID(uuidString: value) else { return false }
    return uuid.uuidString.lowercased() == value
  }

  private static func isCanonicalIdempotencyKey(_ value: String) -> Bool {
    let bytes = value.utf8
    return (16...128).contains(bytes.count)
      && bytes.allSatisfy { (0x21...0x7e).contains($0) }
  }
}

enum StrictCompletionJSON {
  static func validate(_ data: Data) throws {
    guard data.count <= DeviceAuthenticationV2Limits.authenticationIngressBytes,
      String(data: data, encoding: .utf8) != nil
    else {
      throw DeviceSessionAcquisitionError.terminal
    }
    var parser = CompletionJSONParser(bytes: Array(data))
    try parser.parseDocument()
  }
}

private struct CompletionJSONParser {
  private let bytes: [UInt8]
  private var position = 0
  private var nodeCount = 0

  init(bytes: [UInt8]) {
    self.bytes = bytes
  }

  mutating func parseDocument() throws {
    skipWhitespace()
    try parseValue(containerDepth: 0)
    skipWhitespace()
    guard position == bytes.count else { throw invalidJSON() }
  }

  private mutating func parseValue(containerDepth: Int) throws {
    nodeCount += 1
    guard nodeCount <= DeviceAuthenticationV2Limits.aggregateJsonNodes,
      let byte = currentByte
    else { throw invalidJSON() }
    switch byte {
    case 0x7B:
      try parseObject(parentDepth: containerDepth)
    case 0x5B:
      try parseArray(parentDepth: containerDepth)
    case 0x22:
      _ = try parseString(collect: false)
    case 0x74:
      try consumeLiteral([0x74, 0x72, 0x75, 0x65])
    case 0x66:
      try consumeLiteral([0x66, 0x61, 0x6C, 0x73, 0x65])
    case 0x6E:
      try consumeLiteral([0x6E, 0x75, 0x6C, 0x6C])
    case 0x2D, 0x30...0x39:
      try parseNumber()
    default:
      throw invalidJSON()
    }
  }

  private mutating func parseObject(parentDepth: Int) throws {
    let depth = parentDepth + 1
    guard depth <= DeviceAuthenticationV2Limits.nestingDepth else { throw invalidJSON() }
    position += 1
    skipWhitespace()
    if consume(0x7D) { return }

    var memberNames = Set<Data>()
    while true {
      guard currentByte == 0x22 else { throw invalidJSON() }
      let memberName = try parseString(collect: true)
      guard memberNames.insert(memberName).inserted else { throw invalidJSON() }
      skipWhitespace()
      guard consume(0x3A) else { throw invalidJSON() }
      skipWhitespace()
      try parseValue(containerDepth: depth)
      skipWhitespace()
      if consume(0x7D) { return }
      guard consume(0x2C) else { throw invalidJSON() }
      skipWhitespace()
    }
  }

  private mutating func parseArray(parentDepth: Int) throws {
    let depth = parentDepth + 1
    guard depth <= DeviceAuthenticationV2Limits.nestingDepth else { throw invalidJSON() }
    position += 1
    skipWhitespace()
    if consume(0x5D) { return }

    while true {
      try parseValue(containerDepth: depth)
      skipWhitespace()
      if consume(0x5D) { return }
      guard consume(0x2C) else { throw invalidJSON() }
      skipWhitespace()
    }
  }

  private mutating func parseString(collect: Bool) throws -> Data {
    guard consume(0x22) else { throw invalidJSON() }
    var result: [UInt8] = []
    while let byte = currentByte {
      position += 1
      switch byte {
      case 0x22:
        return collect ? Data(result) : Data()
      case 0x00...0x1F:
        throw invalidJSON()
      case 0x5C:
        guard let escaped = currentByte else { throw invalidJSON() }
        position += 1
        switch escaped {
        case 0x22, 0x2F, 0x5C:
          if collect { result.append(escaped) }
        case 0x62:
          if collect { result.append(0x08) }
        case 0x66:
          if collect { result.append(0x0C) }
        case 0x6E:
          if collect { result.append(0x0A) }
        case 0x72:
          if collect { result.append(0x0D) }
        case 0x74:
          if collect { result.append(0x09) }
        case 0x75:
          try appendUnicodeEscape(to: &result, collect: collect)
        default:
          throw invalidJSON()
        }
      default:
        if collect { result.append(byte) }
      }
    }
    throw invalidJSON()
  }

  private mutating func appendUnicodeEscape(
    to result: inout [UInt8],
    collect: Bool
  ) throws {
    let first = try parseHexQuad()
    let scalarValue: UInt32?
    if (0xD800...0xDBFF).contains(first) {
      let savedPosition = position
      if consume(0x5C), consume(0x75) {
        let second = try parseHexQuad()
        if (0xDC00...0xDFFF).contains(second) {
          scalarValue = 0x10000 + ((first - 0xD800) << 10) + (second - 0xDC00)
        } else {
          position = savedPosition
          scalarValue = nil
        }
      } else {
        position = savedPosition
        scalarValue = nil
      }
    } else if (0xDC00...0xDFFF).contains(first) {
      scalarValue = nil
    } else {
      scalarValue = first
    }
    guard collect else { return }
    if let scalarValue, let scalar = UnicodeScalar(scalarValue) {
      result.append(contentsOf: String(scalar).utf8)
    } else {
      result.append(0xFF)
      result.append(UInt8((first >> 8) & 0xFF))
      result.append(UInt8(first & 0xFF))
    }
  }

  private mutating func parseHexQuad() throws -> UInt32 {
    var value: UInt32 = 0
    for _ in 0..<4 {
      guard let byte = currentByte, let digit = hexValue(byte) else {
        throw invalidJSON()
      }
      position += 1
      value = (value << 4) | digit
    }
    return value
  }

  private func hexValue(_ byte: UInt8) -> UInt32? {
    switch byte {
    case 0x30...0x39: UInt32(byte - 0x30)
    case 0x41...0x46: UInt32(byte - 0x41 + 10)
    case 0x61...0x66: UInt32(byte - 0x61 + 10)
    default: nil
    }
  }

  private mutating func parseNumber() throws {
    if consume(0x2D), currentByte == nil { throw invalidJSON() }
    if consume(0x30) {
      if let byte = currentByte, (0x30...0x39).contains(byte) {
        throw invalidJSON()
      }
    } else {
      guard let byte = currentByte, (0x31...0x39).contains(byte) else {
        throw invalidJSON()
      }
      position += 1
      while let byte = currentByte, (0x30...0x39).contains(byte) {
        position += 1
      }
    }
    if consume(0x2E) {
      guard let byte = currentByte, (0x30...0x39).contains(byte) else {
        throw invalidJSON()
      }
      while let byte = currentByte, (0x30...0x39).contains(byte) {
        position += 1
      }
    }
    if currentByte == 0x65 || currentByte == 0x45 {
      position += 1
      if currentByte == 0x2B || currentByte == 0x2D { position += 1 }
      guard let byte = currentByte, (0x30...0x39).contains(byte) else {
        throw invalidJSON()
      }
      while let byte = currentByte, (0x30...0x39).contains(byte) {
        position += 1
      }
    }
  }

  private mutating func consumeLiteral(_ literal: [UInt8]) throws {
    guard position + literal.count <= bytes.count,
      Array(bytes[position..<position + literal.count]) == literal
    else {
      throw invalidJSON()
    }
    position += literal.count
  }

  private mutating func skipWhitespace() {
    while let byte = currentByte,
      byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    {
      position += 1
    }
  }

  private mutating func consume(_ byte: UInt8) -> Bool {
    guard currentByte == byte else { return false }
    position += 1
    return true
  }

  private var currentByte: UInt8? {
    position < bytes.count ? bytes[position] : nil
  }

  private func invalidJSON() -> DeviceSessionAcquisitionError {
    .terminal
  }
}
