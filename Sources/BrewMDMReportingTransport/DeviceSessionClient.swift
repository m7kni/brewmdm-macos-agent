import BrewMDMDeviceIdentity
import BrewMDMJSONPreflight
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
    do {
      try StrictJSONPreflight.validate(
        data,
        maximumBytes: DeviceAuthenticationV2Limits.authenticationIngressBytes,
        maximumNestingDepth: DeviceAuthenticationV2Limits.nestingDepth,
        maximumNodes: DeviceAuthenticationV2Limits.aggregateJsonNodes
      )
    } catch {
      throw DeviceSessionAcquisitionError.terminal
    }
  }
}
