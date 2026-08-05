import BrewMDMDeviceIdentity
import BrewMDMProtocol
import CryptoKit
import Foundation
import Synchronization
import Testing

@testable import BrewMDMReportingTransport

@Suite("Device session client")
struct DeviceSessionClientTests {
  @Test("one cycle binds the exact candidate challenge proof receipt and issued session")
  func acquiresBoundIssuedSession() async throws {
    let signingKey = SessionTestSigningKey()
    let candidate = Data(
      #"{"deviceId":"123e4567-e89b-42d3-a456-426614174002","keyId":"123e4567-e89b-42d3-a456-426614174003"}"#
        .utf8
    )
    let challenge = try challengeResponse(bodyDigest: digest(candidate))
    let credentialBytes = Data(32...63)
    let transport = SessionTestTransport(
      challenge: { body in
        #expect(body == candidate)
        return AgentHTTPResponse(statusCode: 200, retryAfter: nil, body: challenge)
      },
      session: { body, idempotencyKey in
        #expect(idempotencyKey == "fresh-idempotency-key")
        let proof = try #require(
          JSONSerialization.jsonObject(with: body) as? [String: Any]
        )
        #expect(
          Set(proof.keys) == [
            "messageType", "protocolVersion", "challenge", "challengeId", "deviceId",
            "keyId", "bodyDigest", "signature",
          ])
        #expect(proof["messageType"] as? String == "proof-submission")
        let envelopeForVerification = sessionEnvelope(bodyDigest: digest(candidate))
        #expect(proof["challenge"] as? String == envelopeForVerification.challenge)
        #expect(proof["challengeId"] as? String == envelopeForVerification.challengeId)
        #expect(proof["deviceId"] as? String == envelopeForVerification.deviceId)
        #expect(proof["keyId"] as? String == envelopeForVerification.keyId)
        #expect(proof["bodyDigest"] as? String == envelopeForVerification.bodyDigest)
        #expect(
          try DeviceAuthenticationProtocolV2.verifySignature(
            publicKey: signingKey.publicKey,
            signature: try #require(proof["signature"] as? String),
            envelope: envelopeForVerification
          )
        )
        return AgentHTTPResponse(
          statusCode: 200,
          retryAfter: nil,
          body: try issuedResponse(credentialBytes: credentialBytes)
        )
      }
    )
    let client = DeviceSessionClient(
      instanceId: trustedInstanceId,
      deviceId: trustedDeviceId,
      keyId: trustedKeyId,
      proofBuilder: DeviceIdentityProofBuilder(signingKey: signingKey),
      transport: transport,
      idempotencyKey: { "fresh-idempotency-key" }
    )

    let credential = try await client.acquireSession()

    let returnedBytes = credential.withUnsafeBytes { Data($0) }
    #expect(returnedBytes == credentialBytes)
    #expect(transport.requestCounts() == [1, 1])
  }

  @Test(
    "completion rejects duplicate keys at every security-sensitive object level",
    arguments: [CompletionDuplicate.outerState, .receiptDeviceId, .sessionToken]
  )
  func rejectsDuplicateCompletionKeys(_ duplicate: CompletionDuplicate) async throws {
    let valid = try issuedResponse(credentialBytes: Data(32...63))
    let response = try #require(String(data: valid, encoding: .utf8))
    let duplicated: String
    switch duplicate {
    case .outerState:
      duplicated = response.replacingOccurrences(
        of: #""credentialState":"issued""#,
        with: #""credentialState":"not-reissued","credentialState":"issued""#
      )
    case .receiptDeviceId:
      duplicated = response.replacingOccurrences(
        of: #""deviceId":"123e4567-e89b-42d3-a456-426614174002""#,
        with:
          #""deviceId":"123e4567-e89b-42d3-a456-426614174099","deviceId":"123e4567-e89b-42d3-a456-426614174002""#
      )
    case .sessionToken:
      let validToken = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(32...63))
      duplicated = response.replacingOccurrences(
        of: #""sessionToken":"\#(validToken)""#,
        with:
          #""sessio\u006eToken":"\#(String(repeating: "A", count: 43))","sessionToken":"\#(validToken)""#
      )
    }
    #expect(duplicated != response)
    let (client, transport) = try client(sessionResponseBody: Data(duplicated.utf8))

    await #expect(throws: DeviceSessionAcquisitionError.terminal) {
      _ = try await client.acquireSession()
    }
    #expect(transport.requestCounts() == [1, 1])
  }

  @Test(
    "challenge substitutions never reach the session route",
    arguments: ChallengeSubstitution.allCases
  )
  func rejectsChallengeSubstitution(_ substitution: ChallengeSubstitution) async throws {
    let candidate = exactCandidateBytes()
    let challenge = try challengeResponse(
      bodyDigest: digest(candidate),
      substitution: substitution
    )
    let transport = SessionTestTransport(
      challenge: { _ in
        AgentHTTPResponse(statusCode: 200, retryAfter: nil, body: challenge)
      },
      session: { _, _ in
        Issue.record("session request followed an invalid challenge")
        return AgentHTTPResponse(statusCode: 500, retryAfter: nil, body: Data())
      }
    )
    let client = makeClient(transport: transport)

    await #expect(throws: DeviceSessionAcquisitionError.terminal) {
      _ = try await client.acquireSession()
    }
    #expect(transport.requestCounts() == [1, 0])
  }

  @Test(
    "completion rejects substituted receipts nested sessions and non-issued states",
    arguments: CompletionViolation.allCases
  )
  func rejectsCompletionViolation(_ violation: CompletionViolation) async throws {
    let response = try completionResponse(violation: violation)
    let (client, transport) = try client(sessionResponseBody: response)

    await #expect(throws: DeviceSessionAcquisitionError.terminal) {
      _ = try await client.acquireSession()
    }
    #expect(transport.requestCounts() == [1, 1])
  }

  @Test(
    "only 429 and 503 are retryable and Retry-After remains policy input",
    arguments: HTTPStatusFailure.allCases
  )
  func classifiesHTTPStatus(_ failure: HTTPStatusFailure) async throws {
    let candidate = exactCandidateBytes()
    let challenge = try challengeResponse(bodyDigest: digest(candidate))
    let validSession = try issuedResponse(credentialBytes: Data(32...63))
    let transport = SessionTestTransport(
      challenge: { _ in
        AgentHTTPResponse(
          statusCode: failure.stage == .challenge ? failure.statusCode : 200,
          retryAfter: failure.stage == .challenge ? failure.retryAfter : nil,
          body: challenge
        )
      },
      session: { _, _ in
        AgentHTTPResponse(
          statusCode: failure.stage == .session ? failure.statusCode : 200,
          retryAfter: failure.stage == .session ? failure.retryAfter : nil,
          body: validSession
        )
      }
    )
    let client = makeClient(transport: transport)

    await #expect(throws: failure.expectedError) {
      _ = try await client.acquireSession()
    }
    #expect(transport.requestCounts() == failure.expectedCounts)
  }

  @Test(
    "transport ambiguity is retryable while transport cancellation is cancelled",
    arguments: TransportFailure.allCases
  )
  func classifiesTransportFailure(_ failure: TransportFailure) async throws {
    let transport = SessionTestTransport(
      challenge: { _ in throw failure.transportError },
      session: { _, _ in
        Issue.record("session request followed a failed challenge transport")
        throw AgentHTTPTransportError.invalidRequest
      }
    )
    let client = makeClient(transport: transport)

    await #expect(throws: failure.expectedError) {
      _ = try await client.acquireSession()
    }
    #expect(transport.requestCounts() == [1, 0])
  }

  @Test("session transport ambiguity is retryable without replaying the cycle")
  func classifiesSessionTransportAmbiguity() async throws {
    let candidate = exactCandidateBytes()
    let challenge = try challengeResponse(bodyDigest: digest(candidate))
    let transport = SessionTestTransport(
      challenge: { _ in
        AgentHTTPResponse(statusCode: 200, retryAfter: nil, body: challenge)
      },
      session: { _, _ in throw AgentHTTPTransportError.transportFailed }
    )
    let client = makeClient(transport: transport)

    await #expect(throws: DeviceSessionAcquisitionError.retryable(retryAfter: nil)) {
      _ = try await client.acquireSession()
    }
    #expect(transport.requestCounts() == [1, 1])
  }

  @Test("cancellation after challenge stops before session transport")
  func checksCancellationBetweenRequests() async throws {
    let candidate = exactCandidateBytes()
    let challenge = try challengeResponse(bodyDigest: digest(candidate))
    let transport = SessionTestTransport(
      challenge: { _ in
        withUnsafeCurrentTask { $0?.cancel() }
        return AgentHTTPResponse(statusCode: 200, retryAfter: nil, body: challenge)
      },
      session: { _, _ in
        Issue.record("session request followed task cancellation")
        throw AgentHTTPTransportError.invalidRequest
      }
    )
    let client = makeClient(transport: transport)
    let task = Task { try await client.acquireSession() }

    await #expect(throws: DeviceSessionAcquisitionError.cancelled) {
      _ = try await task.value
    }
    #expect(transport.requestCounts() == [1, 0])
  }

  @Test("invalid idempotency material is terminal before session transport")
  func rejectsInvalidIdempotencyKey() async throws {
    let candidate = exactCandidateBytes()
    let challenge = try challengeResponse(bodyDigest: digest(candidate))
    let transport = SessionTestTransport(
      challenge: { _ in
        AgentHTTPResponse(statusCode: 200, retryAfter: nil, body: challenge)
      },
      session: { _, _ in
        Issue.record("session request received invalid idempotency material")
        throw AgentHTTPTransportError.invalidRequest
      }
    )
    let client = makeClient(transport: transport, idempotencyKey: { "secret\nvalue" })

    await #expect(throws: DeviceSessionAcquisitionError.terminal) {
      _ = try await client.acquireSession()
    }
    #expect(transport.requestCounts() == [1, 0])
  }

  @Test("public acquisition errors have fixed secret-free descriptions")
  func errorsHaveFixedDescriptions() {
    let secret = "sensitive-retry-header"
    let errors: [DeviceSessionAcquisitionError] = [
      .retryable(retryAfter: secret), .terminal, .cancelled,
    ]

    #expect(errors.map(String.init(describing:)) == ["retryable", "terminal", "cancelled"])
    #expect(errors.map(String.init(reflecting:)) == ["retryable", "terminal", "cancelled"])
    #expect(!errors.map(String.init(describing:)).joined().contains(secret))
  }
}

