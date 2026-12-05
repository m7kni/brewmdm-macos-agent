import BrewMDMBuild
import BrewMDMProtocol
import Foundation
import Synchronization
import Testing

@testable import BrewMDMEnrollmentTransport

@Suite("Reusable direct device enrolment")
struct ReusableDeviceEnrollmentTests {
  enum CompletionReply: CaseIterable, Sendable {
    case issued, claimRefused, challengeRefused, refusal, wrongReceipt, wrongPlacement
    case lostResponse, incomplete, unreadable, incompleteThenWrongReceipt

    var permitsReplay: Bool {
      switch self {
      case .lostResponse, .incomplete, .unreadable, .incompleteThenWrongReceipt: true
      default: false
      }
    }

    func response(attempt: Int) throws -> EnrollmentHTTPResponse {
      let receipt = clientCompletionResponse(credentialState: "not-reissued")
      if attempt == 2, self == .incompleteThenWrongReceipt {
        return try Self.makeWrongReceipt(receipt)
      }
      if attempt > 1 {
        return .init(statusCode: 200, retryAfter: nil, body: receipt)
      }
      switch self {
      case .issued:
        return .init(statusCode: 200, retryAfter: nil, body: clientCompletionResponse(credentialState: "issued"))
      case .claimRefused, .challengeRefused:
        Issue.record("an earlier refusal must not reach completion")
        return .init(statusCode: 500, retryAfter: nil, body: Data())
      case .lostResponse:
        throw EnrollmentHTTPTransportError.transportFailedPostDispatch
      case .incomplete, .incompleteThenWrongReceipt:
        return .init(statusCode: 200, retryAfter: nil, body: Data(#"{"credentialState":"not-reissued"}"#.utf8))
      case .unreadable:
        return .init(statusCode: 200, retryAfter: nil, body: Data(receipt.dropLast()))
      case .refusal:
        return .init(statusCode: 401, retryAfter: nil, body: Data())
      case .wrongReceipt:
        return try Self.makeWrongReceipt(receipt)
      case .wrongPlacement:
        var document = try #require(JSONSerialization.jsonObject(with: receipt) as? [String: Any])
        var fields = try #require(document["receipt"] as? [String: Any])
        fields["placement"] = "other-placement"
        document["receipt"] = fields
        return .init(statusCode: 200, retryAfter: nil, body: try JSONSerialization.data(withJSONObject: document))
      }
    }

    private static func makeWrongReceipt(_ receipt: Data) throws -> EnrollmentHTTPResponse {
      let receiptText = try #require(String(validating: receipt, as: UTF8.self))
      let wrong = receiptText.replacingOccurrences(of: testDeviceId, with: "11111111-1111-4111-8111-111111111111")
      return .init(statusCode: 200, retryAfter: nil, body: Data(wrong.utf8))
    }
  }

  @Test("reusable direct claim signs the server projection and replays only ambiguous completion", arguments: CompletionReply.allCases)
  func reusableDirectClaim(reply: CompletionReply) async throws {
    let signingKey = EnrollmentTestSigningKey()
    let publicKey = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
      try await signingKey.publicKeyX963()
    )
    let token = Data(repeating: 0x61, count: DeviceAuthenticationV2Limits.credentialBytes)
    let useID = "11111111-1111-4111-8111-111111111111"
    let variant = BrewMDMAgentBuild.variant.endpointUpdateVariant.rawValue
    let projection = Data((
      #"{"authorizationUseId":"\#(useID)","challengeId":"\#(preapprovalChallengeId)","claimId":"\#(testClaimId)","#
      + #""deviceId":"\#(testDeviceId)","endpointUpdateVariant":"\#(variant)","keyId":"\#(testKeyId)","#
      + #""proposedDeviceName":"Build Mac","publicKey":"\#(publicKey)"}"#
    ).utf8)
    let proofDigest = digest(Data("brewmdm.pre-authorisation-proof-projection.v1\0".utf8) + projection)
    let claimSecretBytes = Data(0..<32)
    var claim = try #require(JSONSerialization.jsonObject(with: createdResponse(
      bodyDigest: proofDigest, claimSecret: claimSecretBytes
    )) as? [String: Any])
    claim["messageType"] = "preauthorized-claim-created"
    claim["authorizationUseId"] = useID
    claim["expiresAt"] = 1_785_751_500
    claim.removeValue(forKey: "locatorCode")
    claim.removeValue(forKey: "verificationUri")
    let created = try JSONSerialization.data(withJSONObject: claim)
    let lostInitiation = Mutex<Data?>(nil)
    let submissions = Mutex([(Data, String)]())
    let transport = EnrollmentTestTransport(
      createClaim: { body in
        let request = try PreauthorisedEnrollmentProtocolV2.decodeTransport(body)
        #expect(request["messageType"] as? String == "preauthorized-claim-initiation")
        #expect(request["publicKey"] as? String == publicKey)
        // Compare as a Boolean so a failed assertion never prints the bearer.
        let matches = request["preAuthorization"] as? String
          == DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(token)
        #expect(matches)
        if reply == .claimRefused {
          let refused = Data(#"{"messageType":"preauthorized-claim-refused","protocolVersion":2,"reason":"authorization-refused"}"#.utf8)
          return .init(statusCode: 403, retryAfter: nil, body: refused)
        }
        if reply == .lostResponse {
          let first = lostInitiation.withLock { previous -> Data? in
            defer { previous = body }
            return previous
          }
          guard let first else {
            throw EnrollmentHTTPTransportError.transportFailedPostDispatch
          }
          let exactReplay = body == first
          #expect(exactReplay)
          return .init(statusCode: 200, retryAfter: nil, body: created)
        }
        return .init(statusCode: 201, retryAfter: nil, body: created)
      },
      provePreapproval: { body, claimID, _ in
        #expect(claimID == testClaimId)
        try assertProof(body, publicKey: publicKey, expectedEnvelope: preapprovalEnvelope(bodyDigest: proofDigest))
        return .init(statusCode: 204, retryAfter: nil, body: Data())
      },
      claimChallenge: { body, claimID, _ in
        #expect(claimID == testClaimId)
        #expect(body == canonicalMacOSProposal)
        if reply == .challengeRefused {
          return .init(statusCode: 401, retryAfter: nil, body: Data())
        }
        return .init(statusCode: 200, retryAfter: nil, body: try challengeResponse(bodyDigest: digest(body)))
      },
      completeEnrollment: { body, claimID, _, idempotencyKey in
        #expect(claimID == testClaimId)
        try assertCommitmentProof(body, publicKey: publicKey, expectedEnvelope: completionEnvelope(
          bodyDigest: digest(canonicalMacOSProposal)
        ))
        let attempt = submissions.withLock { saved in
          saved.append((body, idempotencyKey))
          return saved.count
        }
        return try reply.response(attempt: attempt)
      }
    )
    let client = InteractiveDeviceEnrollmentClient(
      origin: try EnrollmentOrigin(#require(URL(string: "https://control.example.test"))),
      signingKey: signingKey,
      transport: transport,
      platformPrefixValidator: TopologyOmittingPlatformPrefixValidator(),
      unixSeconds: { 1_785_751_200 },
      idempotencyKey: { UUID().uuidString.lowercased() }
    )
    try await checkTranscript(reply, client: client, token: token, transport: transport)
    if reply.permitsReplay {
      let sent = submissions.withLock { $0 }
      try #require(sent.count == 2)
      #expect(sent[0].0 == sent[1].0)
      #expect(sent[0].1 == sent[1].1)
    }
  }

  private func checkTranscript(
    _ reply: CompletionReply,
    client: InteractiveDeviceEnrollmentClient,
    token: Data,
    transport: EnrollmentTestTransport
  ) async throws {
    let begin = {
      try await client.beginReusable(token: token, proposedDeviceName: "Build Mac", expectedPlacement: "engineering/macos")
    }
    if reply == .claimRefused {
      await #expect(throws: EnrollmentTransportError.terminal) { _ = try await begin() }
      #expect(await transport.requestCounts() == [1, 0, 0, 0])
      return
    }
    if reply == .lostResponse {
      await #expect(throws: EnrollmentTransportError.retryable(.preapproval)) { _ = try await begin() }
    }
    let pending = try await begin()
    try await pending.provePreapproval()
    if reply == .issued {
      let result = try await pending.complete()
      #expect(result.receipt.deviceId == testDeviceId)
      #expect(result.receipt.placement == "engineering/macos")
      #expect(result.approvalProvenance == .organisationalAuthorisation)
      #expect(result.credentialState == .issued)
      #expect(result.sessionCredential != nil)
      #expect(await transport.requestCounts() == [1, 1, 1, 1])
    } else if reply.permitsReplay {
      await #expect(throws: EnrollmentTransportError.retryable(.completion)) {
        _ = try await pending.complete()
      }
      if reply == .incompleteThenWrongReceipt {
        await #expect(throws: EnrollmentTransportError.terminal) { _ = try await pending.complete() }
        await #expect(throws: EnrollmentTransportError.terminal) { _ = try await pending.complete() }
      } else {
        let result = try await pending.complete()
        #expect(result.receipt.deviceId == testDeviceId)
        #expect(result.approvalProvenance == .organisationalAuthorisation)
        #expect(result.sessionCredential == nil)
      }
      #expect(await transport.requestCounts() == [reply == .lostResponse ? 2 : 1, 1, 1, 2])
    } else {
      await #expect(throws: EnrollmentTransportError.terminal) { _ = try await pending.complete() }
      await #expect(throws: EnrollmentTransportError.terminal) { _ = try await pending.complete() }
      #expect(await transport.requestCounts() == [1, 1, 1, reply == .challengeRefused ? 0 : 1])
    }
  }
}
