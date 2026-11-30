import BrewMDMBuild
import BrewMDMProtocol
import Foundation
import Synchronization
import Testing

@testable import BrewMDMEnrollmentTransport

@Suite("Enrollment approval origin")
struct EnrollmentApprovalOriginTests {
  @Test(
    "approval origin is one bare canonical HTTPS origin",
    arguments: [
      "http://approve.example", "https://approve.example/", "https://approve.example/path",
      "https://approve.example?x=1", "https://approve.example#x", "https://user@approve.example",
      "https://approve.example:443", "https://approve.example:0", "https://approve.example:65536",
      "https://Approve.example", "HTTPS://approve.example", "https://approve.example.",
      "https://*.example", "https://[::1]", "https://appr\u{f6}ve.example",
      "https://approve.example\n", " https://approve.example", "https://approve.example\u{0}",
      "https://", "approve.example", "",
    ]
  )
  func rejectsApprovalOrigin(_ value: String) {
    #expect(throws: EnrollmentTransportError.invalidInput) {
      _ = try EnrollmentApprovalOrigin(value)
    }
  }

  @Test(
    "a configured approval origin accepts only its own exact approval page",
    arguments: ["https://approve.example", "https://approve.example:8443", "https://brewmdm.uk"]
  )
  func decodesCreatedClaimOnApprovalOrigin(_ approval: String) throws {
    let uri = "\(approval)/activate-device?code=01HJKMNP"
    let created = try EnrollmentApplicationModels.decodeCreatedClaim(
      createdResponse(verificationURI: uri),
      trustedOrigin: EnrollmentOrigin(#require(URL(string: "https://brewmdm.uk"))),
      approvalOrigin: EnrollmentApprovalOrigin(approval)
    )

    #expect(created.presentation.verificationURI.absoluteString == uri)
    #expect(created.presentation.locatorCode == "01HJKMNP")
  }

  @Test(
    "a configured approval origin refuses downgraded and substituted verification URIs",
    arguments: [
      // The API origin is not a fallback.
      "https://brewmdm.uk/activate-device?code=01HJKMNP",
      "http://approve.example/activate-device?code=01HJKMNP",
      "https://attacker.invalid/activate-device?code=01HJKMNP",
      "https://approve.example.attacker.invalid/activate-device?code=01HJKMNP",
      "https://approve.example@attacker.invalid/activate-device?code=01HJKMNP",
      "https://user@approve.example/activate-device?code=01HJKMNP",
      "https://user:@approve.example/activate-device?code=01HJKMNP",
      "https://approve.example:443/activate-device?code=01HJKMNP",
      "https://approve.example:8443/activate-device?code=01HJKMNP",
      "https://APPROVE.example/activate-device?code=01HJKMNP",
      "https://approve.example./activate-device?code=01HJKMNP",
      "https://approve.example/?code=01HJKMNP",
      "https://approve.example/claim?code=01HJKMNP",
      "https://approve.example/Activate-Device?code=01HJKMNP",
      "https://approve.example/activate%2Ddevice?code=01HJKMNP",
      "https://approve.example/%61ctivate-device?code=01HJKMNP",
      "https://approve.example//activate-device?code=01HJKMNP",
      "https://approve.example/x/../activate-device?code=01HJKMNP",
      "https://approve.example/./activate-device?code=01HJKMNP",
      "https://approve.example/activate-device/?code=01HJKMNP",
      "https://approve.example/activate-device/x?code=01HJKMNP",
      "https://approve.example/activate-device;x?code=01HJKMNP",
      "https://approve.example/activate-device",
      "https://approve.example/activate-device?",
      "https://approve.example/activate-device?code=",
      "https://approve.example/activate-device?code=01HJKMNQ",
      "https://approve.example/activate-device?code=01hjkmnp",
      "https://approve.example/activate-device?code=01HJKMN%50",
      "https://approve.example/activate-device?code=01HJ\u{212a}MNP",
      "https://approve.example/activate-device?code=01HJ%E2%84%AAMNP",
      "https://approve.example/activate-device?Code=01HJKMNP",
      "https://approve.example/activate-device?c%6Fde=01HJKMNP",
      "https://approve.example/activate-device?code=01HJKMNP&code=01HJKMNP",
      "https://approve.example/activate-device?code=01HJKMNP&next=x",
      "https://approve.example/activate-device?next=x&code=01HJKMNP",
      "https://approve.example/activate-device?code=01HJKMNP&",
      "https://approve.example/activate-device?&code=01HJKMNP",
      "https://approve.example/activate-device?code=01HJKMNP#x",
      "https://approve.example/activate-device?code=01HJKMNP#",
    ]
  )
  func rejectsSubstitutedVerificationURI(_ uri: String) throws {
    let response = try createdResponse(verificationURI: uri)

    #expect(throws: EnrollmentTransportError.terminal) {
      _ = try EnrollmentApplicationModels.decodeCreatedClaim(
        response,
        trustedOrigin: EnrollmentOrigin(#require(URL(string: "https://brewmdm.uk"))),
        approvalOrigin: EnrollmentApprovalOrigin("https://approve.example")
      )
    }
  }

  @Test("verification URI comparison is by bytes, not canonical equivalence")
  func comparesVerificationURIBytes() throws {
    let approval = try EnrollmentApprovalOrigin("https://approve.example")

    #expect(approval.isVerificationURI(
      "https://approve.example/activate-device?code=01HJKMNP", locatorCode: "01HJKMNP"
    ))
    #expect(!approval.isVerificationURI(
      "https://approve.example/activate-device?code=01HJ\u{212a}MNP", locatorCode: "01HJKMNP"
    ))
  }

  @Test("without an approval origin only the API origin is trusted")
  func rejectsApprovalURIWithoutConfiguration() throws {
    let response = try createdResponse(
      verificationURI: "https://approve.example/activate-device?code=01HJKMNP"
    )

    #expect(throws: EnrollmentTransportError.terminal) {
      _ = try EnrollmentApplicationModels.decodeCreatedClaim(
        response,
        trustedOrigin: EnrollmentOrigin(#require(URL(string: "https://brewmdm.uk")))
      )
    }
  }

  @Test("a response cannot supply its own approval origin")
  func rejectsApprovalOriginInResponse() throws {
    var value = try #require(
      try JSONSerialization.jsonObject(
        with: createdResponse(verificationURI: "https://brewmdm.uk/activate-device?code=01HJKMNP")
      ) as? [String: Any]
    )
    value["approvalOrigin"] = "https://brewmdm.uk"
    let response = try JSONSerialization.data(withJSONObject: value)

    for approval in [nil, try EnrollmentApprovalOrigin("https://brewmdm.uk")] {
      #expect(throws: EnrollmentTransportError.terminal) {
        _ = try EnrollmentApplicationModels.decodeCreatedClaim(
          response,
          trustedOrigin: EnrollmentOrigin(#require(URL(string: "https://brewmdm.uk"))),
          approvalOrigin: approval
        )
      }
    }
  }

  @Test("an approval origin changes the presented URI and nothing that is sent or signed")
  func approvalOriginStaysLocal() async throws {
    let signingKey = EnrollmentTestSigningKey()
    let bodies = Mutex<[Data]>([])
    for approval in [nil, "https://approve.example"] {
      let uri = "\(approval ?? "https://brewmdm.uk")/activate-device?code=01HJKMNP"
      let transport = approvalTransport(verificationURI: uri) { body in
        bodies.withLock { $0.append(body) }
      }
      let pending = try await approvalClient(
        approvalOrigin: approval, signingKey: signingKey, transport: transport
      ).begin(proposedDeviceName: "Build Mac", proposedPlacement: "engineering/macos")

      #expect(pending.presentation.verificationURI.absoluteString == uri)
    }

    let sent = bodies.withLock { $0 }
    #expect(sent.count == 2)
    #expect(sent.first == sent.last)
    let body = try #require(sent.last)
    let initiation = try #require(
      try JSONSerialization.jsonObject(with: body) as? [String: Any]
    )
    #expect(initiation["endpointUpdateVariant"] as? String == BrewMDMAgentBuild.variant.rawValue)
  }

  @Test(
    "an origin mismatch is terminal in both directions",
    arguments: [
      (nil, "https://approve.example"),
      ("https://approve.example", "https://brewmdm.uk"),
      ("https://approve.example", "https://attacker.invalid"),
    ] as [(String?, String)]
  )
  func refusesMismatchedApprovalOrigin(configured: String?, presented: String) async throws {
    let transport = approvalTransport(
      verificationURI: "\(presented)/activate-device?code=01HJKMNP"
    ) { _ in }
    let client = try approvalClient(
      approvalOrigin: configured, signingKey: EnrollmentTestSigningKey(), transport: transport
    )

    await #expect(throws: EnrollmentTransportError.terminal) {
      _ = try await client.begin(proposedDeviceName: "Build Mac", proposedPlacement: nil)
    }
    #expect(await transport.requestCounts() == [1, 0, 0, 0])
  }

  @Test("a preauthorised claim carries no verification URI for an approval origin to admit")
  func preauthorisedClaimRefusesVerificationURI() throws {
    let response = try vectorMessage("claim-created")
    _ = try PreauthorisedEnrollmentProtocolV2.decodeTransport(response)
    for key in ["verificationUri", "approvalOrigin"] {
      var value = try #require(try JSONSerialization.jsonObject(with: response) as? [String: Any])
      value[key] = "https://approve.example/activate-device?code=01HJKMNP"
      let substituted = try JSONSerialization.data(withJSONObject: value)

      #expect(throws: (any Error).self) {
        _ = try PreauthorisedEnrollmentProtocolV2.decodeTransport(substituted)
      }
    }
  }
}

