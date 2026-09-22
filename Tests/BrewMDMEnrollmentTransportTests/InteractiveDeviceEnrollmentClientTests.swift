import BrewMDMBuild
import BrewMDMDeviceIdentity
import BrewMDMProtocol
import CryptoKit
import Foundation
import Synchronization
import Testing

@testable import BrewMDMEnrollmentTransport

@Suite("Interactive device enrollment client")
struct InteractiveDeviceEnrollmentClientTests {
  @Test("one cycle binds exact initiation preapproval challenge completion and receipt bytes")
  func completesOneExactlyBoundCycle() async throws {
    let signingKey = EnrollmentTestSigningKey()
    let publicKey = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
      try await signingKey.publicKeyX963()
    )
    let initiation = Data(
      #"{"endpointUpdateVariant":"\#(BrewMDMAgentBuild.variant.rawValue)","messageType":"interactive-claim-initiation","proposedDeviceName":"Build Mac","proposedPlacement":"engineering/macos","protocolVersion":2,"publicKey":"\#(publicKey)"}"#
        .utf8
    )
    let claimSecretBytes = Data(0..<32)
    let created = try createdResponse(
      bodyDigest: digest(initiation),
      claimSecret: claimSecretBytes
    )
    let challengeBody = canonicalMacOSProposal
    let completionChallenge = try challengeResponse(bodyDigest: digest(challengeBody))
    let transport = EnrollmentTestTransport(
      createClaim: { body in
        #expect(body == initiation)
        return EnrollmentHTTPResponse(statusCode: 201, retryAfter: nil, body: created)
      },
      provePreapproval: { body, claimID, claimSecret in
        #expect(claimID == testClaimId)
        #expect(claimSecret.withUnsafeBytes { Data($0) } == claimSecretBytes)
        try assertProof(
          body,
          publicKey: publicKey,
          expectedEnvelope: preapprovalEnvelope(bodyDigest: digest(initiation))
        )
        return EnrollmentHTTPResponse(statusCode: 204, retryAfter: nil, body: Data())
      },
      claimChallenge: { body, claimID, claimSecret in
        #expect(body == challengeBody)
        #expect(claimID == testClaimId)
        #expect(claimSecret.withUnsafeBytes { Data($0) } == claimSecretBytes)
        return EnrollmentHTTPResponse(
          statusCode: 200,
          retryAfter: nil,
          body: completionChallenge
        )
      },
      completeEnrollment: { body, claimID, claimSecret, idempotencyKey in
        #expect(claimID == testClaimId)
        #expect(claimSecret.withUnsafeBytes { Data($0) } == claimSecretBytes)
        #expect(idempotencyKey == "enrollment-operation-0001")
        try assertCommitmentProof(
          body,
          publicKey: publicKey,
          expectedEnvelope: completionEnvelope(bodyDigest: digest(challengeBody))
        )
        return EnrollmentHTTPResponse(
          statusCode: 200,
          retryAfter: nil,
          body: completionResponse(credentialState: "issued")
        )
      }
    )
    let idempotencyCount = Mutex(0)
    let client = InteractiveDeviceEnrollmentClient(
      origin: try EnrollmentOrigin(#require(URL(string: "https://brewmdm.uk"))),
      signingKey: signingKey,
      transport: transport,
      platformPrefixValidator: TopologyOmittingPlatformPrefixValidator(),
      unixSeconds: { 1_785_751_200 },
      idempotencyKey: {
        idempotencyCount.withLock { $0 += 1 }
        return "enrollment-operation-0001"
      }
    )

    let pending = try await client.begin(
      proposedDeviceName: "Build Mac",
      proposedPlacement: "engineering/macos"
    )
    let verificationURI = try #require(
      URL(string: "https://brewmdm.uk/activate-device?code=01HJKMNP")
    )
    #expect(
      pending.presentation
        == EnrollmentPresentation(
          verificationURI: verificationURI,
          locatorCode: "01HJKMNP",
          expiresAt: 1_785_751_800
        ))

    try await pending.provePreapproval()
    let result = try await pending.complete()

    #expect(
      result.receipt
        == EnrollmentReceipt(
          instanceId: testInstanceId,
          deviceId: testDeviceId,
          keyId: testKeyId,
          deviceName: "Build Mac",
          placement: "engineering/macos",
          deviceAuthorityVersion: 1,
          expectedPolicyKeyEpoch: 1,
          enrolledAt: "2026-08-03T10:00:00.000Z"
        ))
    #expect(result.platformPrefix == macOSPlatformPrefix)
    #expect(await transport.requestCounts() == [1, 1, 1, 1])
    #expect(idempotencyCount.withLock { $0 } == 1)
  }

  @Test(
    "canonical proposal digest and exact signed pair gate commitment signing",
    arguments: [
      (digest(Data("{}".utf8)), "macos", "/opt/homebrew"),
      (digest(canonicalMacOSProposal), "linux", "/home/linuxbrew/.linuxbrew"),
    ]
  )
  func refusesMismatchedCommitmentAuthority(
    bodyDigest: String,
    platform: String,
    homebrewPrefix: String
  ) async throws {
    let transport = EnrollmentTestTransport(
      createClaim: { body in
        EnrollmentHTTPResponse(
          statusCode: 201,
          retryAfter: nil,
          body: try createdResponse(bodyDigest: digest(body), claimSecret: Data(0..<32))
        )
      },
      provePreapproval: { _, _, _ in
        EnrollmentHTTPResponse(statusCode: 204, retryAfter: nil, body: Data())
      },
      claimChallenge: { body, _, _ in
        #expect(body == canonicalMacOSProposal)
        return EnrollmentHTTPResponse(
          statusCode: 200,
          retryAfter: nil,
          body: try challengeResponse(
            bodyDigest: bodyDigest,
            platform: platform,
            homebrewPrefix: homebrewPrefix
          )
        )
      },
      completeEnrollment: unexpectedCompletion
    )
    let pending = try await makePending(transport: transport)
    try await pending.provePreapproval()

    await #expect(throws: EnrollmentTransportError.terminal) {
      _ = try await pending.complete()
    }

    #expect(await transport.requestCounts() == [1, 1, 1, 0])
  }

  @Test("preapproval retries only definitive non-mutating outcomes")
  func retriesDefinitivePreapprovalOutcome() async throws {
    let attempt = Mutex(0)
    let transport = EnrollmentTestTransport(
      createClaim: { body in
        EnrollmentHTTPResponse(
          statusCode: 201,
          retryAfter: nil,
          body: try createdResponse(bodyDigest: digest(body), claimSecret: Data(0..<32))
        )
      },
      provePreapproval: { _, _, _ in
        let current = attempt.withLock { value in
          value += 1
          return value
        }
        return EnrollmentHTTPResponse(
          statusCode: current == 1 ? 503 : 204,
          retryAfter: current == 1 ? "30" : nil,
          body: Data()
        )
      },
      claimChallenge: unexpectedClaimAction,
      completeEnrollment: unexpectedCompletion
    )
    let pending = try await makePending(transport: transport)

    await #expect(throws: EnrollmentTransportError.retryable(.preapproval)) {
      try await pending.provePreapproval()
    }
    try await pending.provePreapproval()

    #expect(await transport.requestCounts() == [1, 2, 0, 0])
  }

  @Test("post-dispatch preapproval ambiguity is outcome-unknown but may progress after approval")
  func preservesCapabilityAfterAmbiguousPreapproval() async throws {
    let transport = EnrollmentTestTransport(
      createClaim: { body in
        EnrollmentHTTPResponse(
          statusCode: 201,
          retryAfter: nil,
          body: try createdResponse(bodyDigest: digest(body), claimSecret: Data(0..<32))
        )
      },
      provePreapproval: { _, _, _ in
        throw EnrollmentHTTPTransportError.cancelledPostDispatch
      },
      claimChallenge: { body, _, _ in
        EnrollmentHTTPResponse(
          statusCode: 200,
          retryAfter: nil,
          body: try challengeResponse(bodyDigest: digest(body))
        )
      },
      completeEnrollment: { _, _, _, _ in
        EnrollmentHTTPResponse(
          statusCode: 200,
          retryAfter: nil,
          body: completionResponse(credentialState: "issued")
        )
      }
    )
    let pending = try await makePending(transport: transport)

    await #expect(throws: EnrollmentTransportError.preapprovalOutcomeUnknown) {
      try await pending.provePreapproval()
    }
    let result = try await pending.complete()

    #expect(result.receipt.deviceId == testDeviceId)
    #expect(await transport.requestCounts() == [1, 1, 1, 1])
  }

  @Test("credentialed pending-approval replies retry the same unexpired claim")
  func retriesPendingApprovalWithoutRotatingClaim() async throws {
    let challengeAttempts = Mutex(0)
    let transport = EnrollmentTestTransport(
      createClaim: { body in
        EnrollmentHTTPResponse(
          statusCode: 201,
          retryAfter: nil,
          body: try createdResponse(bodyDigest: digest(body), claimSecret: Data(0..<32))
        )
      },
      provePreapproval: { _, _, _ in
        EnrollmentHTTPResponse(statusCode: 204, retryAfter: nil, body: Data())
      },
      claimChallenge: { body, _, _ in
        let attempt = challengeAttempts.withLock { value in
          value += 1
          return value
        }
        if attempt == 1 {
          return EnrollmentHTTPResponse(statusCode: 401, retryAfter: nil, body: Data())
        }
        return EnrollmentHTTPResponse(
          statusCode: 200,
          retryAfter: nil,
          body: try challengeResponse(bodyDigest: digest(body))
        )
      },
      completeEnrollment: { _, _, _, _ in
        EnrollmentHTTPResponse(
          statusCode: 200,
          retryAfter: nil,
          body: completionResponse(credentialState: "issued")
        )
      }
    )
    let pending = try await makePending(transport: transport)
    try await pending.provePreapproval()

    await #expect(throws: EnrollmentTransportError.retryable(.completion)) {
      _ = try await pending.complete()
    }
    let result = try await pending.complete()

    #expect(result.receipt.deviceId == testDeviceId)
    #expect(await transport.requestCounts() == [1, 1, 2, 1])
  }

  @Test("credentialed pending-approval replies become terminal at claim expiry")
  func expiresPendingApprovalCapability() async throws {
    let now = Mutex<UInt64>(1_785_751_200)
    let transport = EnrollmentTestTransport(
      createClaim: { body in
        EnrollmentHTTPResponse(
          statusCode: 201,
          retryAfter: nil,
          body: try createdResponse(bodyDigest: digest(body), claimSecret: Data(0..<32))
        )
      },
      provePreapproval: { _, _, _ in
        EnrollmentHTTPResponse(statusCode: 204, retryAfter: nil, body: Data())
      },
      claimChallenge: { _, _, _ in
        EnrollmentHTTPResponse(statusCode: 401, retryAfter: nil, body: Data())
      },
      completeEnrollment: unexpectedCompletion
    )
    let pending = try await makePending(
      transport: transport,
      unixSeconds: { now.withLock { $0 } }
    )
    try await pending.provePreapproval()
    now.withLock { $0 = 1_785_751_800 }

    await #expect(throws: EnrollmentTransportError.terminal) {
      _ = try await pending.complete()
    }
    await #expect(throws: EnrollmentTransportError.terminal) {
      _ = try await pending.complete()
    }
    #expect(await transport.requestCounts() == [1, 1, 1, 0])
  }

  @Test("completion ambiguity replays the exact proof bytes and idempotency key")
  func replaysExactCompletionOperation() async throws {
    let attempts = Mutex([(Data, String)]())
    let transport = EnrollmentTestTransport(
      createClaim: { body in
        EnrollmentHTTPResponse(
          statusCode: 201,
          retryAfter: nil,
          body: try createdResponse(bodyDigest: digest(body), claimSecret: Data(0..<32))
        )
      },
      provePreapproval: { _, _, _ in
        EnrollmentHTTPResponse(statusCode: 204, retryAfter: nil, body: Data())
      },
      claimChallenge: { body, _, _ in
        EnrollmentHTTPResponse(
          statusCode: 200,
          retryAfter: nil,
          body: try challengeResponse(bodyDigest: digest(body))
        )
      },
      completeEnrollment: { body, _, _, key in
        let count = attempts.withLock { values in
          values.append((body, key))
          return values.count
        }
        if count == 1 {
          throw EnrollmentHTTPTransportError.cancelledPostDispatch
        }
        return EnrollmentHTTPResponse(
          statusCode: 200,
          retryAfter: nil,
          body: completionResponse(credentialState: "not-reissued")
        )
      }
    )
    let idempotencyCount = Mutex(0)
    let pending = try await makePending(
      transport: transport,
      idempotencyKey: {
        idempotencyCount.withLock { $0 += 1 }
        return "enrollment-operation-0001"
      }
    )
    try await pending.provePreapproval()

    await #expect(throws: EnrollmentTransportError.retryable(.completion)) {
      _ = try await pending.complete()
    }
    let result = try await pending.complete()

    let captured = attempts.withLock { $0 }
    #expect(captured.count == 2)
    #expect(captured[0].0 == captured[1].0)
    #expect(captured[0].1 == captured[1].1)
    #expect(result.receipt.deviceId == testDeviceId)
    #expect(await transport.requestCounts() == [1, 1, 1, 2])
    #expect(idempotencyCount.withLock { $0 } == 1)
  }

  @Test("closed active-name refusal stays retryable and replays the exact completion")
  func retriesClosedActiveNameRefusal() async throws {
    let attempts = Mutex([(Data, String)]())
    let transport = EnrollmentTestTransport(
      createClaim: { body in
        EnrollmentHTTPResponse(
          statusCode: 201,
          retryAfter: nil,
          body: try createdResponse(bodyDigest: digest(body), claimSecret: Data(0..<32))
        )
      },
      provePreapproval: { _, _, _ in
        EnrollmentHTTPResponse(statusCode: 204, retryAfter: nil, body: Data())
      },
      claimChallenge: { body, _, _ in
        EnrollmentHTTPResponse(
          statusCode: 200,
          retryAfter: nil,
          body: try challengeResponse(bodyDigest: digest(body))
        )
      },
      completeEnrollment: { body, _, _, key in
        let count = attempts.withLock { values in
          values.append((body, key))
          return values.count
        }
        if count == 1 {
          return EnrollmentHTTPResponse(
            statusCode: 409,
            retryAfter: nil,
            body: Data(
              #"{"error":"enrollment-blocked","reason":"active-name-conflict","cause":"closed","retryable":true,"requestId":"11111111-1111-4111-8111-111111111111"}"#.utf8
            )
          )
        }
        return EnrollmentHTTPResponse(
          statusCode: 200,
          retryAfter: nil,
          body: completionResponse(credentialState: "issued")
        )
      }
    )
    let pending = try await makePending(
      transport: transport,
      idempotencyKey: { "enrollment-operation-0001" }
    )
    try await pending.provePreapproval()

    await #expect(throws: EnrollmentTransportError.blocked(.activeNameConflict)) {
      _ = try await pending.complete()
    }
    _ = try await pending.complete()

    let captured = attempts.withLock { $0 }
    #expect(captured.count == 2)
    #expect(captured[0].0 == captured[1].0)
    #expect(captured[0].1 == captured[1].1)
  }

  @Test("an unrecognized conflict body remains terminal")
  func rejectsUnrecognizedCompletionConflict() async throws {
    let transport = EnrollmentTestTransport(
      createClaim: { body in
        EnrollmentHTTPResponse(
          statusCode: 201,
          retryAfter: nil,
          body: try createdResponse(bodyDigest: digest(body), claimSecret: Data(0..<32))
        )
      },
      provePreapproval: { _, _, _ in
        EnrollmentHTTPResponse(statusCode: 204, retryAfter: nil, body: Data())
      },
      claimChallenge: { body, _, _ in
        EnrollmentHTTPResponse(
          statusCode: 200,
          retryAfter: nil,
          body: try challengeResponse(bodyDigest: digest(body))
        )
      },
      completeEnrollment: { _, _, _, _ in
        EnrollmentHTTPResponse(
          statusCode: 409,
          retryAfter: nil,
          body: Data(#"{"error":"enrollment-blocked","reason":"unknown","retryable":true}"#.utf8)
        )
      }
    )
    let pending = try await makePending(transport: transport)
    try await pending.provePreapproval()

    await #expect(throws: EnrollmentTransportError.terminal) {
      _ = try await pending.complete()
    }
  }

  @Test("Sendable capability copies permit only one in-flight action")
  func linearizesConcurrentCapabilityActions() async throws {
    let started = Mutex(false)
    let released = Mutex(false)
    let transport = EnrollmentTestTransport(
      createClaim: { body in
        EnrollmentHTTPResponse(
          statusCode: 201,
          retryAfter: nil,
          body: try createdResponse(bodyDigest: digest(body), claimSecret: Data(0..<32))
        )
      },
      provePreapproval: { _, _, _ in
        started.withLock { $0 = true }
        while !released.withLock({ $0 }) { await Task.yield() }
        return EnrollmentHTTPResponse(statusCode: 204, retryAfter: nil, body: Data())
      },
      claimChallenge: unexpectedClaimAction,
      completeEnrollment: unexpectedCompletion
    )
    let pending = try await makePending(transport: transport)
    let first = Task { try await pending.provePreapproval() }
    while !started.withLock({ $0 }) { await Task.yield() }

    await #expect(throws: EnrollmentTransportError.concurrentAction) {
      try await pending.provePreapproval()
    }
    released.withLock { $0 = true }
    try await first.value

    #expect(await transport.requestCounts() == [1, 1, 0, 0])
  }

  @Test("begin distinguishes pre-dispatch cancellation from retryable post-dispatch ambiguity")
  func classifiesBeginCancellationAndAmbiguity() async throws {
    let retryableStatus = EnrollmentTestTransport(
      createClaim: { _ in
        EnrollmentHTTPResponse(statusCode: 503, retryAfter: "30", body: Data())
      },
      provePreapproval: unexpectedClaimAction,
      claimChallenge: unexpectedClaimAction,
      completeEnrollment: unexpectedCompletion
    )
    await expectBeginFailure(
      transport: retryableStatus,
      error: .retryable(.preapproval)
    )

    let cancelledBeforeDispatch = EnrollmentTestTransport(
      createClaim: { _ in throw EnrollmentHTTPTransportError.cancelledPreDispatch },
      provePreapproval: unexpectedClaimAction,
      claimChallenge: unexpectedClaimAction,
      completeEnrollment: unexpectedCompletion
    )
    await expectBeginFailure(transport: cancelledBeforeDispatch, error: .cancelled)

    let ambiguousAfterDispatch = EnrollmentTestTransport(
      createClaim: { _ in throw EnrollmentHTTPTransportError.cancelledPostDispatch },
      provePreapproval: unexpectedClaimAction,
      claimChallenge: unexpectedClaimAction,
      completeEnrollment: unexpectedCompletion
    )
    await expectBeginFailure(
      transport: ambiguousAfterDispatch,
      error: .retryable(.preapproval)
    )

    #expect(await retryableStatus.requestCounts() == [1, 0, 0, 0])
    #expect(await cancelledBeforeDispatch.requestCounts() == [1, 0, 0, 0])
    #expect(await ambiguousAfterDispatch.requestCounts() == [1, 0, 0, 0])
  }
}

