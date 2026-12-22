import Foundation
import Synchronization
import Testing

@testable import BrewMDMEnrollmentTransport

@Suite("Interactive enrolment behind a failing gateway")
struct InteractiveGatewayFailureTests {
  @Test("a gateway failure after approval keeps the claim and replays the exact completion", arguments: [502, 504])
  func gatewayFailureKeepsApprovedClaim(_ status: Int) async throws {
    let challenges = Mutex(0)
    let completions = Mutex([(Data, String)]())
    let transport = EnrollmentTestTransport(
      createClaim: createClaim,
      provePreapproval: { _, _, _ in EnrollmentHTTPResponse(statusCode: 204, retryAfter: nil, body: Data()) },
      claimChallenge: { body, _, _ in
        let count = challenges.withLock { value in
          value += 1
          return value
        }
        if count == 1 { return gatewayFailure(status) }
        return EnrollmentHTTPResponse(
          statusCode: 200, retryAfter: nil, body: try challengeResponse(bodyDigest: digest(body))
        )
      },
      completeEnrollment: { body, _, _, key in
        let count = completions.withLock { values in
          values.append((body, key))
          return values.count
        }
        if count == 1 { return gatewayFailure(status) }
        return EnrollmentHTTPResponse(
          statusCode: 200, retryAfter: nil, body: interactiveCompletionResponse(credentialState: "not-reissued")
        )
      }
    )
    let pending = try await begin(transport)
    try await pending.provePreapproval()

    for _ in 0..<2 {
      await #expect(throws: EnrollmentTransportError.retryable(.completion)) {
        _ = try await pending.complete()
      }
    }
    let result = try await pending.complete()

    #expect(result.receipt.deviceId == testDeviceId)
    #expect(await transport.requestCounts() == [1, 1, 2, 2])
    let sent = completions.withLock { $0 }
    try #require(sent.count == 2)
    #expect(sent[0].0 == sent[1].0)
    #expect(sent[0].1 == sent[1].1)
  }

  @Test("a gateway failure on claim creation is retryable", arguments: [502, 504])
  func gatewayFailureRetriesClaimCreation(_ status: Int) async throws {
    let transport = EnrollmentTestTransport(
      createClaim: { _ in gatewayFailure(status) },
      provePreapproval: unexpectedClaimAction,
      claimChallenge: unexpectedClaimAction,
      completeEnrollment: unexpectedCompletion
    )
    await #expect(throws: EnrollmentTransportError.retryable(.preapproval)) {
      _ = try await begin(transport)
    }
    #expect(await transport.requestCounts() == [1, 0, 0, 0])
  }

  // The server refuses a second interactive proof once the first has committed,
  // and a gateway failure does not say whether it did.
  @Test("a gateway failure on an interactive proof does not repeat the proof", arguments: [502, 504])
  func gatewayFailureDoesNotRepeatInteractiveProof(_ status: Int) async throws {
    let transport = EnrollmentTestTransport(
      createClaim: createClaim,
      provePreapproval: { _, _, _ in gatewayFailure(status) },
      claimChallenge: unexpectedClaimAction,
      completeEnrollment: unexpectedCompletion
    )
    let pending = try await begin(transport)

    for _ in 0..<2 {
      await #expect(throws: EnrollmentTransportError.terminal) {
        try await pending.provePreapproval()
      }
    }
    #expect(await transport.requestCounts() == [1, 1, 0, 0])
  }

  private func begin(_ transport: EnrollmentTestTransport) async throws -> PendingEnrollmentCapability {
    let client = InteractiveDeviceEnrollmentClient(
      origin: try EnrollmentOrigin(#require(URL(string: "https://brewmdm.uk"))),
      signingKey: EnrollmentTestSigningKey(),
      transport: transport,
      platformPrefixValidator: TopologyOmittingPlatformPrefixValidator(),
      unixSeconds: { 1_785_751_200 },
      idempotencyKey: { "enrollment-operation-0001" }
    )
    return try await client.begin(proposedDeviceName: "Build Mac", proposedPlacement: "engineering/macos")
  }
}

private let createClaim: EnrollmentTestTransport.CreateClaim = { body in
  EnrollmentHTTPResponse(
    statusCode: 201, retryAfter: nil,
    body: try createdResponse(bodyDigest: digest(body), claimSecret: Data(0..<32))
  )
}

private let unexpectedCompletion: EnrollmentTestTransport.Completion = { _, _, _, _ in
  Issue.record("unexpected completion")
  return EnrollmentHTTPResponse(statusCode: 500, retryAfter: nil, body: Data())
}

private func gatewayFailure(_ status: Int) -> EnrollmentHTTPResponse {
  EnrollmentHTTPResponse(statusCode: status, retryAfter: nil, body: Data())
}
