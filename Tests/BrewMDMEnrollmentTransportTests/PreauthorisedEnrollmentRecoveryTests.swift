import BrewMDMDeviceIdentity
import BrewMDMBuild
import BrewMDMProtocol
import CryptoKit
import Foundation
import Synchronization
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

func reservedLiveMessage(proposedDeviceName: String) throws -> Data {
  var response = try #require(
    PreauthorisedEnrollmentProtocolV2.decodeTransport(
      vectorMessage("prepare-created-reserved-live")
    ) as [String: Any]?
  )
  var continuation = try #require(response["continuation"] as? [String: Any])
  var created = try #require(continuation["claimCreated"] as? [String: Any])
  let publicKey = try #require(response["publicKey"] as? String)
  let projection: [String: Any] = [
    "authorizationUseId": try #require(created["authorizationUseId"]),
    "claimId": try #require(created["claimId"]),
    "challengeId": try #require(created["challengeId"]),
    "deviceId": try #require(created["deviceId"]),
    "endpointUpdateVariant": BrewMDMAgentBuild.variant.rawValue,
    "keyId": try #require(created["keyId"]),
    "proposedDeviceName": proposedDeviceName,
    "publicKey": publicKey,
  ]
  var projected = Data("brewmdm.pre-authorisation-proof-projection.v1".utf8)
  projected.append(0)
  projected.append(try JSONSerialization.data(
    withJSONObject: projection,
    options: [.sortedKeys, .withoutEscapingSlashes]
  ))
  created["bodyDigest"] = digest(projected)
  continuation["claimCreated"] = created
  response["continuation"] = continuation
  return try JSONSerialization.data(
    withJSONObject: response,
    options: [.sortedKeys, .withoutEscapingSlashes]
  )
}

@Suite("durable preauthorised recovery")
struct PreauthorisedEnrollmentRecoveryTests {
  @Test("a bound-active first response initiates its single reserved claim", arguments: [200, 201])
  func boundActiveInitiatesClaim(_ status: Int) async throws {
    let transport = BoundActiveTransport(status: status)
    let client = PreauthorisedDeviceEnrollmentClient(
      signingKey: EnrollmentTestSigningKey(), authorizer: VectorPreauthorisedAuthorizer(),
      transport: transport, platformPrefixValidator: TopologyOmittingPlatformPrefixValidator(),
      unixSeconds: { 1_785_753_600 }, idempotencyKey: { "bound-active-operation" },
      transitionRecorder: CapturedTransitionRecorder()
    )
    let pending = try await client.begin(
      instanceId: "00112233-4455-6677-8899-aabbccddeeff",
      authorizationId: "11223344-5566-7788-99aa-bbccddeeff00",
      proposedDeviceName: "Lab Mac mini", proposedPlacement: nil,
      capability: Data(repeating: 7, count: 32)
    )
    #expect(pending.description == "PreauthorisedPendingEnrollmentCapability(<redacted>)")
    #expect(await transport.claimCount() == 1)
  }