actor EnrollmentTestTransport: EnrollmentHTTPTransport {
  // This transport double omits production HTTPS origin, redirect, header,
  // byte-limit, and dispatch-state enforcement. Tests using it assert only
  // client protocol behavior and never claim those omitted rules.
  typealias CreateClaim = @Sendable (Data) async throws -> EnrollmentHTTPResponse
  typealias ClaimAction =
    @Sendable (
      Data, String, DeviceClaimSecret
    ) async throws -> EnrollmentHTTPResponse
  typealias Completion =
    @Sendable (
      Data, String, DeviceClaimSecret, String
    ) async throws -> EnrollmentHTTPResponse

  private let createClaimHandler: CreateClaim
  private let provePreapprovalHandler: ClaimAction
  private let claimChallengeHandler: ClaimAction
  private let completeEnrollmentHandler: Completion
  private var counts = [0, 0, 0, 0]

  init(
    createClaim: @escaping CreateClaim,
    provePreapproval: @escaping ClaimAction,
    claimChallenge: @escaping ClaimAction,
    completeEnrollment: @escaping Completion
  ) {
    createClaimHandler = createClaim
    provePreapprovalHandler = provePreapproval
    claimChallengeHandler = claimChallenge
    completeEnrollmentHandler = completeEnrollment
  }

  func createClaim(body: Data) async throws -> EnrollmentHTTPResponse {
    counts[0] += 1
    return try await createClaimHandler(body)
  }

  func provePreapproval(
    body: Data,
    claimID: String,
    claimSecret: DeviceClaimSecret
  ) async throws -> EnrollmentHTTPResponse {
    counts[1] += 1
    return try await provePreapprovalHandler(body, claimID, claimSecret)
  }

  func claimChallenge(
    body: Data,
    claimID: String,
    claimSecret: DeviceClaimSecret
  ) async throws -> EnrollmentHTTPResponse {
    counts[2] += 1
    return try await claimChallengeHandler(body, claimID, claimSecret)
  }

  func completeEnrollment(
    body: Data,
    claimID: String,
    claimSecret: DeviceClaimSecret,
    idempotencyKey: String
  ) async throws -> EnrollmentHTTPResponse {
    counts[3] += 1
    return try await completeEnrollmentHandler(body, claimID, claimSecret, idempotencyKey)
  }

  func requestCounts() -> [Int] { counts }
}

