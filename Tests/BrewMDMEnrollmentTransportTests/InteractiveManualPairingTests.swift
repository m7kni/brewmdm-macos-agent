import BrewMDMProtocol
import Foundation
import Synchronization
import Testing

@testable import BrewMDMEnrollmentTransport

struct ReaderSelectionFixture: Sendable {
  let occurrence: String
  let enrolment: String
  let generation: String

  func body() throws -> Data {
    try JSONSerialization.data(withJSONObject: [
      "schemaId": "urn:brewmdm:protocol:device-enrollment-reader-selection:v1",
      "instanceId": testInstanceId, "claimId": testClaimId, "deviceId": testDeviceId, "keyId": testKeyId,
      "occurrenceId": occurrence, "enrolmentId": enrolment, "authenticationGeneration": generation,
      "expiresAt": 1_785_751_800,
    ] as [String: Any])
  }
}

struct InteractiveManualPairingTests {
  enum Scenario: CaseIterable {
    case retry, wrongDigest, withdrawn, restaged, changedGeneration, expired, ordinary
  }

  @Test(arguments: Scenario.allCases)
  func manualSelection(_ scenario: Scenario) async throws {
    let enrolment = "123e4567-e89b-42d3-a456-426614174007"
    let generation = "123e4567-e89b-42d3-a456-426614174008"
    let occurrence = "123e4567-e89b-42d3-a456-426614174009"
    let replacement = "123e4567-e89b-42d3-a456-426614174010"
    let paired = try DeviceEnrollmentCommitmentProtocolV1.encodePairedProposal(.init(
      authenticationGeneration: generation, claimId: testClaimId, deviceId: testDeviceId,
      enrolmentId: enrolment, instanceId: testInstanceId, keyId: testKeyId
    ))
    let expected = scenario == .ordinary ? canonicalMacOSProposal : paired
    let signingKey = EnrollmentTestSigningKey()
    let publicKey = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
      try await signingKey.publicKeyX963()
    )
    let changed = Mutex(false)
    let attempts = Mutex([(Data, String)]())
    let transport = EnrollmentTestTransport(
      createClaim: { body in
        EnrollmentHTTPResponse(
          statusCode: 201, retryAfter: nil,
          body: try createdResponse(bodyDigest: digest(body), claimSecret: Data(0..<32))
        )
      },
      provePreapproval: { _, _, _ in
        EnrollmentHTTPResponse(statusCode: 204, retryAfter: nil, body: Data())
      },
      claimChallenge: { body, _, _ in
        #expect(body == expected, "manual challenge must use the selected canonical proposal")
        if scenario == .changedGeneration { changed.withLock { $0 = true } }
        return EnrollmentHTTPResponse(
          statusCode: 200, retryAfter: nil,
          body: try challengeResponse(bodyDigest: digest(scenario == .wrongDigest ? canonicalMacOSProposal : expected))
        )
      },
      completeEnrollment: { body, _, _, key in
        try assertCommitmentProof(body, publicKey: publicKey, expectedEnvelope: completionEnvelope(bodyDigest: digest(expected)))
        let count = attempts.withLock { values in
          values.append((body, key))
          return values.count
        }
        if count == 1 { throw EnrollmentHTTPTransportError.cancelledPostDispatch }
        return EnrollmentHTTPResponse(statusCode: 200, retryAfter: nil, body: interactiveCompletionResponse(credentialState: "not-reissued"))
      }
    )
    await transport.setSelection {
      if scenario == .ordinary { return nil }
      if changed.withLock({ $0 }) {
        if scenario == .withdrawn { return nil }
        if scenario == .restaged { return .init(occurrence: replacement, enrolment: enrolment, generation: generation) }
        if scenario == .changedGeneration { return .init(occurrence: occurrence, enrolment: enrolment, generation: replacement) }
      }
      return .init(occurrence: occurrence, enrolment: enrolment, generation: generation)
    }
    let client = InteractiveDeviceEnrollmentClient(
      origin: try EnrollmentOrigin(#require(URL(string: "https://brewmdm.uk"))),
      signingKey: signingKey, transport: transport,
      platformPrefixValidator: TopologyOmittingPlatformPrefixValidator(),
      unixSeconds: { scenario == .expired && changed.withLock({ $0 }) ? 1_785_751_500 : 1_785_751_200 },
      idempotencyKey: { "enrollment-operation-0001" }
    )
    let pending = try await client.begin(proposedDeviceName: "Build Mac", proposedPlacement: "engineering/macos")
    try await pending.provePreapproval()
    if scenario == .changedGeneration || scenario == .wrongDigest {
      await #expect(throws: EnrollmentTransportError.terminal) { _ = try await pending.complete() }
      #expect(await transport.requestCounts() == [1, 1, 1, 0])
      return
    }
    await #expect(throws: EnrollmentTransportError.retryable(.completion)) { _ = try await pending.complete() }
    changed.withLock { $0 = true }
    if scenario == .retry || scenario == .ordinary {
      let result = try await pending.complete()
      #expect(result.receipt.deviceId == testDeviceId)
      let sent = attempts.withLock { $0 }
      try #require(sent.count == 2)
      #expect(sent[0].0 == sent[1].0)
      #expect(sent[0].1 == sent[1].1)
    } else {
      await #expect(throws: EnrollmentTransportError.terminal) { _ = try await pending.complete() }
      #expect(await transport.requestCounts() == [1, 1, 1, 1])
    }
  }
}