enum CompletionDuplicate: CaseIterable, CustomTestStringConvertible, Sendable {
  case outerState
  case receiptDeviceId
  case sessionToken

  var testDescription: String {
    switch self {
    case .outerState: "outer credential state"
    case .receiptDeviceId: "receipt device ID"
    case .sessionToken: "nested session token"
    }
  }
}

enum ChallengeSubstitution: CaseIterable, CustomTestStringConvertible, Sendable {
  case instanceId
  case deviceId
  case keyId
  case bodyDigest
  case proofKind
  case method
  case registeredRoute

  var testDescription: String { String(describing: self) }
}

enum CompletionViolation: CaseIterable, CustomTestStringConvertible, Sendable {
  case notReissued
  case receiptInstanceId
  case receiptDeviceId
  case receiptKeyId
  case receiptChallengeId
  case receiptTimestamp
  case nestedTimestamp
  case nestedToken
  case unknownOuterKey

  var testDescription: String { String(describing: self) }
}

enum HTTPStage: Equatable, Sendable {
  case challenge
  case session
}

enum HTTPStatusFailure: CaseIterable, CustomTestStringConvertible, Sendable {
  case challenge429
  case challenge503
  case challenge401
  case session429
  case session503
  case session409

  var stage: HTTPStage {
    switch self {
    case .challenge429, .challenge503, .challenge401: .challenge
    case .session429, .session503, .session409: .session
    }
  }