final class EnrollmentTestSigningKey: DeviceIdentitySigningKey, @unchecked Sendable {
  // This signing double omits production root-helper IPC and System Keychain
  // custody. It preserves the real signing-purpose and P-256 signature rules.
  let backing = DeviceIdentityKeyBacking.systemKeychainRootHelper
  private let key = P256.Signing.PrivateKey()

  func publicKeyX963() async throws -> Data { key.publicKey.x963Representation }

  func sign(_ message: Data, purpose _: DeviceIdentitySigningPurpose) async throws -> Data {
    try key.signature(for: message).rawRepresentation
  }
}

let testInstanceId = "123e4567-e89b-42d3-a456-426614174000"
let testClaimId = "123e4567-e89b-42d3-a456-426614174001"
let testDeviceId = "123e4567-e89b-42d3-a456-426614174002"
let testKeyId = "123e4567-e89b-42d3-a456-426614174003"
private let preapprovalChallengeId = "123e4567-e89b-42d3-a456-426614174004"
private let completionChallengeId = "123e4567-e89b-42d3-a456-426614174005"
private let sessionId = "123e4567-e89b-42d3-a456-426614174006"
private let preapprovalChallenge = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
  Data(32..<64)
)
private let completionChallenge = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
  Data(64..<96)
)

