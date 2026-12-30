import Foundation
import BrewMDMDeviceIdentity
import BrewMDMProtocol
import Testing

@testable import BrewMDMEnrollmentTransport

@Suite("Enrollment transport models")
struct EnrollmentTransportModelsTests {
  @Test("origin and human input validators enforce the frozen protocol intersection")
  func validatesOriginAndHumanInput() throws {
    _ = try EnrollmentOrigin(#require(URL(string: "https://brewmdm.uk")))
    _ = try EnrollmentOrigin(#require(URL(string: "https://brewmdm.uk:8443")))
    for invalid in [
      "http://brewmdm.uk",
      "https://brewmdm.uk/",
      "https://brewmdm.uk/path",
      "https://brewmdm.uk?query=true",
      "https://brewmdm.uk#fragment",
      "https://user@brewmdm.uk",
      "https://user:password@brewmdm.uk",
      "https:///missing-host",
    ] {
      #expect(throws: EnrollmentTransportError.invalidInput) {
        _ = try EnrollmentOrigin(#require(URL(string: invalid)))
      }
    }

    try EnrollmentApplicationModels.validateHumanInput(
      deviceName: String(repeating: "é", count: 64),
      placement: String(repeating: "é", count: 128)
    )
    for invalidName in ["", String(repeating: "é", count: 65), "build\nmac"] {
      #expect(throws: EnrollmentTransportError.invalidInput) {
        try EnrollmentApplicationModels.validateHumanInput(
          deviceName: invalidName,
          placement: nil
        )
      }
    }
    for invalidPlacement in ["", String(repeating: "é", count: 129), "engineering\u{7f}"] {
      #expect(throws: EnrollmentTransportError.invalidInput) {
        try EnrollmentApplicationModels.validateHumanInput(
          deviceName: "Build Mac",
          placement: invalidPlacement
        )
      }
    }
  }

