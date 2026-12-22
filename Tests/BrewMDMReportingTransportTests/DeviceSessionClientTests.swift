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
    let candidate = exactCandidateBytes()
    let challenge = try challengeResponse(bodyDigest: digest(candidate))
    let credentialBytes = Data(32...63)
    let transport = SessionTestTransport(
      challenge: { body in
        #expect(body == candidate)
        let decoded = try ReaderCandidateCodecV10.decode(body)
        #expect(decoded.readerCapabilities == expectedReaderCapabilities)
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

  @Test("the session challenge binds scripts and the full enforcing reader set")
  func sessionChallengeAdvertisesEnforcingReaders() async throws {
    let sent = SentChallengeBodies()
    let transport = SessionTestTransport(
      challenge: { body in
        sent.record(body)
        return AgentHTTPResponse(statusCode: 401, retryAfter: nil, body: Data())
      },
      session: { _, _ in
        AgentHTTPResponse(statusCode: 401, retryAfter: nil, body: Data())
      }
    )
    let client = DeviceSessionClient(
      instanceId: trustedInstanceId,
      deviceId: trustedDeviceId,
      keyId: trustedKeyId,
      proofBuilder: DeviceIdentityProofBuilder(signingKey: SessionTestSigningKey()),
      transport: transport,
      idempotencyKey: { "fresh-idempotency-key" }
    )

    _ = try? await client.acquireSession()

    let body = try #require(sent.bodies.first)
    let object = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
    #expect(object["readerCapabilities"] as? [String] == expectedReaderCapabilities)
    #expect(Set(object.keys) == ["deviceId", "keyId", "readerCapabilities", "schemaId"])
    #expect(object["schemaId"] as? String == "urn:brewmdm:protocol:reader-capability-candidate:v10", "missing v10 tap trust reader challenge")
    let decoded = try ReaderCandidateCodecV10.decode(body)
    #expect(decoded.readerCapabilities == expectedReaderCapabilities)
  }

  @Test(
    "a server that cannot take the tap trust reader is offered the script reader once",
    arguments: [
      ReaderRefusal(statusCode: 409, body: #"{"cause":"c","error":"reader-pair-required","retryable":false}"#),
      ReaderRefusal(statusCode: 400, body: #"{"error":"invalid-request"}"#),
    ]
  )
  func fallsBackToScriptReader(_ refusal: ReaderRefusal) async throws {
    let fallback = scriptReaderCandidateBytes()
    let challenge = try challengeResponse(bodyDigest: digest(fallback))
    let session = try issuedResponse(credentialBytes: Data(32...63))
    let sent = SentChallengeBodies()
    let transport = SessionTestTransport(
      challenge: { body in
        sent.record(body)
        return body == fallback
          ? AgentHTTPResponse(statusCode: 200, retryAfter: nil, body: challenge)
          : AgentHTTPResponse(statusCode: refusal.statusCode, retryAfter: nil, body: Data(refusal.body.utf8))
      },
      session: { _, _ in AgentHTTPResponse(statusCode: 200, retryAfter: nil, body: session) }
    )

    let credential = try await makeClient(transport: transport).acquireSession()

    #expect(credential.withUnsafeBytes { Data($0) } == Data(32...63))
    #expect(sent.bodies == [exactCandidateBytes(), fallback], "the v10 reader must be offered before v9")
    #expect(transport.requestCounts() == [2, 1])
  }

  @Test(
    "only the pair refusal moves a 409 to the script reader",
    arguments: [
      #"{"error":"device-authentication-conflict"}"#, #"{"error":["reader-pair-required"]}"#,
      "reader-pair-required", "",
    ]
  )
  func otherConflictsStayTerminal(_ body: String) async throws {
    let sent = SentChallengeBodies()
    let transport = SessionTestTransport(
      challenge: {
        sent.record($0)
        return AgentHTTPResponse(statusCode: 409, retryAfter: nil, body: Data(body.utf8))
      },
      session: { _, _ in
        Issue.record("session request followed a refused challenge")
        throw AgentHTTPTransportError.invalidRequest
      }
    )
    await #expect(throws: DeviceSessionAcquisitionError.terminal) {
      _ = try await makeClient(transport: transport).acquireSession()
    }
    #expect(sent.bodies == [exactCandidateBytes()])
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
    "retryable statuses preserve Retry-After while a displaced session challenge retries without it",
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
    "invalid Retry-After metadata is discarded before entering the retry error",
    arguments: ["060", "+1", "901", "private-server-material"]
  )
  func rejectsUnboundedRetryAfter(_ value: String) async throws {
    let candidate = exactCandidateBytes()
    let challenge = try challengeResponse(bodyDigest: digest(candidate))
    let transport = SessionTestTransport(
      challenge: { _ in
        AgentHTTPResponse(statusCode: 429, retryAfter: value, body: challenge)
      },
      session: { _, _ in
        Issue.record("session request followed a retryable challenge response")
        throw AgentHTTPTransportError.invalidRequest
      }
    )

    await #expect(throws: DeviceSessionAcquisitionError.retryable(retryAfter: nil)) {
      _ = try await makeClient(transport: transport).acquireSession()
    }
    #expect(transport.requestCounts() == [1, 0])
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

  @Test("one key's overlapping challenges displace the first proof with admission side effects")
  func classifiesOverlappingChallengeDisplacement() async throws {
    let gate = AsyncTestGate()
    let signingKey = BlockingFirstSignatureKey(gate: gate)
    let authority = OverlappingChallengeAuthority(
      publicKey: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
        try await signingKey.publicKeyX963()
      )
    )
    let first = makeClient(
      transport: authority,
      signingKey: signingKey,
      idempotencyKey: { "first-idempotency-key" }
    )
    let second = makeClient(
      transport: authority,
      signingKey: signingKey,
      idempotencyKey: { "second-idempotency-key" }
    )

    let displaced = Task { try await first.acquireSession() }
    await gate.waitUntilEntered()
    _ = try await second.acquireSession()
    gate.release()

    await #expect(throws: DeviceSessionAcquisitionError.retryable(retryAfter: nil)) {
      _ = try await displaced.value
    }
    #expect(signingKey.signatureCount == 2)
    #expect(await authority.snapshot() == OverlappingAuthoritySnapshot(
      challengeStatuses: [
        "123e4567-e89b-42d3-a456-426614174011": "replaced",
        "123e4567-e89b-42d3-a456-426614174012": "consumed",
      ],
      challengeRequests: 2,
      sessionRequests: 2,
      successfulProofVerifications: 1,
      preResolutionAdmissionFailures: 1,
      postResolutionAdmissionFailures: 1,
      authenticationAnomalies: 1,
      issuedSessions: 1
    ))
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
    let retryAfter = DeviceSessionRetryAfter(delaySeconds: 600)
    let errors: [DeviceSessionAcquisitionError] = [
      .retryable(retryAfter: retryAfter), .terminal, .cancelled,
    ]

    #expect(errors.map(String.init(describing:)) == ["retryable", "terminal", "cancelled"])
    #expect(errors.map(String.init(reflecting:)) == ["retryable", "terminal", "cancelled"])
    #expect(!errors.map(String.init(describing:)).joined().contains("600"))
    #expect(DeviceSessionRetryAfter(delaySeconds: 901) == nil)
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
  case challenge502
  case challenge504
  case challenge401
  case session401
  case session429
  case session503
  case session502
  case session504
  case session409

  var stage: HTTPStage {
    switch self {
    case .challenge429, .challenge503, .challenge502, .challenge504, .challenge401: .challenge
    case .session401, .session429, .session503, .session502, .session504, .session409: .session
    }
  }

  var statusCode: Int {
    switch self {
    case .challenge429, .session429: 429
    case .challenge503, .session503: 503
    case .challenge502, .session502: 502
    case .challenge504, .session504: 504
    case .challenge401, .session401: 401
    case .session409: 409
    }
  }

  var retryAfter: String? {
    switch self {
    case .challenge429, .session429: "120"
    case .challenge503, .session503: "Mon, 03 Aug 2026 08:10:00 GMT"
    case .challenge502, .challenge504, .session502, .session504: nil
    case .challenge401, .session401, .session409: "must-not-escape-terminal"
    }
  }

  var expectedError: DeviceSessionAcquisitionError {
    switch self {
    case .session401:
      .retryable(retryAfter: nil)
    default:
      switch statusCode {
      case 429: .retryable(retryAfter: DeviceSessionRetryAfter(delaySeconds: 120))
      case 503: .retryable(retryAfter: DeviceSessionRetryAfter(delaySeconds: 600))
      case 502, 504: .retryable(retryAfter: nil)
      default: .terminal
      }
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

private final class SentChallengeBodies: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: [Data] = []

  var bodies: [Data] { lock.withLock { stored } }

  func record(_ body: Data) {
    lock.withLock { stored.append(body) }
  }
}

private let trustedInstanceId = "123e4567-e89b-42d3-a456-426614174000"
private let trustedDeviceId = "123e4567-e89b-42d3-a456-426614174002"
private let trustedKeyId = "123e4567-e89b-42d3-a456-426614174003"
private let challengeId = "123e4567-e89b-42d3-a456-426614174001"

struct ReaderRefusal: CustomTestStringConvertible, Sendable {
  let statusCode: Int
  let body: String
  var testDescription: String { String(statusCode) }
}

private let expectedReaderCapabilities = [
  "local-homebrew-writes-reader/v1", "managed-scripts-reader/v3", "managed-tap-trust-reader/v3",
  "upgrade-safety-reader/v1", "version-ceilings-enforcement/v1", "version-locking-projection-reader/v1",
  "version-locking-visibility/v1",
]

private func exactCandidateBytes() -> Data {
  let fixture =
    #"{"deviceId":"123e4567-e89b-42d3-a456-426614174002","keyId":"123e4567-e89b-42d3-a456-426614174003","#
    + #""readerCapabilities":["local-homebrew-writes-reader/v1","managed-scripts-reader/v3","managed-tap-trust-reader/v3","#
    + #""upgrade-safety-reader/v1","version-ceilings-enforcement/v1","version-locking-projection-reader/v1","#
    + #""version-locking-visibility/v1"],"#
    + #""schemaId":"urn:brewmdm:protocol:reader-capability-candidate:v10"}"#
  return Data(fixture.utf8)
}

private func scriptReaderCandidateBytes() -> Data {
  let fixture =
    #"{"deviceId":"123e4567-e89b-42d3-a456-426614174002","keyId":"123e4567-e89b-42d3-a456-426614174003","#
    + #""readerCapabilities":["local-homebrew-writes-reader/v1","managed-scripts-reader/v3","upgrade-safety-reader/v1","#
    + #""version-ceilings-enforcement/v1","version-locking-visibility/v1"],"#
    + #""schemaId":"urn:brewmdm:protocol:reader-capability-candidate:v9"}"#
  return Data(fixture.utf8)
}

private func challengeResponse(
  bodyDigest: String,
  substitution: ChallengeSubstitution? = nil,
  challengeID: String = challengeId,
  challengeBytes: Data = Data(0...31)
) throws -> Data {
  var response: [String: Any] = [
    "messageType": "proof-challenge",
    "protocolVersion": DeviceAuthenticationV2Limits.protocolVersion,
    "instanceId": trustedInstanceId,
    "proofKind": "device-session",
    "challenge": DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(challengeBytes),
    "challengeId": challengeID,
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

private func issuedResponse(
  credentialBytes: Data,
  challengeID: String = challengeId
) throws -> Data {
  try jsonData([
    "credentialState": "issued",
    "receipt": [
      "instanceId": trustedInstanceId,
      "deviceId": trustedDeviceId,
      "keyId": trustedKeyId,
      "challengeId": challengeID,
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
  let candidate = exactCandidateBytes()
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
  transport: any AgentHTTPTransport,
  signingKey: any DeviceIdentitySigningKey = SessionTestSigningKey(),
  idempotencyKey: @escaping @Sendable () throws -> String = {
    "fresh-idempotency-key"
  }
) -> DeviceSessionClient {
  DeviceSessionClient(
    instanceId: trustedInstanceId,
    deviceId: trustedDeviceId,
    keyId: trustedKeyId,
    proofBuilder: DeviceIdentityProofBuilder(signingKey: signingKey),
    transport: transport,
    idempotencyKey: idempotencyKey,
    now: { Date(timeIntervalSince1970: 1_785_744_000) }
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

private final class BlockingFirstSignatureKey: DeviceIdentitySigningKey, @unchecked Sendable {
  let backing = DeviceIdentityKeyBacking.systemKeychainRootHelper
  private let key = P256.Signing.PrivateKey()
  private let gate: AsyncTestGate
  private let signatures = Mutex(0)

  init(gate: AsyncTestGate) {
    self.gate = gate
  }

  func publicKeyX963() async throws -> Data {
    key.publicKey.x963Representation
  }

  func sign(_ message: Data, purpose _: DeviceIdentitySigningPurpose) async throws -> Data {
    let ordinal = signatures.withLock { count in
      count += 1
      return count
    }
    if ordinal == 1 {
      await gate.enterAndWait()
    }
    return try key.signature(for: message).rawRepresentation
  }

  var signatureCount: Int { signatures.withLock { $0 } }
}

private final class AsyncTestGate: @unchecked Sendable {
  private struct State {
    var entered = false
    var entryWaiters: [CheckedContinuation<Void, Never>] = []
    var releaseWaiter: CheckedContinuation<Void, Never>?
  }

  private let state = Mutex(State())

  func enterAndWait() async {
    await withCheckedContinuation { continuation in
      let entryWaiters = state.withLock { state in
        state.entered = true
        state.releaseWaiter = continuation
        let waiters = state.entryWaiters
        state.entryWaiters.removeAll()
        return waiters
      }
      entryWaiters.forEach { $0.resume() }
    }
  }

  func waitUntilEntered() async {
    await withCheckedContinuation { continuation in
      let entered = state.withLock { state in
        if !state.entered {
          state.entryWaiters.append(continuation)
        }
        return state.entered
      }
      if entered { continuation.resume() }
    }
  }

  func release() {
    state.withLock { state in
      let waiter = state.releaseWaiter
      state.releaseWaiter = nil
      return waiter
    }?.resume()
  }
}

private struct OverlappingAuthoritySnapshot: Equatable, Sendable {
  let challengeStatuses: [String: String]
  let challengeRequests: Int
  let sessionRequests: Int
  let successfulProofVerifications: Int
  let preResolutionAdmissionFailures: Int
  let postResolutionAdmissionFailures: Int
  let authenticationAnomalies: Int
  let issuedSessions: Int
}

private actor OverlappingChallengeAuthority: AgentHTTPTransport {
  private struct ChallengeRecord: Sendable {
    let envelope: DeviceAuthenticationSignedEnvelopeV2
    var status: String
  }

  private let challengeIDs = [
    "123e4567-e89b-42d3-a456-426614174011",
    "123e4567-e89b-42d3-a456-426614174012",
  ]
  private let publicKey: String
  private var challengeRecords: [String: ChallengeRecord] = [:]
  private var challenges = 0
  private var sessions = 0
  private var successfulProofVerifications = 0
  private var preResolutionAdmissionFailures = 0
  private var postResolutionAdmissionFailures = 0
  private var authenticationAnomalies = 0
  private var issuedSessions = 0

  init(publicKey: String) {
    self.publicKey = publicKey
  }

  func challenge(body: Data) async throws -> AgentHTTPResponse {
    let candidate = try ReaderCandidateCodecV10.decode(body)
    guard candidate.deviceId == trustedDeviceId,
      candidate.keyId == trustedKeyId,
      candidate.readerCapabilities == expectedReaderCapabilities
    else {
      return AgentHTTPResponse(statusCode: 401, retryAfter: nil, body: Data())
    }
    let ordinal = challenges
    challenges += 1
    let challengeID = challengeIDs[ordinal]
    let pendingIDs = challengeRecords.compactMap { id, record in
      record.status == "pending" ? id : nil
    }
    for id in pendingIDs {
      challengeRecords[id]?.status = "replaced"
    }
    let challengeBytes = Data(repeating: UInt8(ordinal + 1), count: 32)
    let envelope = DeviceAuthenticationSignedEnvelopeV2(
      instanceId: trustedInstanceId,
      proofKind: .deviceSession,
      challenge: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(challengeBytes),
      challengeId: challengeID,
      deviceId: trustedDeviceId,
      keyId: trustedKeyId,
      method: "POST",
      registeredRoute: "/agent/v1/authentication/session",
      issuedAt: 1_786_000_000,
      expiresAt: 1_786_000_300,
      bodyDigest: digest(body)
    )
    challengeRecords[challengeID] = ChallengeRecord(
      envelope: envelope,
      status: "pending"
    )
    return AgentHTTPResponse(
      statusCode: 200,
      retryAfter: nil,
      body: try challengeResponse(
        bodyDigest: envelope.bodyDigest,
        challengeID: challengeID,
        challengeBytes: challengeBytes
      )
    )
  }

  func session(body: Data, idempotencyKey _: String) async throws -> AgentHTTPResponse {
    sessions += 1
    let submission = try #require(
      JSONSerialization.jsonObject(with: body) as? [String: Any]
    )
    let challengeID = try #require(submission["challengeId"] as? String)
    guard var record = challengeRecords[challengeID], record.status == "pending" else {
      preResolutionAdmissionFailures += 1
      postResolutionAdmissionFailures += 1
      authenticationAnomalies += 1
      return AgentHTTPResponse(statusCode: 401, retryAfter: nil, body: Data())
    }
    let signature = try #require(submission["signature"] as? String)
    guard Set(submission.keys) == [
      "messageType", "protocolVersion", "challenge", "challengeId", "deviceId",
      "keyId", "bodyDigest", "signature",
    ],
      submission["messageType"] as? String == "proof-submission",
      (submission["protocolVersion"] as? NSNumber)?.intValue
        == DeviceAuthenticationV2Limits.protocolVersion,
      submission["challenge"] as? String == record.envelope.challenge,
      submission["deviceId"] as? String == record.envelope.deviceId,
      submission["keyId"] as? String == record.envelope.keyId,
      submission["bodyDigest"] as? String == record.envelope.bodyDigest,
      try DeviceAuthenticationProtocolV2.verifySignature(
        publicKey: publicKey,
        signature: signature,
        envelope: record.envelope
      )
    else {
      record.status = "failed"
      challengeRecords[challengeID] = record
      preResolutionAdmissionFailures += 1
      postResolutionAdmissionFailures += 1
      authenticationAnomalies += 1
      return AgentHTTPResponse(statusCode: 401, retryAfter: nil, body: Data())
    }
    successfulProofVerifications += 1
    issuedSessions += 1
    record.status = "consumed"
    challengeRecords[challengeID] = record
    return AgentHTTPResponse(
      statusCode: 200,
      retryAfter: nil,
      body: try issuedResponse(
        credentialBytes: Data(repeating: 0x55, count: 32),
        challengeID: challengeID
      )
    )
  }

  func inventory(
    body _: Data,
    credential _: DeviceSessionCredential
  ) async throws -> AgentHTTPResponse {
    throw AgentHTTPTransportError.invalidRequest
  }

  func snapshot() -> OverlappingAuthoritySnapshot {
    OverlappingAuthoritySnapshot(
      challengeStatuses: challengeRecords.mapValues(\.status),
      challengeRequests: challenges,
      sessionRequests: sessions,
      successfulProofVerifications: successfulProofVerifications,
      preResolutionAdmissionFailures: preResolutionAdmissionFailures,
      postResolutionAdmissionFailures: postResolutionAdmissionFailures,
      authenticationAnomalies: authenticationAnomalies,
      issuedSessions: issuedSessions
    )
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