@Suite("Pre-authorised device enrollment client")
struct PreauthorisedDeviceEnrollmentClientTests {

  @Test("a reserved continuation enters the existing proof and completion state machine")
  func reservedContinuationReusesExistingStateMachine() async throws {
    guard BrewMDMAgentBuild.variant == .test else { return }
    let authorizer = VectorPreauthorisedAuthorizer()
    let transport = VectorPreauthorisedTransport([
      .init(statusCode: 201, retryAfter: nil, body: try reservedLiveMessage(
        proposedDeviceName: "Lab Mac mini"
      ))
    ])
    let client = PreauthorisedDeviceEnrollmentClient(
      signingKey: EnrollmentTestSigningKey(),
      authorizer: authorizer,
      transport: transport,
      platformPrefixValidator: TopologyOmittingPlatformPrefixValidator(),
      unixSeconds: { 1_785_753_600 },
      idempotencyKey: { "enrollment-operation-0001" },
      transitionRecorder: TestPreauthorisedTransitionRecorder()
    )

    let pending = try await client.begin(
      instanceId: "00112233-4455-6677-8899-aabbccddeeff",
      authorizationId: "11223344-5566-7788-99aa-bbccddeeff00",
      proposedDeviceName: "Lab Mac mini",
      proposedPlacement: nil,
      capability: Data(repeating: 7, count: DeviceAuthenticationV2Limits.credentialBytes)
    )

    #expect(pending.description == "PreauthorisedPendingEnrollmentCapability(<redacted>)")
    #expect(await authorizer.modes() == [.first])
    #expect(await transport.reconcileFlags() == [false])
  }

