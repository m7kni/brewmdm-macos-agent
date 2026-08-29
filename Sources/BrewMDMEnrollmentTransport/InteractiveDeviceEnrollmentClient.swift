import BrewMDMBuild
import BrewMDMDeviceIdentity
import BrewMDMProtocol
import CryptoKit
import Foundation

public struct InteractiveDeviceEnrollmentClient: Sendable {
  private let origin: EnrollmentOrigin
  private let signingKey: any DeviceIdentitySigningKey
  private let transport: any EnrollmentHTTPTransport
  private let platformPrefixValidator: any EnrollmentPlatformPrefixValidationProviding
  private let unixSeconds: @Sendable () -> UInt64
  private let idempotencyKey: @Sendable () throws -> String

  public init(
    origin: EnrollmentOrigin,
    signingKey: any DeviceIdentitySigningKey,
    unixSeconds: @escaping @Sendable () -> UInt64,
    idempotencyKey: @escaping @Sendable () throws -> String
  ) {
    self.init(
      origin: origin,
      signingKey: signingKey,
      transport: URLSessionEnrollmentHTTPTransport(origin: origin),
      platformPrefixValidator: ProductionMacOSEnrollmentPlatformPrefixValidator(),
      unixSeconds: unixSeconds,
      idempotencyKey: idempotencyKey
    )
  }

  init(
    origin: EnrollmentOrigin,
    signingKey: any DeviceIdentitySigningKey,
    transport: any EnrollmentHTTPTransport,
    platformPrefixValidator: any EnrollmentPlatformPrefixValidationProviding,
    unixSeconds: @escaping @Sendable () -> UInt64,
    idempotencyKey: @escaping @Sendable () throws -> String
  ) {
    self.origin = origin
    self.signingKey = signingKey
    self.transport = transport
    self.platformPrefixValidator = platformPrefixValidator
    self.unixSeconds = unixSeconds
    self.idempotencyKey = idempotencyKey
  }

  public func begin(
    proposedDeviceName: String,
    proposedPlacement: String?
  ) async throws -> PendingEnrollmentCapability {
    do {
      try Task.checkCancellation()
      try EnrollmentApplicationModels.validateHumanInput(
        deviceName: proposedDeviceName,
        placement: proposedPlacement
      )
      let publicKey = try await signerPublicKey()
      let placementValue: Any =
        if let proposedPlacement {
          proposedPlacement
        } else {
          NSNull()
        }
      let body = try Self.encodeJSON([
        "messageType": "interactive-claim-initiation",
        "protocolVersion": DeviceAuthenticationV2Limits.protocolVersion,
        "endpointUpdateVariant": BrewMDMAgentBuild.variant.endpointUpdateVariant.rawValue,
        "proposedDeviceName": proposedDeviceName,
        "proposedPlacement": placementValue,
        "publicKey": publicKey,
      ])
      _ = try DeviceAuthenticationProtocolV2.decodeEnrollmentTransport(body)

      let response = try await transport.createClaim(body: body)
      if [429, 503].contains(response.statusCode) {
        throw EnrollmentTransportError.retryable(.preapproval)
      }
      guard response.statusCode == 201 else {
        throw EnrollmentTransportError.terminal
      }
      let created = try EnrollmentApplicationModels.decodeCreatedClaim(
        response.body,
        trustedOrigin: origin
      )
      let now = unixSeconds()
      guard created.preapprovalEnvelope.bodyDigest == Self.digest(body),
        try DeviceAuthenticationProtocolV2.isFresh(
          created.preapprovalEnvelope,
          serverUnixSeconds: now
        ),
        created.presentation.expiresAt > now
      else {
        throw EnrollmentTransportError.terminal
      }

      let state = EnrollmentCapabilityState(
        claim: EnrollmentTrustedClaim(
          claimId: created.claimId,
          instanceId: created.instanceId,
          claimSecret: created.claimSecret,
          deviceId: created.deviceId,
          keyId: created.keyId,
          publicKey: publicKey,
          deviceName: proposedDeviceName,
          placement: proposedPlacement,
          expiresAt: created.presentation.expiresAt,
          preapprovalEnvelope: created.preapprovalEnvelope
        ),
        proofBuilder: DeviceIdentityProofBuilder(signingKey: signingKey),
        transport: transport,
        platformPrefixValidator: platformPrefixValidator,
        unixSeconds: unixSeconds,
        idempotencyKey: idempotencyKey
      )
      return PendingEnrollmentCapability(
        presentation: created.presentation,
        backing: state
      )
    } catch let error as EnrollmentTransportError {
      throw error
    } catch let error as EnrollmentHTTPTransportError {
      switch error {
      case .cancelledPreDispatch:
        throw EnrollmentTransportError.cancelled
      case .responseTooLarge, .invalidResponse, .transportFailedPostDispatch,
        .cancelledPostDispatch:
        throw EnrollmentTransportError.retryable(.preapproval)
      default:
        throw EnrollmentTransportError.terminal
      }
    } catch is CancellationError {
      throw EnrollmentTransportError.cancelled
    } catch {
      throw EnrollmentTransportError.terminal
    }
  }

