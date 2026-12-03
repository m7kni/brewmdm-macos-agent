import BrewMDMBuild
import BrewMDMProtocol
import Foundation
import Synchronization
import Testing

@testable import BrewMDMEnrollmentTransport

@Suite("Reusable direct device enrolment")
struct ReusableDeviceEnrollmentTests {
  @Test("reusable direct claim signs the server projection and replays the exact commitment", arguments: [200, 401])
  func reusableDirectClaim(finalStatus: Int) async throws {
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
        if finalStatus == 200, attempt == 1 {
          throw EnrollmentHTTPTransportError.transportFailedPostDispatch
        }
        return .init(
          statusCode: finalStatus, retryAfter: nil,
          body: finalStatus == 200 ? completionResponse(credentialState: "not-reissued") : Data()
        )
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
    let pending = try await client.beginReusable(
      token: token, proposedDeviceName: "Build Mac", expectedPlacement: "engineering/macos"
    )
    try await pending.provePreapproval()
    if finalStatus == 200 {
      await #expect(throws: EnrollmentTransportError.retryable(.completion)) {
        _ = try await pending.complete()
      }
      let result = try await pending.complete()
      #expect(result.receipt.deviceId == testDeviceId)
      #expect(result.approvalProvenance == .organisationalAuthorisation)
      #expect(result.sessionCredential == nil)
      let sent = submissions.withLock { $0 }
      try #require(sent.count == 2)
      #expect(sent[0].0 == sent[1].0)
      #expect(sent[0].1 == sent[1].1)
      #expect(await transport.requestCounts() == [1, 1, 1, 2])
    } else {
      await #expect(throws: EnrollmentTransportError.terminal) { _ = try await pending.complete() }
      await #expect(throws: EnrollmentTransportError.terminal) { _ = try await pending.complete() }
      #expect(await transport.requestCounts() == [1, 1, 1, 1])
    }
  }
}