  @Test("terminal consumption reconciles and exposes only generic repair state")
  func terminalConsumptionReconciles() async throws {
    let authorizer = VectorPreauthorisedAuthorizer()
    let transport = VectorPreauthorisedTransport([
      .init(statusCode: 201, retryAfter: nil, body: try vectorMessage(
        "prepare-created-terminal-consumed"
      )),
      .init(statusCode: 200, retryAfter: nil, body: try vectorMessage(
        "reconciliation-terminal-consumed-repair"
      )),
    ])
    let client = PreauthorisedDeviceEnrollmentClient(
      signingKey: EnrollmentTestSigningKey(),
      authorizer: authorizer,
      transport: transport,
      platformPrefixValidator: TopologyOmittingPlatformPrefixValidator(),
      unixSeconds: { 1_785_753_600 },
      idempotencyKey: { "enrollment-operation-0001" },
      transitionRecorder: TestPreauthorisedTransitionRecorder()
    )

    await #expect(throws: PreauthorisedEnrollmentError.repairRequired) {
      _ = try await client.begin(
        instanceId: "00112233-4455-6677-8899-aabbccddeeff",
        authorizationId: "11223344-5566-7788-99aa-bbccddeeff00",
        proposedDeviceName: "Lab Mac mini",
        proposedPlacement: nil,
        capability: Data(repeating: 7, count: DeviceAuthenticationV2Limits.credentialBytes)
      )
    }
    #expect(await authorizer.modes() == [.first, .reconcile])
    #expect(await transport.reconcileFlags() == [false, true])
  }

  @Test("an unsigned public refusal cannot grant interactive fallback authority")
  func publicRefusalDoesNotGrantFallback() async throws {
    let authorizer = VectorPreauthorisedAuthorizer()
    let transport = VectorPreauthorisedTransport([
      .init(statusCode: 403, retryAfter: nil, body: try vectorMessage("claim-refused"))
    ])
    let client = PreauthorisedDeviceEnrollmentClient(
      signingKey: EnrollmentTestSigningKey(),
      authorizer: authorizer,
      transport: transport,
      platformPrefixValidator: TopologyOmittingPlatformPrefixValidator(),
      unixSeconds: { 1_785_753_600 },
      idempotencyKey: { "enrollment-operation-0001" },
      transitionRecorder: TestPreauthorisedTransitionRecorder()
    )

    await #expect(throws: EnrollmentTransportError.retryable(.preapproval)) {
      _ = try await client.begin(
        instanceId: "00112233-4455-6677-8899-aabbccddeeff",
        authorizationId: "11223344-5566-7788-99aa-bbccddeeff00",
        proposedDeviceName: "Lab Mac mini",
        proposedPlacement: nil,
        capability: Data(repeating: 7, count: DeviceAuthenticationV2Limits.credentialBytes)
      )
    }
  }
}