  var statusCode: Int {
    switch self {
    case .challenge429, .session429: 429
    case .challenge503, .session503: 503
    case .challenge401: 401
    case .session409: 409
    }
  }

  var retryAfter: String? {
    switch self {
    case .challenge429, .session429: "120"
    case .challenge503, .session503: "Wed, 21 Oct 2037 07:28:00 GMT"
    case .challenge401, .session409: "must-not-escape-terminal"
    }
  }

  var expectedError: DeviceSessionAcquisitionError {
    switch statusCode {
    case 429, 503: .retryable(retryAfter: retryAfter)
    default: .terminal
    }
  }

  var expectedCounts: [Int] { stage == .challenge ? [1, 0] : [1, 1] }
  var testDescription: String { String(describing: self) }
}

enum TransportFailure: CaseIterable, CustomTestStringConvertible, Sendable {
  case ambiguous
  case cancelled
  case invalidResponse

  var transportError: AgentHTTPTransportError {
    switch self {
    case .ambiguous: .transportFailed
    case .cancelled: .cancelled
    case .invalidResponse: .invalidResponse
    }
  }

  var expectedError: DeviceSessionAcquisitionError {
    switch self {
    case .ambiguous: .retryable(retryAfter: nil)
    case .cancelled: .cancelled
    case .invalidResponse: .terminal
    }
  }

