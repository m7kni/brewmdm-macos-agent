import BrewMDMDeviceIdentity
import BrewMDMBuild
import BrewMDMProtocol
import Foundation
import Testing

@testable import BrewMDMEnrollmentTransport

func protocolRoot() -> URL {
  ProcessInfo.processInfo.environment["BREWMDM_PROTOCOL_ROOT"]
    .map { URL(fileURLWithPath: $0) }
    ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .appending(path: ".build/checkouts/brewmdm-protocol")
}

@Suite("enrolment token claim")
struct EnrollmentTokenClaimTests {
  @Test(
    "a status that is not the server's refusal leaves a token claim retryable",
    arguments: [400, 401, 403, 404, 409, 429, 500, 502, 503, 504])
  func gatewayFailureRetriesPreauthorisedClaim(_ status: Int) async throws {
    let transport = TokenClaimTransport(status: status)
    await #expect(throws: EnrollmentTransportError.retryable(.preapproval)) {
      _ = try await begin(transport: transport)
    }
    #expect(await transport.claimCount() == 1)
  }

  @Test("a transport failure on a pre-authorised claim is reported as an enrolment error", arguments: [
    (.transportFailedPostDispatch, .retryable(.preapproval)), (.invalidResponse, .retryable(.preapproval)),
    (.responseTooLarge, .retryable(.preapproval)), (.cancelledPostDispatch, .retryable(.preapproval)),
    (.cancelledPreDispatch, .cancelled), (.invalidRequest, .terminal),
  ] as [(EnrollmentHTTPTransportError, EnrollmentTransportError)])
  func transportFailureIsAnEnrolmentError(
    _ failure: EnrollmentHTTPTransportError, _ expected: EnrollmentTransportError
  ) async throws {
    await #expect(throws: expected) {
      _ = try await begin(transport: TokenClaimTransport(status: 201, firstFailure: failure))
    }
  }

  @Test("only the server's own refusal message ends a pre-authorised claim", arguments: [
    (#"{"messageType":"preauthorized-claim-refused","protocolVersion":2,"reason":"authorization-refused"}"#, .tokenRefused),
    ("<html>blocked by a proxy</html>", .retryable(.preapproval)), ("", .retryable(.preapproval)),
  ] as [(String, EnrollmentTransportError)])
  func onlyTheRefusalMessageRefusesTheToken(_ body: String, _ expected: EnrollmentTransportError) async throws {
    await #expect(throws: expected) {
      _ = try await begin(transport: TokenClaimTransport(status: 403, responseBody: Data(body.utf8)))
    }
  }

  @Test("a malformed answer to a token claim is retryable", arguments: [200, 201], ["", "{}", "<html></html>"])
  func malformedClaimIsRetryable(_ status: Int, _ body: String) async throws {
    await #expect(throws: EnrollmentTransportError.retryable(.preapproval)) {
      _ = try await begin(transport: TokenClaimTransport(status: status, responseBody: Data(body.utf8)))
    }
  }

  // The server accepts the same token proof again, so nil (a lost answer) is safe to repeat too.
  @Test(
    "a token proof with no clear answer is sent again unchanged",
    arguments: [nil, 429, 500, 502, 503, 504] as [Int?])
  func unclearProofIsRepeated(_ status: Int?) async throws {
    let transport = TokenClaimTransport(
      status: 201,
      firstProofAnswer: {
        guard let status else { throw EnrollmentHTTPTransportError.transportFailedPostDispatch }
        return EnrollmentHTTPResponse(statusCode: status, retryAfter: nil, body: Data())
      })
    let pending = try await begin(transport: transport)
    await #expect(throws: EnrollmentTransportError.retryable(.preapproval)) {
      try await pending.provePreapproval()
    }
    try await pending.provePreapproval()
    let sent = await transport.proofBodies
    try #require(sent.count == 2)
    #expect(sent[0] == sent[1])
  }

  @Test("a token proof cancelled while it is sent is sent again unchanged")
  func cancelledProofIsRepeated() async throws {
    let transport = TokenClaimTransport(status: 201, firstProofAnswer: { throw CancellationError() })
    let pending = try await begin(transport: transport)
    await #expect(throws: EnrollmentTransportError.retryable(.preapproval)) {
      try await pending.provePreapproval()
    }
    try await pending.provePreapproval()
    let sent = await transport.proofBodies
    try #require(sent.count == 2)
    #expect(sent[0] == sent[1])
  }

  @Test("managed enrolment goes straight to the claim and proves the device key")
  func managedClaimRequiresDeviceProof() async throws {
    let transport = TokenClaimTransport(status: 201)
    let client = InteractiveDeviceEnrollmentClient(
      origin: try EnrollmentOrigin(#require(URL(string: "https://brewmdm.uk"))),
      signingKey: EnrollmentTestSigningKey(), transport: transport,
      platformPrefixValidator: TopologyOmittingPlatformPrefixValidator(),
      unixSeconds: { 1_785_753_600 }, idempotencyKey: { "managed-operation-0001" }
    )
    let pending = try await client.beginManaged(
      token: Data(repeating: 7, count: DeviceAuthenticationV2Limits.credentialBytes),
      proposedDeviceName: "Lab Mac mini", proposedPlacement: nil
    )
    try await pending.provePreapproval()
    #expect(await transport.claimCount() == 1)
    #expect(await transport.signedProofVerified)
  }

  @Test("a token claim sends the Mac's identity, signs it and sends it again on a retry")
  func claimsCarryTheMacIdentity() async throws {
    let identity = try #require(EnrollmentMacIdentity(
      serialNumber: "SERIAL0001", hardwareUUID: "66666666-6666-4666-8666-66666666666A"))
    let transport = TokenClaimTransport(status: 201)
    for attempt in 1...2 {
      let pending = try await begin(transport: transport, identity: identity)
      try await pending.provePreapproval()
      #expect(await transport.signedProofVerified)
      #expect(await transport.claimCount() == attempt)
      #expect(await transport.claimedIdentity == [
        "hardwareUuid": "66666666-6666-4666-8666-66666666666a", "serialNumber": "SERIAL0001",
      ])
    }
  }

  @Test("a proof without the Mac's identity is accepted only for a claim an earlier agent made")
  func identityMayBeMissingOnlyFromAReplay() async throws {
    let identity = try #require(EnrollmentMacIdentity(
      serialNumber: "SERIAL0001", hardwareUUID: "66666666-6666-4666-8666-666666666666"))
    let replay = TokenClaimTransport(status: 200, ignoresIdentity: true)
    try await begin(transport: replay, identity: identity).provePreapproval()
    #expect(await replay.signedProofVerified)
    let created = TokenClaimTransport(status: 201, ignoresIdentity: true)
    await #expect(throws: EnrollmentTransportError.retryable(.preapproval)) {
      _ = try await begin(transport: created, identity: identity)
    }
  }

  // A server that does not know a later claim revision refuses it, so the bytes are pinned here.
  @Test("a token claim is sent as these exact version 2 bytes", arguments: [false, true])
  func tokenClaimBytes(_ identified: Bool) async throws {
    let identity = identified
      ? EnrollmentMacIdentity(serialNumber: "SERIAL0001", hardwareUUID: "66666666-6666-4666-8666-66666666666A")
      : nil
    let signingKey = EnrollmentTestSigningKey()
    let publicKey = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(try await signingKey.publicKeyX963())
    let transport = TokenClaimTransport(status: 201)
    _ = try await begin(transport: transport, identity: identity, signingKey: signingKey)
    let hardware = identified ? #","hardwareUuid":"66666666-6666-4666-8666-66666666666a""# : ""
    let serial = identified ? #","serialNumber":"SERIAL0001""# : ""
    let expected = [
      #"{"endpointUpdateVariant":"\#(BrewMDMAgentBuild.variant.rawValue)"\#(hardware)"#,
      #","messageType":"preauthorized-claim-initiation""#,
      #","preAuthorization":"BwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwc","proposedDeviceName":"Lab Mac mini""#,
      #","protocolVersion":2,"publicKey":"\#(publicKey)"\#(serial)}"#,
    ].joined()
    #expect(await transport.claimBodies.map { String(decoding: $0, as: UTF8.self) } == [expected])
  }

  @Test("the proof digest matches the protocol vector")
  func proofDigestMatchesTheProtocolVector() throws {
    let url = protocolRoot().appending(path: "vectors/valid/preauthorised-claim-proof-projection-v1.json")
    let root = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    let cases = try #require(root["cases"] as? [[String: Any]])
    #expect(cases.compactMap { $0["id"] as? String }
      == ["without-presenter", "with-presenter", "with-presenter-escaping"])
    for vector in cases {
      let members = try #require(vector["members"] as? [String: String])
      let identity = EnrollmentMacIdentity(
        serialNumber: members["serialNumber"], hardwareUUID: members["hardwareUuid"])
      #expect((identity == nil) == (members["serialNumber"] == nil))
      let coordinates = ["authorizationUseId", "challengeId", "claimId", "deviceId", "keyId"]
      #expect(try EnrollmentApplicationModels.preauthorisedProofDigest(
        coordinates: members.filter { coordinates.contains($0.key) },
        endpointUpdateVariant: #require(members["endpointUpdateVariant"]),
        proposedDeviceName: #require(members["proposedDeviceName"]),
        publicKey: #require(members["publicKey"]),
        macIdentity: identity
      ) == vector["bodyDigest"] as? String)
    }
  }

  @Test("an identity the protocol would refuse is not sent", arguments: [
    (nil, "66666666-6666-4666-8666-666666666666"), ("SERIAL0001", nil), ("SERIAL0001", "not-a-uuid"),
    ("", "66666666-6666-4666-8666-666666666666"), ("SERIAL\u{7F}", "66666666-6666-4666-8666-666666666666"),
    (String(repeating: "S", count: 65), "66666666-6666-4666-8666-666666666666"),
  ] as [(String?, String?)])
  func refusesAnUnusableIdentity(_ serialNumber: String?, _ hardwareUUID: String?) {
    #expect(EnrollmentMacIdentity(serialNumber: serialNumber, hardwareUUID: hardwareUUID) == nil)
  }

  private func begin(
    transport: TokenClaimTransport, identity: EnrollmentMacIdentity? = nil,
    signingKey: EnrollmentTestSigningKey = EnrollmentTestSigningKey()
  ) async throws -> PreauthorisedPendingEnrollmentCapability {
    try await InteractiveDeviceEnrollmentClient(
      origin: try EnrollmentOrigin(#require(URL(string: "https://brewmdm.uk"))),
      signingKey: signingKey, macIdentity: identity, transport: transport,
      platformPrefixValidator: TopologyOmittingPlatformPrefixValidator(),
      unixSeconds: { 1_785_753_600 }, idempotencyKey: { "managed-operation-0001" }
    ).beginManaged(
      token: Data(repeating: 7, count: DeviceAuthenticationV2Limits.credentialBytes),
      proposedDeviceName: "Lab Mac mini", proposedPlacement: nil
    )
  }
}