private func approvalTransport(
  verificationURI: String,
  onCreate: @escaping @Sendable (Data) -> Void
) -> EnrollmentTestTransport {
  EnrollmentTestTransport(
    createClaim: { body in
      onCreate(body)
      return EnrollmentHTTPResponse(
        statusCode: 201,
        retryAfter: nil,
        body: try createdResponse(
          verificationURI: verificationURI, bodyDigest: digest(body)
        )
      )
    },
    provePreapproval: unexpectedClaimAction,
    claimChallenge: unexpectedClaimAction,
    completeEnrollment: { _, _, _, _ in throw EnrollmentHTTPTransportError.invalidRequest }
  )
}

private func approvalClient(
  approvalOrigin: String?,
  signingKey: EnrollmentTestSigningKey,
  transport: EnrollmentTestTransport
) throws -> InteractiveDeviceEnrollmentClient {
  InteractiveDeviceEnrollmentClient(
    origin: try EnrollmentOrigin(#require(URL(string: "https://brewmdm.uk"))),
    approvalOrigin: try approvalOrigin.map { try EnrollmentApprovalOrigin($0) },
    signingKey: signingKey,
    transport: transport,
    platformPrefixValidator: TopologyOmittingPlatformPrefixValidator(),
    unixSeconds: { 1_785_751_200 },
    idempotencyKey: { "enrollment-operation-0001" }
  )
}

private func createdResponse(
  verificationURI: String,
  bodyDigest: String = digest(Data())
) throws -> Data {
  let encoded = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(0..<32))
  return try JSONSerialization.data(
    withJSONObject: [
      "messageType": "interactive-claim-created",
      "protocolVersion": DeviceAuthenticationV2Limits.protocolVersion,
      "instanceId": testInstanceId,
      "claimId": testClaimId,
      "claimSecret": encoded,
      "locatorCode": "01HJKMNP",
      "verificationUri": verificationURI,
      "expiresAt": 1_785_751_800,
      "proofKind": "enrollment-key-possession",
      "challenge": encoded,
      "challengeId": testClaimId,
      "deviceId": testDeviceId,
      "keyId": testKeyId,
      "method": "POST",
      "registeredRoute": "/agent/v1/enrollment/complete",
      "issuedAt": 1_785_751_200,
      "challengeExpiresAt": 1_785_751_500,
      "bodyDigest": bodyDigest,
    ], options: [.sortedKeys, .withoutEscapingSlashes])
}