  @Test("a gateway failure on preparation is retryable", arguments: [502, 504])
  func gatewayFailureRetriesPreparation(_ status: Int) async throws {
    let transport = BoundActiveTransport(status: 201, prepareStatus: status)
    await #expect(throws: EnrollmentTransportError.retryable(.preapproval)) {
      _ = try await beginBoundActive(transport)
    }
    #expect(await transport.prepareCount == 1)
    #expect(await transport.claimCount() == 0)
  }

  @Test("a gateway failure on a pre-authorised claim is retryable", arguments: [502, 504])
  func gatewayFailureRetriesPreauthorisedClaim(_ status: Int) async throws {
    let transport = BoundActiveTransport(status: status)
    await #expect(throws: EnrollmentTransportError.retryable(.preapproval)) {
      _ = try await beginBoundActive(transport)
    }
    #expect(await transport.claimCount() == 1)
  }

  @Test("a gateway failure on a pre-authorised proof replays the exact proof", arguments: [502, 504])
  func gatewayFailureReplaysPreauthorisedProof(_ status: Int) async throws {
    let signingKey = EnrollmentTestSigningKey()
    let transport = BoundActiveTransport(
      status: 201, firstProofStatus: status, preparedKey: try await signingKey.publicKeyX963()
    )
    let pending = try await beginBoundActive(transport, signingKey: signingKey)

    await #expect(throws: EnrollmentTransportError.retryable(.preapproval)) {
      try await pending.provePreapproval()
    }
    try #require(await transport.proofBodies.count == 1, "the first proof must reach the server")
    try await pending.provePreapproval()

    let proofs = await transport.proofBodies
    try #require(proofs.count == 2)
    #expect(proofs[0] == proofs[1])
  }

  @Test("a prepared claim for another key ends without sending a proof")
  func mismatchedPreparedKeyEndsClaim() async throws {
    let transport = BoundActiveTransport(status: 201)
    let pending = try await beginBoundActive(transport)

    for _ in 0..<2 {
      await #expect(throws: EnrollmentTransportError.terminal) {
        try await pending.provePreapproval()
      }
    }
    #expect(await transport.proofBodies.isEmpty)
  }

  private func beginBoundActive(
    _ transport: BoundActiveTransport, signingKey: EnrollmentTestSigningKey = EnrollmentTestSigningKey()
  ) async throws -> PreauthorisedPendingEnrollmentCapability {
    let client = PreauthorisedDeviceEnrollmentClient(
      signingKey: signingKey, authorizer: VectorPreauthorisedAuthorizer(),
      transport: transport, platformPrefixValidator: TopologyOmittingPlatformPrefixValidator(),
      unixSeconds: { 1_785_753_600 }, idempotencyKey: { "bound-active-operation" },
      transitionRecorder: CapturedTransitionRecorder()
    )
    return try await client.begin(
      instanceId: "00112233-4455-6677-8899-aabbccddeeff",
      authorizationId: "11223344-5566-7788-99aa-bbccddeeff00",
      proposedDeviceName: "Lab Mac mini", proposedPlacement: nil,
      capability: Data(repeating: 7, count: 32)
    )
  }

  @Test("managed enrolment goes straight to the claim and proves the device key")
  func managedClaimRequiresDeviceProof() async throws {
    let transport = BoundActiveTransport(status: 201)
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
    #expect(await transport.prepareCount == 0)
  }

  @Test("both token claims send the Mac's identity, sign it and send it again on a retry", arguments: [true, false])
  func claimsCarryTheMacIdentity(managed: Bool) async throws {
    let identity = try #require(EnrollmentMacIdentity(
      serialNumber: "SERIAL0001", hardwareUUID: "66666666-6666-4666-8666-66666666666A"))
    let transport = BoundActiveTransport(status: 201)
    for attempt in 1...2 {
      let pending = try await begin(managed: managed, transport: transport, identity: identity)
      if managed {
        try await pending.provePreapproval()
        #expect(await transport.signedProofVerified)
      }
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
    let replay = BoundActiveTransport(status: 200, ignoresIdentity: true)
    try await begin(managed: true, transport: replay, identity: identity).provePreapproval()
    #expect(await replay.signedProofVerified)
    let created = BoundActiveTransport(status: 201, ignoresIdentity: true)
    await #expect(throws: EnrollmentTransportError.terminal) {
      _ = try await begin(managed: true, transport: created, identity: identity)
    }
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
    managed: Bool, transport: BoundActiveTransport, identity: EnrollmentMacIdentity
  ) async throws -> PreauthorisedPendingEnrollmentCapability {
    if managed {
      return try await InteractiveDeviceEnrollmentClient(
        origin: try EnrollmentOrigin(#require(URL(string: "https://brewmdm.uk"))),
        signingKey: EnrollmentTestSigningKey(), macIdentity: identity, transport: transport,
        platformPrefixValidator: TopologyOmittingPlatformPrefixValidator(),
        unixSeconds: { 1_785_753_600 }, idempotencyKey: { "managed-operation-0001" }
      ).beginManaged(
        token: Data(repeating: 7, count: DeviceAuthenticationV2Limits.credentialBytes),
        proposedDeviceName: "Lab Mac mini", proposedPlacement: nil
      )
    }
    return try await PreauthorisedDeviceEnrollmentClient(
      signingKey: EnrollmentTestSigningKey(), macIdentity: identity,
      authorizer: VectorPreauthorisedAuthorizer(), transport: transport,
      platformPrefixValidator: TopologyOmittingPlatformPrefixValidator(),
      unixSeconds: { 1_785_753_600 }, idempotencyKey: { "bound-active-operation" },
      transitionRecorder: CapturedTransitionRecorder()
    ).begin(
      instanceId: "00112233-4455-6677-8899-aabbccddeeff",
      authorizationId: "11223344-5566-7788-99aa-bbccddeeff00",
      proposedDeviceName: "Lab Mac mini", proposedPlacement: nil,
      capability: Data(repeating: 7, count: 32)
    )
  }

  @Test("restart replays durable completion without preparing another claim")
  func restartReplaysDurableCompletion() async throws {
    let signingKey = EnrollmentTestSigningKey()
    let records = CapturedTransitionRecorder()
    let attempts = Mutex([(Data, String)]())
    let transport = EnrollmentTestTransport(
      createClaim: { _ in throw EnrollmentHTTPTransportError.invalidRequest },
      provePreapproval: unexpectedClaimAction,
      claimChallenge: { body, _, _ in
        EnrollmentHTTPResponse(statusCode: 200, retryAfter: nil,
          body: try challengeResponse(bodyDigest: digest(body)))
      },
      completeEnrollment: { body, _, _, key in
        attempts.valuesAppend(body, key)
        throw EnrollmentHTTPTransportError.cancelledPostDispatch
      }
    )
    let claim = EnrollmentTrustedClaim(
      claimId: testClaimId, instanceId: testInstanceId,
      claimSecret: try DeviceClaimSecret(bytes: Data(0..<32)),
      deviceId: testDeviceId, keyId: testKeyId,
      publicKey: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
        try await signingKey.publicKeyX963()),
      deviceName: "Build Mac", placement: "engineering/macos", expiresAt: 1_785_751_800,
      preapprovalEnvelope: nil, approvalProvenance: .organisationalAuthorisation,
      authorizationId: "11223344-5566-7788-99aa-bbccddeeff00"
    )
    let state = EnrollmentCapabilityState(
      claim: claim, proofBuilder: DeviceIdentityProofBuilder(signingKey: signingKey),
      transport: transport, platformPrefixValidator: TopologyOmittingPlatformPrefixValidator(),
      unixSeconds: { 1_785_751_200 }, idempotencyKey: { "original-operation-0001" },
      preapproved: true, transitionRecorder: records
    )
    await #expect(throws: EnrollmentTransportError.retryable(.completion)) {
      _ = try await state.complete()
    }
    let record = try #require(records.latest())
    #expect(record.phase == .completionMayHaveDispatched)
    let client = PreauthorisedDeviceEnrollmentClient(
      signingKey: signingKey, authorizer: VectorPreauthorisedAuthorizer(),
      transport: transport, platformPrefixValidator: TopologyOmittingPlatformPrefixValidator(),
      unixSeconds: { 1_785_751_200 }, idempotencyKey: { "MUST-NOT-REGENERATE" },
      transitionRecorder: records
    )
    let pending = try await client.begin(
      instanceId: testInstanceId, authorizationId: "11223344-5566-7788-99aa-bbccddeeff00",
      proposedDeviceName: "Build Mac", proposedPlacement: "engineering/macos",
      capability: nil, resuming: record
    )
    await #expect(throws: EnrollmentTransportError.retryable(.completion)) {
      _ = try await pending.complete()
    }
    let captured = attempts.withLock { $0 }
    #expect(captured.count == 2)
    #expect(captured.first?.0 == captured.last?.0)
    #expect(captured.first?.1 == captured.last?.1)

    let object = try #require(JSONSerialization.jsonObject(with: record.canonicalPayload) as? [String: Any])
    for mutation in ["authorizationId", "expiresAt", "requestBody", "unexpected", "phase"] {
      var changed = object
      switch mutation {
      case "authorizationId": changed[mutation] = testClaimId
      case "expiresAt": changed[mutation] = 1
      case "requestBody": changed[mutation] = Data("{}".utf8).base64EncodedString()
      case "unexpected": changed[mutation] = true
      default: break
      }
      let corrupted = try PreauthorisedEnrollmentTransitionRecord(
        phase: mutation == "phase" ? .approved : record.phase,
        canonicalPayload: JSONSerialization.data(withJSONObject: changed, options: [.sortedKeys, .withoutEscapingSlashes])
      )
      await #expect(throws: EnrollmentTransportError.terminal) {
        _ = try await client.begin(
          instanceId: testInstanceId, authorizationId: "11223344-5566-7788-99aa-bbccddeeff00",
          proposedDeviceName: "Build Mac", proposedPlacement: "engineering/macos",
          capability: nil, resuming: corrupted
        )
      }
    }
    #expect(attempts.withLock { $0.count } == 2)
  }

}