private actor TokenClaimTransport: EnrollmentHTTPTransport {
  let status: Int
  /// Answers as a server does for a claim made before the identity was sent.
  let ignoresIdentity: Bool
  private(set) var claimedIdentity = [String: String]()
  private var count = 0
  private var claim: EnrollmentTrustedClaim?
  private(set) var signedProofVerified = false
  /// Thrown once, after the server has recorded the first claim.
  private var firstFailure: EnrollmentHTTPTransportError?
  /// Sent in place of the created claim.
  private let responseBody: Data?
  /// Answers the first proof in place of an acceptance.
  private var firstProofAnswer: (@Sendable () throws -> EnrollmentHTTPResponse)?
  private(set) var proofBodies = [Data]()
  private(set) var claimBodies = [Data]()
  init(
    status: Int, ignoresIdentity: Bool = false,
    firstFailure: EnrollmentHTTPTransportError? = nil, responseBody: Data? = nil,
    firstProofAnswer: (@Sendable () throws -> EnrollmentHTTPResponse)? = nil
  ) {
    self.firstProofAnswer = firstProofAnswer
    self.status = status
    self.firstFailure = firstFailure
    self.responseBody = responseBody
    self.ignoresIdentity = ignoresIdentity
  }
  func claimCount() -> Int { count }
  func createClaim(body: Data) async throws -> EnrollmentHTTPResponse {
    claimBodies.append(body)
    let request = try PreauthorisedEnrollmentProtocolV2.decodeTransport(body)
    #expect(request["preAuthorization"] as? String == DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(repeating: 7, count: 32)))
    #expect(request["endpointUpdateVariant"] as? String == BrewMDMAgentBuild.variant.rawValue)
    var created = try PreauthorisedEnrollmentProtocolV2.decodeTransport(vectorMessage("claim-created"))
    var projection = [String: Any]()
    for key in ["authorizationUseId", "claimId", "challengeId", "deviceId", "keyId"] { projection[key] = created[key] }
    for key in ["endpointUpdateVariant", "proposedDeviceName", "publicKey"] { projection[key] = request[key] }
    claimedIdentity = [:]
    for key in ["hardwareUuid", "serialNumber"] { claimedIdentity[key] = request[key] as? String }
    if !ignoresIdentity { for (key, value) in claimedIdentity { projection[key] = value } }
    var bytes = Data("brewmdm.pre-authorisation-proof-projection.v1".utf8)
    bytes.append(0)
    bytes.append(try JSONSerialization.data(withJSONObject: projection, options: [.sortedKeys, .withoutEscapingSlashes]))
    created["bodyDigest"] = digest(bytes)
    claim = try EnrollmentApplicationModels.decodePreauthorisedCreatedClaim(
      created, expectedPublicKey: #require(request["publicKey"] as? String),
      expectedDeviceName: #require(request["proposedDeviceName"] as? String), expectedPlacement: nil,
      macIdentity: ignoresIdentity ? nil : EnrollmentMacIdentity(
        serialNumber: claimedIdentity["serialNumber"], hardwareUUID: claimedIdentity["hardwareUuid"])
    )
    count += 1
    if let failure = firstFailure {
      firstFailure = nil
      throw failure
    }
    return EnrollmentHTTPResponse(statusCode: status, retryAfter: nil,
      body: try responseBody ?? JSONSerialization.data(withJSONObject: created, options: [.sortedKeys, .withoutEscapingSlashes]))
  }
  func provePreapproval(body: Data, claimID: String, claimSecret _: DeviceClaimSecret) async throws -> EnrollmentHTTPResponse {
    let expected = try #require(claim)
    #expect(claimID == expected.claimId)
    let proof = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
    #expect(proof["preAuthorization"] == nil)
    signedProofVerified = try DeviceAuthenticationProtocolV2.verifySignature(
      publicKey: expected.publicKey, signature: #require(proof["signature"] as? String),
      envelope: expected.preapprovalEnvelope
    )
    guard signedProofVerified else { throw EnrollmentHTTPTransportError.invalidRequest }
    proofBodies.append(body)
    if let answer = firstProofAnswer {
      firstProofAnswer = nil
      return try answer()
    }
    return EnrollmentHTTPResponse(statusCode: 204, retryAfter: nil, body: Data())
  }
  func claimChallenge(body _: Data, claimID _: String, claimSecret _: DeviceClaimSecret) async throws -> EnrollmentHTTPResponse {
    throw EnrollmentHTTPTransportError.invalidRequest
  }
  func completeEnrollment(body _: Data, claimID _: String, claimSecret _: DeviceClaimSecret, idempotencyKey _: String) async throws -> EnrollmentHTTPResponse {
    throw EnrollmentHTTPTransportError.invalidRequest
  }
}