  @Test("created response establishes canonical server IDs and a trusted-origin presentation")
  func decodesCreatedClaim() throws {
    let created = try EnrollmentApplicationModels.decodeCreatedClaim(
      validCreatedResponse(),
      trustedOrigin: try EnrollmentOrigin(#require(URL(string: "https://brewmdm.uk")))
    )

    #expect(created.claimId == claimId)
    #expect(created.instanceId == instanceId)
    #expect(created.deviceId == deviceId)
    #expect(created.keyId == keyId)
    let expectedVerificationURI = try #require(
      URL(string: "https://brewmdm.uk/activate-device?code=01HJKMNP")
    )
    #expect(created.presentation == EnrollmentPresentation(
      verificationURI: expectedVerificationURI,
      locatorCode: "01HJKMNP",
      expiresAt: 1_785_751_800
    ))
    #expect(created.preapprovalEnvelope.proofKind == .enrollmentKeyPossession)
    #expect(created.preapprovalEnvelope.challengeId == challengeId)
    #expect(created.preapprovalEnvelope.expiresAt == 1_785_751_500)
    #expect(created.claimSecret.withUnsafeBytes { Data($0) } == secretBytes)
    #expect(String(describing: created.claimSecret) == "DeviceClaimSecret(<redacted>)")
  }

  @Test(
    "created response rejects duplicate unknown missing malformed or locator-substituted members",
    arguments: CreatedViolation.allCases
  )
  func rejectsCreatedViolation(_ violation: CreatedViolation) throws {
    let response = try createdResponse(violation: violation)

    #expect(throws: EnrollmentTransportError.terminal) {
      _ = try EnrollmentApplicationModels.decodeCreatedClaim(
        response,
        trustedOrigin: EnrollmentOrigin(#require(URL(string: "https://brewmdm.uk")))
      )
    }
  }

  @Test("proof submission carries the raw signed challenge and rejects missing duplicate or full-envelope fields")
  func validatesCompactProofSubmission() throws {
    try EnrollmentApplicationModels.validateProofSubmission(proofSubmissionData())

    for invalid in [
      proofSubmissionJSON().replacing(#""challenge":"\#(challenge)","#, with: ""),
      proofSubmissionJSON().replacing(#""challengeId":"\#(challengeId)","#, with: ""),
      proofSubmissionJSON().replacing(#""signature":"\#(signature)""#, with: #""signature":"\#(signature)","extra":true"#),
      proofSubmissionJSON().replacing(
        #""bodyDigest":"\#(digest)""#,
        with: #""bodyDigest":"\#(digest)","bodyDigest":"\#(digest)""#
      ),
      proofSubmissionJSON().replacing(
        #""challengeId":"\#(challengeId)""#,
        with: #""challengeId":"\#(challengeId)","instanceId":"\#(instanceId)""#
      ),
    ] {
      #expect(throws: EnrollmentTransportError.terminal) {
        try EnrollmentApplicationModels.validateProofSubmission(Data(invalid.utf8))
      }
    }
  }

  @Test("issued completion returns its bearer only as a redacted in-memory credential")
  func decodesCompletionStates() throws {
    let issued = try EnrollmentApplicationModels.decodeCompletion(
      completionResponse(credentialState: "issued"),
      expected: expectedReceipt,
      platformPrefix: testPlatformPrefix
    )
    let replayed = try EnrollmentApplicationModels.decodeCompletion(
      completionResponse(credentialState: "not-reissued"),
      expected: expectedReceipt,
      platformPrefix: testPlatformPrefix
    )

    let expectedCredential = try DeviceAuthenticationProtocolV2.decodeCanonicalBase64URL(
      sessionToken,
      expectedByteCount: DeviceAuthenticationV2Limits.credentialBytes
    )
    #expect(issued.credentialState == .issued)
    #expect(
      issued.sessionCredential?.withUnsafeBytes { Data($0) }
        == expectedCredential
    )
    #expect(replayed.credentialState == .notReissued)
    #expect(replayed.sessionCredential == nil)
    #expect(issued != replayed)
    #expect(issued.receipt == EnrollmentReceipt(
      instanceId: instanceId,
      deviceId: deviceId,
      keyId: keyId,
      deviceName: "Build Mac",
      placement: "engineering/macos",
      deviceAuthorityVersion: 1,
      expectedPolicyKeyEpoch: 1,
      enrolledAt: "2026-08-03T10:00:00.000Z"
    ))
    let reflected = String(reflecting: issued)
    #expect(!reflected.contains(sessionId))
    #expect(!reflected.contains(sessionToken))
    #expect(!reflected.contains(claimId))
  }

  @Test(
    "completion rejects wrapper receipt session and trusted-correlation violations",
    arguments: CompletionViolation.allCases
  )
  func rejectsCompletionViolation(_ violation: CompletionViolation) throws {
    #expect(throws: EnrollmentTransportError.terminal) {
      _ = try EnrollmentApplicationModels.decodeCompletion(
        completionResponse(violation: violation),
        expected: expectedReceipt,
        platformPrefix: testPlatformPrefix
      )
    }
  }

  // The token fixes the placement, and the claim's answer does not say what it is.
  @Test("a token enrolment takes the placement in the receipt", arguments: [nil, "finance"] as [String?])
  func tokenReceiptSetsThePlacement(_ proposed: String?) throws {
    let result = try EnrollmentApplicationModels.decodeCompletion(
      completionResponse(),
      expected: ExpectedEnrollmentReceipt(
        instanceId: instanceId, claimId: claimId, deviceId: deviceId, keyId: keyId,
        deviceName: "Build Mac", placement: proposed, deviceAuthorityVersion: 1,
        expectedPolicyKeyEpoch: 1, approvalProvenance: .organisationalAuthorisation
      ),
      platformPrefix: testPlatformPrefix
    )
    #expect(result.receipt.placement == "engineering/macos")
  }

  @Test("public values and capability are Sendable and expose no authority through reflection")
  func publicValuesAndCapabilityAreRedacted() async throws {
    let origin = try EnrollmentOrigin(URL(string: "https://brewmdm.uk")!)
    let presentation = EnrollmentPresentation(
      verificationURI: URL(string: "https://brewmdm.uk/activate-device?code=01HJKMNP")!,
      locatorCode: "01HJKMNP",
      expiresAt: 1_785_751_800
    )
    let receipt = EnrollmentReceipt(
      instanceId: "123e4567-e89b-42d3-a456-426614174000",
      deviceId: "123e4567-e89b-42d3-a456-426614174002",
      keyId: "123e4567-e89b-42d3-a456-426614174003",
      deviceName: "Build Mac",
      placement: "engineering/macos",
      deviceAuthorityVersion: 1,
      expectedPolicyKeyEpoch: 1,
      enrolledAt: "2026-08-03T10:00:00.000Z"
    )
    let backing = StubCapabilityBacking(result: EnrollmentResult(
      receipt: receipt,
      platformPrefix: testPlatformPrefix
    ))
    let capability = PendingEnrollmentCapability(
      presentation: presentation,
      backing: backing
    )

    requireSendable(origin)
    requireSendable(presentation)
    requireSendable(receipt)
    requireSendable(EnrollmentResult(receipt: receipt, platformPrefix: testPlatformPrefix))
    requireSendable(EnrollmentRetryState.preapproval)
    requireSendable(EnrollmentTransportError.retryable(.completion))
    requireSendable(capability)
    #expect(origin.url.absoluteString == "https://brewmdm.uk")
    #expect(capability.presentation == presentation)
    try await capability.provePreapproval()
    #expect(try await capability.complete() == EnrollmentResult(
      receipt: receipt,
      platformPrefix: testPlatformPrefix
    ))
    #expect(await backing.counts() == [1, 1])

    #expect(String(describing: capability) == "PendingEnrollmentCapability(<redacted>)")
    #expect(String(reflecting: capability) == "PendingEnrollmentCapability(<redacted>)")
    let reflected = Mirror(reflecting: capability).children.map { String(describing: $0.value) }
    #expect(reflected == ["<redacted>"])
  }

  @Test("errors and retry states have fixed non-secret descriptions")
  func errorsAndRetryStatesAreFixed() {
    let errors: [EnrollmentTransportError] = [
      .invalidInput,
      .terminal,
      .tokenRefused,
      .cancelled,
      .retryable(.preapproval),
      .retryable(.completion),
      .blocked(.activeNameConflict),
      .preapprovalOutcomeUnknown,
      .concurrentAction,
    ]

    #expect(errors.map(String.init(describing:)) == [
      "invalid-input",
      "terminal",
      "token-refused",
      "cancelled",
      "retryable-preapproval",
      "retryable-completion",
      "blocked-active-name-conflict",
      "preapproval-outcome-unknown",
      "concurrent-action",
    ])
    #expect(errors.map(String.init(reflecting:)) == errors.map(String.init(describing:)))
    #expect(String(describing: EnrollmentRetryState.preapproval) == "preapproval")
    #expect(String(reflecting: EnrollmentRetryState.completion) == "completion")
    #expect(String(describing: EnrollmentBlockReason.activeNameConflict) == "active-name-conflict")
  }

  @Test("JSON preflight rejects excessive nesting and aggregate nodes before decoding")
  func limitsJSONPreflightComplexity() {
    #expect(throws: EnrollmentTransportError.terminal) {
      try EnrollmentJSONPreflight.validate(
        Data(deeplyNestedJSON(depth: DeviceAuthenticationV2Limits.nestingDepth + 1).utf8)
      )
    }
    #expect(throws: EnrollmentTransportError.terminal) {
      try EnrollmentJSONPreflight.validate(
        Data(wideJSON(nodeCount: DeviceAuthenticationV2Limits.aggregateJsonNodes + 1).utf8)
      )
    }
  }
}