  var testDescription: String { String(describing: self) }
}

private let trustedInstanceId = "123e4567-e89b-42d3-a456-426614174000"
private let trustedDeviceId = "123e4567-e89b-42d3-a456-426614174002"
private let trustedKeyId = "123e4567-e89b-42d3-a456-426614174003"
private let challengeId = "123e4567-e89b-42d3-a456-426614174001"

private func exactCandidateBytes() -> Data {
  Data(
    #"{"deviceId":"123e4567-e89b-42d3-a456-426614174002","keyId":"123e4567-e89b-42d3-a456-426614174003"}"#
      .utf8
  )
}

private func challengeResponse(
  bodyDigest: String,
  substitution: ChallengeSubstitution? = nil
) throws -> Data {
  var response: [String: Any] = [
    "messageType": "proof-challenge",
    "protocolVersion": DeviceAuthenticationV2Limits.protocolVersion,
    "instanceId": trustedInstanceId,
    "proofKind": "device-session",
    "challenge": DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(0...31)),
    "challengeId": challengeId,
    "deviceId": trustedDeviceId,
    "keyId": trustedKeyId,
    "method": "POST",
    "registeredRoute": "/agent/v1/authentication/session",
    "issuedAt": 1_786_000_000,
    "expiresAt": 1_786_000_300,
    "bodyDigest": bodyDigest,
  ]
  switch substitution {
  case .instanceId:
    response["instanceId"] = "123e4567-e89b-42d3-a456-426614174099"
  case .deviceId:
    response["deviceId"] = "123e4567-e89b-42d3-a456-426614174099"
  case .keyId:
    response["keyId"] = "123e4567-e89b-42d3-a456-426614174099"
  case .bodyDigest:
    response["bodyDigest"] = digest(Data(repeating: 9, count: 1))
  case .proofKind:
    response["proofKind"] = "enrollment-key-possession"
  case .method:
    response["method"] = "GET"
  case .registeredRoute:
    response["registeredRoute"] = "/agent/v1/enrollment/complete"
  case nil:
    break
  }
  return try jsonData(response)
}

private func issuedResponse(credentialBytes: Data) throws -> Data {
  try jsonData([
    "credentialState": "issued",
    "receipt": [
      "instanceId": trustedInstanceId,
      "deviceId": trustedDeviceId,
      "keyId": trustedKeyId,
      "challengeId": challengeId,
      "sessionId": "123e4567-e89b-42d3-a456-426614174005",
      "issuedAt": "2026-08-06T07:06:40.000Z",
      "idleExpiresAt": "2026-08-06T07:11:40.000Z",
      "absoluteExpiresAt": "2026-08-06T07:21:40.000Z",
    ],
    "session": [
      "messageType": "device-session",
      "protocolVersion": DeviceAuthenticationV2Limits.protocolVersion,
      "authorizationScheme": "Bearer",
      "sessionToken": DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(credentialBytes),
      "issuedAt": 1_786_000_000,
      "idleExpiresAt": 1_786_000_300,
      "expiresAt": 1_786_000_900,
    ],
  ])
}

private func completionResponse(violation: CompletionViolation) throws -> Data {
  let valid = try issuedResponse(credentialBytes: Data(32...63))
  var response = try #require(
    JSONSerialization.jsonObject(with: valid) as? [String: Any]
  )
  var receipt = try #require(response["receipt"] as? [String: Any])
  var session = try #require(response["session"] as? [String: Any])
  switch violation {
  case .notReissued:
    response = ["credentialState": "not-reissued", "receipt": receipt]
  case .receiptInstanceId:
    receipt["instanceId"] = "123e4567-e89b-42d3-a456-426614174099"
    response["receipt"] = receipt
  case .receiptDeviceId:
    receipt["deviceId"] = "123e4567-e89b-42d3-a456-426614174099"
    response["receipt"] = receipt
  case .receiptKeyId:
    receipt["keyId"] = "123e4567-e89b-42d3-a456-426614174099"
    response["receipt"] = receipt
  case .receiptChallengeId:
    receipt["challengeId"] = "123e4567-e89b-42d3-a456-426614174099"
    response["receipt"] = receipt
  case .receiptTimestamp:
    receipt["issuedAt"] = "2026-08-06T07:06:41.000Z"
    response["receipt"] = receipt
  case .nestedTimestamp:
    session["issuedAt"] = 1_786_000_001
    response["session"] = session
  case .nestedToken:
    session["sessionToken"] = "not-a-session-secret"
    response["session"] = session
  case .unknownOuterKey:
    response["unexpected"] = true
  }
  return try jsonData(response)
}