private struct TestPreauthorisedTransitionRecorder:
  PreauthorisedEnrollmentTransitionRecording
{
  func commit(_: PreauthorisedEnrollmentTransitionRecord) throws {}
}

actor VectorPreauthorisedAuthorizer: PreauthorisedEnrollmentRequestAuthorizing {
  private var recordedModes = [PreauthorisedEnrollmentRequestMode]()

  func authorizeRequest(
    mode: PreauthorisedEnrollmentRequestMode,
    instanceId _: String,
    authorizationId _: String,
    proposedDeviceName _: String,
    capability _: Data?
  ) async throws -> Data {
    recordedModes.append(mode)
    let identifier = switch mode {
    case .first: "prepare-initiation-first"
    case .recover: "prepare-initiation-recover"
    case .reconcile: "reconciliation-request"
    }
    return try vectorMessage(identifier)
  }

  func verifyResponse(_ response: Data) async throws -> Data { response }
  func modes() -> [PreauthorisedEnrollmentRequestMode] { recordedModes }
}

private actor VectorPreauthorisedTransport: EnrollmentHTTPTransport {
  private var responses: [EnrollmentHTTPResponse]
  private var flags = [Bool]()

  init(_ responses: [EnrollmentHTTPResponse]) { self.responses = responses }

  func preparePreauthorisedEnrollment(
    body _: Data,
    reconcile: Bool
  ) async throws -> EnrollmentHTTPResponse {
    flags.append(reconcile)
    guard !responses.isEmpty else { throw EnrollmentHTTPTransportError.invalidResponse }
    return responses.removeFirst()
  }

  func createClaim(body _: Data) async throws -> EnrollmentHTTPResponse {
    throw EnrollmentHTTPTransportError.invalidRequest
  }
  func provePreapproval(
    body _: Data,
    claimID _: String,
    claimSecret _: DeviceClaimSecret
  ) async throws -> EnrollmentHTTPResponse { throw EnrollmentHTTPTransportError.invalidRequest }
  func claimChallenge(
    body _: Data,
    claimID _: String,
    claimSecret _: DeviceClaimSecret
  ) async throws -> EnrollmentHTTPResponse { throw EnrollmentHTTPTransportError.invalidRequest }
  func completeEnrollment(
    body _: Data,
    claimID _: String,
    claimSecret _: DeviceClaimSecret,
    idempotencyKey _: String
  ) async throws -> EnrollmentHTTPResponse { throw EnrollmentHTTPTransportError.invalidRequest }

  func reconcileFlags() -> [Bool] { flags }
}

func vectorMessage(_ identifier: String) throws -> Data {
  let source = URL(fileURLWithPath: #filePath)
  let protocolRoot = ProcessInfo.processInfo.environment["BREWMDM_PROTOCOL_ROOT"]
    .map { URL(fileURLWithPath: $0) }
    ?? source.deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .appending(path: ".build/checkouts/protocol")
  let url = protocolRoot.appending(path: "typescript/vectors/preauthorised-enrolment-v2.json")
  let root = try #require(
    try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
  )
  let cases = try #require(root["cases"] as? [[String: Any]])
  let vector = try #require(cases.first { $0["id"] as? String == identifier })
  let message = try #require(vector["message"] as? [String: Any])
  return try JSONSerialization.data(
    withJSONObject: message,
    options: [.sortedKeys, .withoutEscapingSlashes]
  )
}