private let instanceId = "123e4567-e89b-42d3-a456-426614174000"
private let claimId = "123e4567-e89b-42d3-a456-426614174001"
private let deviceId = "123e4567-e89b-42d3-a456-426614174002"
private let keyId = "123e4567-e89b-42d3-a456-426614174003"
private let challengeId = "123e4567-e89b-42d3-a456-426614174004"
private let sessionId = "123e4567-e89b-42d3-a456-426614174005"
private let secretBytes = Data((0..<32).map(UInt8.init))
private let challenge = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data((32..<64).map(UInt8.init)))
private let digest = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data((64..<96).map(UInt8.init)))
private let signature: String = {
  var bytes = Data(repeating: 0, count: 64)
  bytes[31] = 1
  bytes[63] = 1
  return DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(bytes)
}()
private let sessionToken = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data((160..<192).map(UInt8.init)))

private let expectedReceipt = ExpectedEnrollmentReceipt(
  instanceId: instanceId,
  claimId: claimId,
  deviceId: deviceId,
  keyId: keyId,
  deviceName: "Build Mac",
  placement: "engineering/macos",
  deviceAuthorityVersion: 1,
  expectedPolicyKeyEpoch: 1
)

private func deeplyNestedJSON(depth: Int) -> String {
  String(repeating: #"{"value":"#, count: depth)
    + "0"
    + String(repeating: "}", count: depth)
}

private func wideJSON(nodeCount: Int) -> String {
  "[" + Array(repeating: "0", count: nodeCount).joined(separator: ",") + "]"
}

enum CreatedViolation: CaseIterable, CustomTestStringConvertible, Sendable {
  case duplicate
  case unknown
  case missing
  case malformedUUID
  case malformedLocator
  case foreignOrigin
  case substitutedLocator
  case duplicateLocatorQuery

  var testDescription: String { String(describing: self) }
}

enum CompletionViolation: CaseIterable, CustomTestStringConvertible, Sendable {
  case duplicateOuter
  case duplicateReceipt
  case equivalentReceiptKeys
  case duplicateSession
  case unknownOuter
  case unknownReceipt
  case unknownSession
  case missingOuter
  case missingReceipt
  case missingSession
  case noncanonicalInstanceId
  case substitutedClaimId
  case substitutedDeviceId
  case substitutedKeyId
  case substitutedDeviceName
  case substitutedPlacement
  case substitutedDeviceAuthorityVersion
  case substitutedExpectedPolicyKeyEpoch
  case noncanonicalTimestamp
  case idleLifetime
  case absoluteLifetime
  case wrongSessionScheme
  case malformedSessionToken
  case sessionIssuedAt
  case sessionIdleExpiresAt
  case sessionExpiresAt
  case issuedWithoutSession
  case replayWithSession

  var testDescription: String { String(describing: self) }
}

private func createdResponse(violation: CreatedViolation? = nil) throws -> Data {
  var json = String(decoding: validCreatedResponse(), as: UTF8.self)
  switch violation {
  case nil:
    break
  case .duplicate:
    json = json.replacing(#""claimId":"\#(claimId)""#, with: #""claimId":"\#(claimId)","claimId":"\#(claimId)""#)
  case .unknown:
    json = json.replacing(#""bodyDigest":"\#(digest)""#, with: #""bodyDigest":"\#(digest)","extra":true"#)
  case .missing:
    json = json.replacing(#""locatorCode":"01HJKMNP","#, with: "")
  case .malformedUUID:
    json = json.replacing(claimId, with: claimId.uppercased())
  case .malformedLocator:
    json = json.replacing("01HJKMNP", with: "01HIKMNP")
  case .foreignOrigin:
    json = json.replacing("https://brewmdm.uk", with: "https://attacker.invalid")
  case .substitutedLocator:
    json = json.replacing("code=01HJKMNP", with: "code=01HJKMNQ")
  case .duplicateLocatorQuery:
    json = json.replacing("code=01HJKMNP", with: "code=01HJKMNP&code=01HJKMNP")
  }
  return Data(json.utf8)
}

private func validCreatedResponse() -> Data {
  Data(
    #"{"messageType":"interactive-claim-created","protocolVersion":2,"instanceId":"\#(instanceId)","claimId":"\#(claimId)","claimSecret":"\#(DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(secretBytes))","locatorCode":"01HJKMNP","verificationUri":"https://brewmdm.uk/activate-device?code=01HJKMNP","expiresAt":1785751800,"proofKind":"enrollment-key-possession","challenge":"\#(challenge)","challengeId":"\#(challengeId)","deviceId":"\#(deviceId)","keyId":"\#(keyId)","method":"POST","registeredRoute":"/agent/v1/enrollment/complete","issuedAt":1785751200,"challengeExpiresAt":1785751500,"bodyDigest":"\#(digest)"}"#.utf8
  )
}

private func proofSubmissionData() -> Data {
  Data(proofSubmissionJSON().utf8)
}

private func proofSubmissionJSON() -> String {
  #"{"messageType":"proof-submission","protocolVersion":2,"challenge":"\#(challenge)","challengeId":"\#(challengeId)","deviceId":"\#(deviceId)","keyId":"\#(keyId)","bodyDigest":"\#(digest)","signature":"\#(signature)"}"#
}

private func completionResponse(
  credentialState: String = "issued",
  violation: CompletionViolation? = nil
) -> Data {
  let session = #""session":{"messageType":"device-session","protocolVersion":2,"authorizationScheme":"Bearer","sessionToken":"\#(sessionToken)","issuedAt":1785751200,"idleExpiresAt":1785751500,"expiresAt":1785752100}"#
  var json = #"{"credentialState":"\#(credentialState)","receipt":{"instanceId":"\#(instanceId)","claimId":"\#(claimId)","deviceId":"\#(deviceId)","keyId":"\#(keyId)","sessionId":"\#(sessionId)","deviceName":"Build Mac","placement":"engineering/macos","deviceAuthorityVersion":1,"expectedPolicyKeyEpoch":1,"enrolledAt":"2026-08-03T10:00:00.000Z","sessionIdleExpiresAt":"2026-08-03T10:05:00.000Z","sessionAbsoluteExpiresAt":"2026-08-03T10:15:00.000Z"}\#(credentialState == "issued" ? ",\(session)" : "")}"#
  switch violation {
  case nil:
    break
  case .duplicateOuter:
    json = json.replacing(#""credentialState":"issued""#, with: #""credentialState":"not-reissued","credentialState":"issued""#)
  case .duplicateReceipt:
    json = json.replacing(#""deviceId":"\#(deviceId)""#, with: #""deviceId":"\#(deviceId)","deviceId":"\#(deviceId)""#)
  case .equivalentReceiptKeys:
    json = json.replacing(
      #""expectedPolicyKeyEpoch":1"#, with: #""expectedPolicyKeyEpoch":1,"expectedPolicy\u212AeyEpoch":1"#)
  case .duplicateSession:
    json = json.replacing(#""sessionToken":"\#(sessionToken)""#, with: #""sessio\u006eToken":"\#(sessionToken)","sessionToken":"\#(sessionToken)""#)
  case .unknownOuter:
    json = json.replacing(#""credentialState":"issued""#, with: #""credentialState":"issued","extra":true"#)
  case .unknownReceipt:
    json = json.replacing(#""instanceId":"\#(instanceId)""#, with: #""instanceId":"\#(instanceId)","extra":true"#)
  case .unknownSession:
    json = json.replacing(#""authorizationScheme":"Bearer""#, with: #""authorizationScheme":"Bearer","extra":true"#)
  case .missingOuter:
    json = json.replacing(#""credentialState":"issued","#, with: "")
  case .missingReceipt:
    json = json.replacing(#""sessionId":"\#(sessionId)","#, with: "")
  case .missingSession:
    json = json.replacing(",\(session)", with: "")
  case .noncanonicalInstanceId:
    json = json.replacing(instanceId, with: instanceId.uppercased())
  case .substitutedClaimId:
    json = json.replacing(claimId, with: "123e4567-e89b-42d3-a456-426614174099")
  case .substitutedDeviceId:
    json = json.replacing(deviceId, with: "123e4567-e89b-42d3-a456-426614174099")
  case .substitutedKeyId:
    json = json.replacing(keyId, with: "123e4567-e89b-42d3-a456-426614174099")
  case .substitutedDeviceName:
    json = json.replacing("Build Mac", with: "Other Mac")
  case .substitutedPlacement:
    json = json.replacing("engineering/macos", with: "finance")
  case .substitutedDeviceAuthorityVersion:
    json = json.replacing(#""deviceAuthorityVersion":1"#, with: #""deviceAuthorityVersion":2"#)
  case .substitutedExpectedPolicyKeyEpoch:
    json = json.replacing(#""expectedPolicyKeyEpoch":1"#, with: #""expectedPolicyKeyEpoch":2"#)
  case .noncanonicalTimestamp:
    json = json.replacing("2026-08-03T10:00:00.000Z", with: "2026-08-03T10:00:00Z")
  case .idleLifetime:
    json = json.replacing("2026-08-03T10:05:00.000Z", with: "2026-08-03T10:05:01.000Z")
  case .absoluteLifetime:
    json = json.replacing("2026-08-03T10:15:00.000Z", with: "2026-08-03T10:15:01.000Z")
  case .wrongSessionScheme:
    json = json.replacing(#""authorizationScheme":"Bearer""#, with: #""authorizationScheme":"Basic""#)
  case .malformedSessionToken:
    json = json.replacing(sessionToken, with: String(repeating: "A", count: 42))
  case .sessionIssuedAt:
    json = json.replacing(#""issuedAt":1785751200"#, with: #""issuedAt":1785751201"#)
  case .sessionIdleExpiresAt:
    json = json.replacing(#""idleExpiresAt":1785751500"#, with: #""idleExpiresAt":1785751501"#)
  case .sessionExpiresAt:
    json = json.replacing(#""expiresAt":1785752100"#, with: #""expiresAt":1785752101"#)
  case .issuedWithoutSession:
    json = json.replacing(",\(session)", with: "")
  case .replayWithSession:
    json = String(decoding: completionResponse(credentialState: "not-reissued"), as: UTF8.self)
      .replacing("}}", with: "},\(session)}")
  }
  return Data(json.utf8)
}

private func requireSendable<T: Sendable>(_: T) {}

private let testPlatformPrefix = try! EnrollmentPlatformPrefixBinding(
  platform: "macos",
  homebrewPrefix: "/opt/homebrew"
)

private actor StubCapabilityBacking: EnrollmentCapabilityBacking {
  // Omits the production claim phase machine, topology validation, transport,
  // and signing. This model test asserts only capability forwarding/redaction.
  private let result: EnrollmentResult
  private(set) var preapprovalCount = 0
  private(set) var completionCount = 0

  init(result: EnrollmentResult) {
    self.result = result
  }

  func provePreapproval() async throws {
    preapprovalCount += 1
  }

  func complete() async throws -> EnrollmentResult {
    completionCount += 1
    return result
  }

  func completionWasSent() async -> Bool { completionCount > 0 }

  func counts() -> [Int] {
    [preapprovalCount, completionCount]
  }
}