private func client(
  sessionResponseBody: Data
) throws -> (DeviceSessionClient, SessionTestTransport) {
  let candidate = Data(
    #"{"deviceId":"123e4567-e89b-42d3-a456-426614174002","keyId":"123e4567-e89b-42d3-a456-426614174003"}"#
      .utf8
  )
  let challenge = try challengeResponse(bodyDigest: digest(candidate))
  let transport = SessionTestTransport(
    challenge: { _ in
      AgentHTTPResponse(statusCode: 200, retryAfter: nil, body: challenge)
    },
    session: { _, _ in
      AgentHTTPResponse(statusCode: 200, retryAfter: nil, body: sessionResponseBody)
    }
  )
  return (
    makeClient(transport: transport),
    transport
  )
}

private func makeClient(
  transport: SessionTestTransport,
  idempotencyKey: @escaping @Sendable () throws -> String = {
    "fresh-idempotency-key"
  }
) -> DeviceSessionClient {
  DeviceSessionClient(
    instanceId: trustedInstanceId,
    deviceId: trustedDeviceId,
    keyId: trustedKeyId,
    proofBuilder: DeviceIdentityProofBuilder(signingKey: SessionTestSigningKey()),
    transport: transport,
    idempotencyKey: idempotencyKey
  )
}

private func sessionEnvelope(bodyDigest: String) -> DeviceAuthenticationSignedEnvelopeV2 {
  DeviceAuthenticationSignedEnvelopeV2(
    instanceId: trustedInstanceId,
    proofKind: .deviceSession,
    challenge: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(0...31)),
    challengeId: challengeId,
    deviceId: trustedDeviceId,
    keyId: trustedKeyId,
    method: "POST",
    registeredRoute: "/agent/v1/authentication/session",
    issuedAt: 1_786_000_000,
    expiresAt: 1_786_000_300,
    bodyDigest: bodyDigest
  )
}

private func digest(_ data: Data) -> String {
  DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(SHA256.hash(data: data)))
}

private func jsonData(_ object: Any) throws -> Data {
  try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
}

private struct SessionTestSigningKey: DeviceIdentitySigningKey {
  let backing = DeviceIdentityKeyBacking.systemKeychainRootHelper
  private let key = P256.Signing.PrivateKey()

  var publicKey: String {
    DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(key.publicKey.x963Representation)
  }

  func publicKeyX963() async throws -> Data {
    key.publicKey.x963Representation
  }

  func sign(_ message: Data, purpose _: DeviceIdentitySigningPurpose) async throws -> Data {
    try key.signature(for: message).rawRepresentation
  }
}

private final class SessionTestTransport: AgentHTTPTransport, @unchecked Sendable {
  private let challengeHandler: @Sendable (Data) async throws -> AgentHTTPResponse
  private let sessionHandler: @Sendable (Data, String) async throws -> AgentHTTPResponse
  private let counts = Mutex((challenge: 0, session: 0))

  init(
    challenge: @escaping @Sendable (Data) async throws -> AgentHTTPResponse,
    session: @escaping @Sendable (Data, String) async throws -> AgentHTTPResponse
  ) {
    challengeHandler = challenge
    sessionHandler = session
  }

  func challenge(body: Data) async throws -> AgentHTTPResponse {
    counts.withLock { $0.challenge += 1 }
    return try await challengeHandler(body)
  }

  func session(body: Data, idempotencyKey: String) async throws -> AgentHTTPResponse {
    counts.withLock { $0.session += 1 }
    return try await sessionHandler(body, idempotencyKey)
  }

  func inventory(
    body: Data,
    credential: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    throw AgentHTTPTransportError.invalidRequest
  }

  func requestCounts() -> [Int] {
    counts.withLock { [$0.challenge, $0.session] }
  }
}