private func reservedLiveMessage(proposedDeviceName: String) throws -> Data {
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

private func makePending(
  transport: EnrollmentTestTransport,
  unixSeconds: @escaping @Sendable () -> UInt64 = { 1_785_751_200 },
  idempotencyKey: @escaping @Sendable () throws -> String = {
    "enrollment-operation-0001"
  }
) async throws -> PendingEnrollmentCapability {
  let client = InteractiveDeviceEnrollmentClient(
    origin: try EnrollmentOrigin(#require(URL(string: "https://brewmdm.uk"))),
    signingKey: EnrollmentTestSigningKey(),
    transport: transport,
    platformPrefixValidator: TopologyOmittingPlatformPrefixValidator(),
    unixSeconds: unixSeconds,
    idempotencyKey: idempotencyKey
  )
  return try await client.begin(
    proposedDeviceName: "Build Mac",
    proposedPlacement: "engineering/macos"
  )
}

private func expectBeginFailure(
  transport: EnrollmentTestTransport,
  error: EnrollmentTransportError
) async {
  do {
    let client = try InteractiveDeviceEnrollmentClient(
      origin: EnrollmentOrigin(#require(URL(string: "https://brewmdm.uk"))),
      signingKey: EnrollmentTestSigningKey(),
      transport: transport,
      platformPrefixValidator: TopologyOmittingPlatformPrefixValidator(),
      unixSeconds: { 1_785_751_200 },
      idempotencyKey: { "enrollment-operation-0001" }
    )
    _ = try await client.begin(
      proposedDeviceName: "Build Mac",
      proposedPlacement: "engineering/macos"
    )
    Issue.record("expected begin to fail")
  } catch let caught as EnrollmentTransportError {
    #expect(caught == error)
  } catch {
    Issue.record("unexpected error: \(error)")
  }
}

let unexpectedClaimAction: EnrollmentTestTransport.ClaimAction = { _, _, _ in
  Issue.record("unexpected claim action")
  return EnrollmentHTTPResponse(statusCode: 500, retryAfter: nil, body: Data())
}

private let unexpectedCompletion: EnrollmentTestTransport.Completion = { _, _, _, _ in
  Issue.record("unexpected completion")
  return EnrollmentHTTPResponse(statusCode: 500, retryAfter: nil, body: Data())
}

private func createdResponse(bodyDigest: String, claimSecret: Data) throws -> Data {
  try JSONSerialization.data(
    withJSONObject: [
      "messageType": "interactive-claim-created",
      "protocolVersion": DeviceAuthenticationV2Limits.protocolVersion,
      "instanceId": testInstanceId,
      "claimId": testClaimId,
      "claimSecret": DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(claimSecret),
      "locatorCode": "01HJKMNP",
      "verificationUri": "https://brewmdm.uk/activate-device?code=01HJKMNP",
      "expiresAt": 1_785_751_800,
      "proofKind": "enrollment-key-possession",
      "challenge": preapprovalChallenge,
      "challengeId": preapprovalChallengeId,
      "deviceId": testDeviceId,
      "keyId": testKeyId,
      "method": "POST",
      "registeredRoute": "/agent/v1/enrollment/complete",
      "issuedAt": 1_785_751_200,
      "challengeExpiresAt": 1_785_751_500,
      "bodyDigest": bodyDigest,
    ], options: [.sortedKeys])
}

func challengeResponse(
  bodyDigest: String,
  platform: String = "macos",
  homebrewPrefix: String = "/opt/homebrew"
) throws -> Data {
  try JSONSerialization.data(
    withJSONObject: [
      "messageType": "enrollment-commitment-challenge",
      "protocolVersion": DeviceEnrollmentCommitmentV1Limits.protocolVersion,
      "instanceId": testInstanceId,
      "proofKind": "enrollment-commitment",
      "challenge": completionChallenge,
      "challengeId": completionChallengeId,
      "deviceId": testDeviceId,
      "keyId": testKeyId,
      "deviceAuthorityVersion": 1,
      "expectedPolicyKeyEpoch": 1,
      "platform": platform,
      "homebrewPrefix": homebrewPrefix,
      "method": "POST",
      "registeredRoute": "/agent/v1/enrollment/complete",
      "issuedAt": 1_785_751_200,
      "expiresAt": 1_785_751_500,
      "bodyDigest": bodyDigest,
    ], options: [.sortedKeys])
}

private func completionResponse(credentialState: String) -> Data {
  let receipt: [String: Any] = [
    "instanceId": testInstanceId,
    "claimId": testClaimId,
    "deviceId": testDeviceId,
    "keyId": testKeyId,
    "sessionId": sessionId,
    "deviceName": "Build Mac",
    "placement": "engineering/macos",
    "deviceAuthorityVersion": 1,
    "expectedPolicyKeyEpoch": 1,
    "enrolledAt": "2026-08-03T10:00:00.000Z",
    "sessionIdleExpiresAt": "2026-08-03T10:05:00.000Z",
    "sessionAbsoluteExpiresAt": "2026-08-03T10:15:00.000Z",
  ]
  var object: [String: Any] = [
    "credentialState": credentialState,
    "receipt": receipt,
  ]
  if credentialState == "issued" {
    object["session"] = [
      "messageType": "device-session",
      "protocolVersion": DeviceAuthenticationV2Limits.protocolVersion,
      "authorizationScheme": "Bearer",
      "sessionToken": DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(96..<128)),
      "issuedAt": 1_785_751_200,
      "idleExpiresAt": 1_785_751_500,
      "expiresAt": 1_785_752_100,
    ]
  }
  return try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
}

private func preapprovalEnvelope(bodyDigest: String) -> DeviceAuthenticationSignedEnvelopeV2 {
  DeviceAuthenticationSignedEnvelopeV2(
    instanceId: testInstanceId,
    proofKind: .enrollmentKeyPossession,
    challenge: preapprovalChallenge,
    challengeId: preapprovalChallengeId,
    deviceId: testDeviceId,
    keyId: testKeyId,
    method: "POST",
    registeredRoute: "/agent/v1/enrollment/complete",
    issuedAt: 1_785_751_200,
    expiresAt: 1_785_751_500,
    bodyDigest: bodyDigest
  )
}

private func completionEnvelope(bodyDigest: String) -> DeviceEnrollmentCommitmentSignedEnvelopeV1 {
  DeviceEnrollmentCommitmentSignedEnvelopeV1(
    instanceId: testInstanceId,
    challenge: completionChallenge,
    challengeId: completionChallengeId,
    deviceId: testDeviceId,
    keyId: testKeyId,
    deviceAuthorityVersion: 1,
    expectedPolicyKeyEpoch: 1,
    platform: "macos",
    homebrewPrefix: "/opt/homebrew",
    issuedAt: 1_785_751_200,
    expiresAt: 1_785_751_500,
    bodyDigest: bodyDigest
  )
}

private let macOSPlatformPrefix = try! EnrollmentPlatformPrefixBinding(
  platform: "macos",
  homebrewPrefix: "/opt/homebrew"
)

private let canonicalMacOSProposal = Data(
  #"{"homebrewPrefix":"/opt/homebrew","platform":"macos"}"#.utf8
)

struct TopologyOmittingPlatformPrefixValidator:
  EnrollmentPlatformPrefixValidationProviding
{
  // This boundary double omits the production descriptor-relative no-follow
  // walk and identity recheck. Topology behavior is covered only by tests of
  // DarwinMacOSHomebrewPrefixTopology itself.
  func beginValidation() throws -> EnrollmentPlatformPrefixValidation {
    EnrollmentPlatformPrefixValidation(
      binding: macOSPlatformPrefix,
      canonicalProposal: canonicalMacOSProposal,
      recheck: {}
    )
  }
}

private func assertCommitmentProof(
  _ body: Data,
  publicKey: String,
  expectedEnvelope: DeviceEnrollmentCommitmentSignedEnvelopeV1
) throws {
  let value = try DeviceEnrollmentCommitmentProtocolV1.decodeSubmissionTransport(body)
  #expect(
    Set(value.keys) == [
      "messageType", "protocolVersion", "challenge", "challengeId", "deviceId", "keyId",
      "deviceAuthorityVersion", "expectedPolicyKeyEpoch", "bodyDigest", "signature",
      "platform", "homebrewPrefix",
    ])
  #expect(value["messageType"] as? String == "enrollment-commitment-submission")
  #expect((value["protocolVersion"] as? NSNumber)?.uint64Value == DeviceEnrollmentCommitmentV1Limits.protocolVersion)
  #expect(value["challenge"] as? String == expectedEnvelope.challenge)
  #expect(value["challengeId"] as? String == expectedEnvelope.challengeId)
  #expect(value["deviceId"] as? String == expectedEnvelope.deviceId)
  #expect(value["keyId"] as? String == expectedEnvelope.keyId)
  #expect((value["deviceAuthorityVersion"] as? NSNumber)?.uint64Value == expectedEnvelope.deviceAuthorityVersion)
  #expect((value["expectedPolicyKeyEpoch"] as? NSNumber)?.uint64Value == expectedEnvelope.expectedPolicyKeyEpoch)
  #expect(value["platform"] as? String == expectedEnvelope.platform)
  #expect(value["homebrewPrefix"] as? String == expectedEnvelope.homebrewPrefix)
  #expect(value["bodyDigest"] as? String == expectedEnvelope.bodyDigest)
  #expect(
    try DeviceEnrollmentCommitmentProtocolV1.verifySignature(
      publicKey: publicKey,
      signature: #require(value["signature"] as? String),
      envelope: expectedEnvelope
    ))
}

private func assertProof(
  _ body: Data,
  publicKey: String,
  expectedEnvelope: DeviceAuthenticationSignedEnvelopeV2
) throws {
  let value = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
  #expect(
    Set(value.keys) == [
      "messageType", "protocolVersion", "challenge", "challengeId", "deviceId", "keyId",
      "bodyDigest", "signature",
    ])
  #expect(value["messageType"] as? String == "proof-submission")
  #expect((value["protocolVersion"] as? NSNumber)?.intValue == DeviceAuthenticationV2Limits.protocolVersion)
  #expect(value["challenge"] as? String == expectedEnvelope.challenge)
  #expect(value["challengeId"] as? String == expectedEnvelope.challengeId)
  #expect(value["deviceId"] as? String == expectedEnvelope.deviceId)
  #expect(value["keyId"] as? String == expectedEnvelope.keyId)
  #expect(value["bodyDigest"] as? String == expectedEnvelope.bodyDigest)
  #expect(
    try DeviceAuthenticationProtocolV2.verifySignature(
      publicKey: publicKey,
      signature: #require(value["signature"] as? String),
      envelope: expectedEnvelope
    ))
}

func digest(_ data: Data) -> String {
  DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(SHA256.hash(data: data)))
}