private actor BoundActiveTransport: EnrollmentHTTPTransport {
  let status: Int
  /// Answers as a server does for a claim made before the identity was sent.
  let ignoresIdentity: Bool
  private(set) var claimedIdentity = [String: String]()
  private var count = 0
  private var claim: EnrollmentTrustedClaim?
  private(set) var signedProofVerified = false
  private(set) var prepareCount = 0
  private(set) var proofBodies = [Data]()
  private let prepareStatus: Int
  private let firstProofStatus: Int
  private let preparedKey: Data?
  /// The prepare vector names a fixed public key. Give `preparedKey` when the device must prove its own key.
  init(
    status: Int, prepareStatus: Int = 201, firstProofStatus: Int = 204, preparedKey: Data? = nil,
    ignoresIdentity: Bool = false
  ) {
    self.status = status
    self.prepareStatus = prepareStatus
    self.firstProofStatus = firstProofStatus
    self.preparedKey = preparedKey
    self.ignoresIdentity = ignoresIdentity
  }
  func claimCount() -> Int { count }
  func preparePreauthorisedEnrollment(body _: Data, reconcile _: Bool) async throws -> EnrollmentHTTPResponse {
    prepareCount += 1
    var body = try vectorMessage("prepare-created-bound-active")
    if let preparedKey {
      var prepared = try PreauthorisedEnrollmentProtocolV2.decodeTransport(body)
      prepared["publicKey"] = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(preparedKey)
      prepared["keyFingerprint"] = digest(preparedKey)
      body = try JSONSerialization.data(withJSONObject: prepared, options: [.sortedKeys, .withoutEscapingSlashes])
    }
    return EnrollmentHTTPResponse(statusCode: prepareStatus, retryAfter: nil, body: body)
  }
  func createClaim(body: Data) async throws -> EnrollmentHTTPResponse {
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
    return EnrollmentHTTPResponse(statusCode: status, retryAfter: nil,
      body: try JSONSerialization.data(withJSONObject: created, options: [.sortedKeys, .withoutEscapingSlashes]))
  }
  func provePreapproval(body: Data, claimID: String, claimSecret _: DeviceClaimSecret) async throws -> EnrollmentHTTPResponse {
    let expected = try #require(claim)
    #expect(claimID == expected.claimId)
    let proof = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
    #expect(proof["preAuthorization"] == nil)
    signedProofVerified = try DeviceAuthenticationProtocolV2.verifySignature(
      publicKey: expected.publicKey, signature: #require(proof["signature"] as? String),
      envelope: #require(expected.preapprovalEnvelope)
    )
    guard signedProofVerified else { throw EnrollmentHTTPTransportError.invalidRequest }
    proofBodies.append(body)
    return EnrollmentHTTPResponse(
      statusCode: proofBodies.count == 1 ? firstProofStatus : 204, retryAfter: nil, body: Data()
    )
  }
  func claimChallenge(body _: Data, claimID _: String, claimSecret _: DeviceClaimSecret) async throws -> EnrollmentHTTPResponse {
    throw EnrollmentHTTPTransportError.invalidRequest
  }
  func completeEnrollment(body _: Data, claimID _: String, claimSecret _: DeviceClaimSecret, idempotencyKey _: String) async throws -> EnrollmentHTTPResponse {
    throw EnrollmentHTTPTransportError.invalidRequest
  }
}

private final class CapturedTransitionRecorder: PreauthorisedEnrollmentTransitionRecording, Sendable {
  private let record = Mutex<PreauthorisedEnrollmentTransitionRecord?>(nil)
  func commit(_ value: PreauthorisedEnrollmentTransitionRecord) throws {
    record.withLock { $0 = value }
  }
  func latest() -> PreauthorisedEnrollmentTransitionRecord? { record.withLock { $0 } }
}

private extension Mutex where Value == [(Data, String)] {
  func valuesAppend(_ body: Data, _ key: String) { withLock { $0.append((body, key)) } }
}