  private func signerPublicKey() async throws -> String {
    let bytes = try await signingKey.publicKeyX963()
    let value = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(bytes)
    _ = try DeviceAuthenticationProtocolV2.validateP256PublicKey(value)
    return value
  }

  private static func encodeJSON(_ value: Any) throws -> Data {
    try JSONSerialization.data(
      withJSONObject: value,
      options: [.sortedKeys, .withoutEscapingSlashes]
    )
  }

  private static func digest(_ data: Data) -> String {
    DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(SHA256.hash(data: data)))
  }
}

private struct EnrollmentTrustedClaim: Sendable {
  let claimId: String
  let instanceId: String
  let claimSecret: DeviceClaimSecret
  let deviceId: String
  let keyId: String
  let publicKey: String
  let deviceName: String
  let placement: String?
  let expiresAt: UInt64
  let preapprovalEnvelope: DeviceAuthenticationSignedEnvelopeV2
}

private actor EnrollmentCapabilityState: EnrollmentCapabilityBacking {
  private struct CompletionReplay: Sendable {
    let body: Data
    let idempotencyKey: String
    let deviceAuthorityVersion: UInt64
    let expectedPolicyKeyEpoch: UInt64?
    let platformPrefix: EnrollmentPlatformPrefixBinding
    let validation: EnrollmentPlatformPrefixValidation
  }

  private enum Phase: Sendable {
    case awaitingPreapproval(EnrollmentTrustedClaim)
    case preapprovalInFlight
    case awaitingCompletion(EnrollmentTrustedClaim)
    case completionInFlight
    case completionRetryable(EnrollmentTrustedClaim, CompletionReplay)
    case terminal
    case completed(EnrollmentResult)
  }

  private var phase: Phase
  private let proofBuilder: DeviceIdentityProofBuilder
  private let transport: any EnrollmentHTTPTransport
  private let platformPrefixValidator: any EnrollmentPlatformPrefixValidationProviding
  private let unixSeconds: @Sendable () -> UInt64
  private let idempotencyKey: @Sendable () throws -> String

  init(
    claim: EnrollmentTrustedClaim,
    proofBuilder: DeviceIdentityProofBuilder,
    transport: any EnrollmentHTTPTransport,
    platformPrefixValidator: any EnrollmentPlatformPrefixValidationProviding,
    unixSeconds: @escaping @Sendable () -> UInt64,
    idempotencyKey: @escaping @Sendable () throws -> String
  ) {
    phase = .awaitingPreapproval(claim)
    self.proofBuilder = proofBuilder
    self.transport = transport
    self.platformPrefixValidator = platformPrefixValidator
    self.unixSeconds = unixSeconds
    self.idempotencyKey = idempotencyKey
  }

  func provePreapproval() async throws {
    let claim: EnrollmentTrustedClaim
    switch phase {
    case .awaitingPreapproval(let pending):
      claim = pending
      phase = .preapprovalInFlight
    case .preapprovalInFlight, .completionInFlight:
      throw EnrollmentTransportError.concurrentAction
    default:
      throw EnrollmentTransportError.terminal
    }

    do {
      let submission = try await makeProofSubmission(
        envelope: claim.preapprovalEnvelope,
        publicKey: claim.publicKey
      )
      let response = try await transport.provePreapproval(
        body: submission,
        claimID: claim.claimId,
        claimSecret: claim.claimSecret
      )
      if [429, 503].contains(response.statusCode) {
        phase = .awaitingPreapproval(claim)
        throw EnrollmentTransportError.retryable(.preapproval)
      }
      guard response.statusCode == 204, response.body.isEmpty else {
        phase = .terminal
        throw EnrollmentTransportError.terminal
      }
      phase = .awaitingCompletion(claim)
    } catch let error as EnrollmentTransportError {
      throw error
    } catch let error as EnrollmentHTTPTransportError {
      switch error {
      case .cancelledPreDispatch:
        phase = .awaitingPreapproval(claim)
        throw EnrollmentTransportError.cancelled
      case .responseTooLarge, .invalidResponse, .transportFailedPostDispatch,
        .cancelledPostDispatch:
        phase = .awaitingCompletion(claim)
        throw EnrollmentTransportError.preapprovalOutcomeUnknown
      default:
        phase = .terminal
        throw EnrollmentTransportError.terminal
      }
    } catch is CancellationError {
      phase = .awaitingCompletion(claim)
      throw EnrollmentTransportError.preapprovalOutcomeUnknown
    } catch {
      phase = .terminal
      throw EnrollmentTransportError.terminal
    }
  }

  func complete() async throws -> EnrollmentResult {
    switch phase {
    case .completed(let result):
      return result
    case .awaitingCompletion(let claim):
      phase = .completionInFlight
      return try await startCompletion(claim: claim)
    case .completionRetryable(let claim, let replay):
      phase = .completionInFlight
      return try await submitCompletion(claim: claim, replay: replay)
    case .preapprovalInFlight, .completionInFlight:
      throw EnrollmentTransportError.concurrentAction
    default:
      throw EnrollmentTransportError.terminal
    }
  }

  private func startCompletion(claim: EnrollmentTrustedClaim) async throws -> EnrollmentResult {
    let challengeResponse: EnrollmentHTTPResponse
    let validation: EnrollmentPlatformPrefixValidation
    do {
      validation = try platformPrefixValidator.beginValidation()
      let decodedProposal = try DeviceEnrollmentCommitmentProtocolV1
        .decodePlatformPrefixProposal(validation.canonicalProposal)
      guard validation.canonicalProposal == (try validation.binding.canonicalProposalData()),
        decodedProposal.platform == validation.binding.platform,
        decodedProposal.homebrewPrefix == validation.binding.homebrewPrefix
      else {
        throw EnrollmentTransportError.terminal
      }
      try validation.recheck()
      challengeResponse = try await transport.claimChallenge(
        body: validation.canonicalProposal,
        claimID: claim.claimId,
        claimSecret: claim.claimSecret
      )
    } catch let error as EnrollmentHTTPTransportError {
      switch error {
      case .cancelledPreDispatch:
        phase = .awaitingCompletion(claim)
        throw EnrollmentTransportError.cancelled
      case .responseTooLarge, .invalidResponse, .transportFailedPostDispatch,
        .cancelledPostDispatch:
        phase = .awaitingCompletion(claim)
        throw EnrollmentTransportError.retryable(.completion)
      default:
        phase = .terminal
        throw EnrollmentTransportError.terminal
      }
    } catch is CancellationError {
      phase = .awaitingCompletion(claim)
      throw EnrollmentTransportError.retryable(.completion)
    } catch {
      phase = .terminal
      throw EnrollmentTransportError.terminal
    }

    if [429, 503].contains(challengeResponse.statusCode) {
      phase = .awaitingCompletion(claim)
      throw EnrollmentTransportError.retryable(.completion)
    }
    if challengeResponse.statusCode == 401, unixSeconds() < claim.expiresAt {
      phase = .awaitingCompletion(claim)
      throw EnrollmentTransportError.retryable(.completion)
    }
    guard challengeResponse.statusCode == 200 else {
      phase = .terminal
      throw EnrollmentTransportError.terminal
    }

    do {
      let envelope = try completionEnvelope(
        challengeResponse.body,
        claim: claim,
        validation: validation
      )
      try validation.recheck()
      let submission = try await makeCommitmentSubmission(
        envelope: envelope,
        publicKey: claim.publicKey
      )
      let key = try idempotencyKey()
      guard Self.isCanonicalIdempotencyKey(key) else {
        throw EnrollmentTransportError.terminal
      }
      return try await submitCompletion(
        claim: claim,
        replay: CompletionReplay(
          body: submission,
          idempotencyKey: key,
          deviceAuthorityVersion: envelope.deviceAuthorityVersion,
          expectedPolicyKeyEpoch: envelope.expectedPolicyKeyEpoch,
          platformPrefix: validation.binding,
          validation: validation
        )
      )
    } catch let error as EnrollmentTransportError {
      if case .completionInFlight = phase { phase = .terminal }
      throw error
    } catch {
      phase = .terminal
      throw EnrollmentTransportError.terminal
    }
  }

  private func submitCompletion(
    claim: EnrollmentTrustedClaim,
    replay: CompletionReplay
  ) async throws -> EnrollmentResult {
    do {
      try replay.validation.recheck()
    } catch {
      phase = .terminal
      throw EnrollmentTransportError.terminal
    }
    let response: EnrollmentHTTPResponse
    do {
      response = try await transport.completeEnrollment(
        body: replay.body,
        claimID: claim.claimId,
        claimSecret: claim.claimSecret,
        idempotencyKey: replay.idempotencyKey
      )
    } catch let error as EnrollmentHTTPTransportError {
      switch error {
      case .cancelledPreDispatch:
        phase = .completionRetryable(claim, replay)
        throw EnrollmentTransportError.cancelled
      case .responseTooLarge, .invalidResponse, .transportFailedPostDispatch,
        .cancelledPostDispatch:
        phase = .completionRetryable(claim, replay)
        throw EnrollmentTransportError.retryable(.completion)
      default:
        phase = .terminal
        throw EnrollmentTransportError.terminal
      }
    } catch is CancellationError {
      phase = .completionRetryable(claim, replay)
      throw EnrollmentTransportError.retryable(.completion)
    } catch {
      phase = .terminal
      throw EnrollmentTransportError.terminal
    }

    if [429, 503].contains(response.statusCode) {
      phase = .completionRetryable(claim, replay)
      throw EnrollmentTransportError.retryable(.completion)
    }

    if response.statusCode == 409,
      let reason = Self.decodeCompletionBlockReason(response.body)
    {
      phase = .completionRetryable(claim, replay)
      throw EnrollmentTransportError.blocked(reason)
    }
    guard response.statusCode == 200 else {
      phase = .terminal
      throw EnrollmentTransportError.terminal
    }
    do {
      let result = try EnrollmentApplicationModels.decodeCompletion(
        response.body,
        expected: ExpectedEnrollmentReceipt(
          instanceId: claim.instanceId,
          claimId: claim.claimId,
          deviceId: claim.deviceId,
          keyId: claim.keyId,
          deviceName: claim.deviceName,
          placement: claim.placement,
          deviceAuthorityVersion: replay.deviceAuthorityVersion,
          expectedPolicyKeyEpoch: replay.expectedPolicyKeyEpoch
        ),
        platformPrefix: replay.platformPrefix
      )
      phase = .completed(result)
      return result
    } catch {
      phase = .terminal
      throw EnrollmentTransportError.terminal
    }
  }

  private func completionEnvelope(
    _ data: Data,
    claim: EnrollmentTrustedClaim,
    validation: EnrollmentPlatformPrefixValidation
  ) throws -> DeviceEnrollmentCommitmentSignedEnvelopeV1 {
    let value = try DeviceEnrollmentCommitmentProtocolV1.decodeChallengeTransport(data)
    guard value["messageType"] as? String == "enrollment-commitment-challenge",
      value["instanceId"] as? String == claim.instanceId,
      let challenge = value["challenge"] as? String,
      let challengeId = value["challengeId"] as? String,
      value["deviceId"] as? String == claim.deviceId,
      value["keyId"] as? String == claim.keyId,
      let deviceAuthorityVersion = (value["deviceAuthorityVersion"] as? NSNumber)?.uint64Value,
      let platform = value["platform"] as? String,
      let homebrewPrefix = value["homebrewPrefix"] as? String,
      platform == validation.binding.platform,
      homebrewPrefix == validation.binding.homebrewPrefix,
      let issuedAt = (value["issuedAt"] as? NSNumber)?.uint64Value,
      let expiresAt = (value["expiresAt"] as? NSNumber)?.uint64Value,
      let bodyDigest = value["bodyDigest"] as? String,
      bodyDigest == Self.digest(validation.canonicalProposal)
    else {
      throw EnrollmentTransportError.terminal
    }
    let expectedPolicyKeyEpoch: UInt64?
    if value["expectedPolicyKeyEpoch"] is NSNull {
      expectedPolicyKeyEpoch = nil
    } else if let epoch = (value["expectedPolicyKeyEpoch"] as? NSNumber)?.uint64Value {
      expectedPolicyKeyEpoch = epoch
    } else {
      throw EnrollmentTransportError.terminal
    }
    let envelope = DeviceEnrollmentCommitmentSignedEnvelopeV1(
      instanceId: claim.instanceId,
      challenge: challenge,
      challengeId: challengeId,
      deviceId: claim.deviceId,
      keyId: claim.keyId,
      deviceAuthorityVersion: deviceAuthorityVersion,
      expectedPolicyKeyEpoch: expectedPolicyKeyEpoch,
      platform: platform,
      homebrewPrefix: homebrewPrefix,
      issuedAt: issuedAt,
      expiresAt: expiresAt,
      bodyDigest: bodyDigest
    )
    let now = unixSeconds()
    guard issuedAt <= now, now < expiresAt else {
      throw EnrollmentTransportError.terminal
    }
    _ = try DeviceEnrollmentCommitmentProtocolV1.buildSignedBytes(envelope)
    return envelope
  }

  private func makeCommitmentSubmission(
    envelope: DeviceEnrollmentCommitmentSignedEnvelopeV1,
    publicKey: String
  ) async throws -> Data {
    let proof = try await proofBuilder.makeProof(envelope: envelope)
    guard proof.publicKey == publicKey else { throw EnrollmentTransportError.terminal }
    let expectedPolicyKeyEpoch: Any
    if let epoch = envelope.expectedPolicyKeyEpoch {
      expectedPolicyKeyEpoch = epoch
    } else {
      expectedPolicyKeyEpoch = NSNull()
    }
    let data = try JSONSerialization.data(
      withJSONObject: [
        "messageType": "enrollment-commitment-submission",
        "protocolVersion": DeviceEnrollmentCommitmentV1Limits.protocolVersion,
        "challenge": envelope.challenge,
        "challengeId": envelope.challengeId,
        "deviceId": envelope.deviceId,
        "keyId": envelope.keyId,
        "deviceAuthorityVersion": envelope.deviceAuthorityVersion,
        "expectedPolicyKeyEpoch": expectedPolicyKeyEpoch,
        "platform": envelope.platform,
        "homebrewPrefix": envelope.homebrewPrefix,
        "bodyDigest": envelope.bodyDigest,
        "signature": proof.signature,
      ],
      options: [.sortedKeys, .withoutEscapingSlashes]
    )
    _ = try DeviceEnrollmentCommitmentProtocolV1.decodeSubmissionTransport(data)
    return data
  }

  private func makeProofSubmission(
    envelope: DeviceAuthenticationSignedEnvelopeV2,
    publicKey: String
  ) async throws -> Data {
    let proof = try await proofBuilder.makeProof(envelope: envelope)
    guard proof.publicKey == publicKey else {
      throw EnrollmentTransportError.terminal
    }
    let data = try JSONSerialization.data(
      withJSONObject: [
        "messageType": "proof-submission",
        "protocolVersion": DeviceAuthenticationV2Limits.protocolVersion,
        "challenge": envelope.challenge,
        "challengeId": envelope.challengeId,
        "deviceId": envelope.deviceId,
        "keyId": envelope.keyId,
        "bodyDigest": envelope.bodyDigest,
        "signature": proof.signature,
      ], options: [.sortedKeys, .withoutEscapingSlashes])
    try EnrollmentApplicationModels.validateProofSubmission(data)
    return data
  }

  private static func digest(_ data: Data) -> String {
    DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(SHA256.hash(data: data)))
  }

  private static func decodeCompletionBlockReason(_ data: Data) -> EnrollmentBlockReason? {
    guard
      let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      value["error"] as? String == "enrollment-blocked",
      value["reason"] as? String == "active-name-conflict",
      value["retryable"] as? Bool == true
    else {
      return nil
    }
    return .activeNameConflict
  }

  private static func isCanonicalIdempotencyKey(_ value: String) -> Bool {
    let bytes = value.utf8
    return (16...128).contains(bytes.count)
      && bytes.allSatisfy { (0x21...0x7e).contains($0) }
  }
}
