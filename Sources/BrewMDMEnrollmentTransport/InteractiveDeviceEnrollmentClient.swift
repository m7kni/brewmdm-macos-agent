import BrewMDMBuild
import BrewMDMDeviceIdentity
import BrewMDMProtocol
import CryptoKit
import Foundation

public struct InteractiveDeviceEnrollmentClient: Sendable {
  let origin: EnrollmentOrigin
  let approvalOrigin: EnrollmentApprovalOrigin?
  private let signingKey: any DeviceIdentitySigningKey
  private let transport: any EnrollmentHTTPTransport
  private let platformPrefixValidator: any EnrollmentPlatformPrefixValidationProviding
  private let unixSeconds: @Sendable () -> UInt64
  private let idempotencyKey: @Sendable () throws -> String
  /// Sent on a claim that carries an enrolment token, never on an interactive one.
  let macIdentity: EnrollmentMacIdentity?

  /// `approvalOrigin` is the locally configured browser origin for the claim's
  /// verification URI. Without one the API origin is used. Every request goes to
  /// `origin` either way.
  public init(
    origin: EnrollmentOrigin,
    approvalOrigin: EnrollmentApprovalOrigin? = nil,
    signingKey: any DeviceIdentitySigningKey,
    macIdentity: EnrollmentMacIdentity? = nil,
    unixSeconds: @escaping @Sendable () -> UInt64,
    idempotencyKey: @escaping @Sendable () throws -> String
  ) {
    self.init(
      origin: origin,
      approvalOrigin: approvalOrigin,
      signingKey: signingKey,
      macIdentity: macIdentity,
      transport: URLSessionEnrollmentHTTPTransport(origin: origin),
      platformPrefixValidator: ProductionMacOSEnrollmentPlatformPrefixValidator(),
      unixSeconds: unixSeconds,
      idempotencyKey: idempotencyKey
    )
  }

  init(
    origin: EnrollmentOrigin,
    approvalOrigin: EnrollmentApprovalOrigin? = nil,
    signingKey: any DeviceIdentitySigningKey,
    macIdentity: EnrollmentMacIdentity? = nil,
    transport: any EnrollmentHTTPTransport,
    platformPrefixValidator: any EnrollmentPlatformPrefixValidationProviding,
    unixSeconds: @escaping @Sendable () -> UInt64,
    idempotencyKey: @escaping @Sendable () throws -> String
  ) {
    self.origin = origin
    self.approvalOrigin = approvalOrigin
    self.signingKey = signingKey
    self.transport = transport
    self.platformPrefixValidator = platformPrefixValidator
    self.unixSeconds = unixSeconds
    self.idempotencyKey = idempotencyKey
    self.macIdentity = macIdentity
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
      // This describes the request and result, not which server or rule returned the 404.
      if response.statusCode == 404, approvalOrigin?.isSeparate(from: origin) == true {
        throw EnrollmentTransportError.splitOriginInteractiveClaimNotFound
      }
      if response.isTemporarilyUnavailable {
        throw EnrollmentTransportError.retryable(.preapproval)
      }
      guard response.statusCode == 201 else {
        throw EnrollmentTransportError.terminal
      }
      let created = try EnrollmentApplicationModels.decodeCreatedClaim(
        response.body,
        trustedOrigin: origin,
        approvalOrigin: approvalOrigin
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
        origin: origin,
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
          preapprovalEnvelope: created.preapprovalEnvelope,
          approvalProvenance: .interactive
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

  /// An enrolment token, for one device or many, authorises a claim, not a device session.
  /// The ordinary state machine still requires the device's two signed proofs.
  /// After a retryable error, send the same token, name and key again: the server returns the
  /// claim it already made, and the token is not spent until the device proves its key.
  package func beginManaged(
    token: Data, proposedDeviceName: String, proposedPlacement: String?
  ) async throws -> PreauthorisedPendingEnrollmentCapability {
    do {
      try Task.checkCancellation()
      guard token.count == DeviceAuthenticationV2Limits.credentialBytes else {
        throw EnrollmentTransportError.terminal
      }
      try EnrollmentApplicationModels.validateHumanInput(
        deviceName: proposedDeviceName, placement: proposedPlacement
      )
      let publicKey = try await signerPublicKey()
      let claim = try await PreauthorisedDeviceEnrollmentClient.initiateClaim(
        transport: transport, unixSeconds: unixSeconds,
        capability: token, publicKey: publicKey,
        proposal: EnrollmentClaimProposal(
          deviceName: proposedDeviceName, placement: proposedPlacement, macIdentity: macIdentity)
      )
      let state = EnrollmentCapabilityState(
        origin: origin,
        claim: claim,
        proofBuilder: DeviceIdentityProofBuilder(signingKey: signingKey),
        transport: transport,
        platformPrefixValidator: platformPrefixValidator,
        unixSeconds: unixSeconds,
        idempotencyKey: idempotencyKey
      )
      return PreauthorisedPendingEnrollmentCapability(backing: state)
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

struct EnrollmentTrustedClaim: Sendable {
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
  let approvalProvenance: EnrollmentApprovalProvenance
}

actor EnrollmentCapabilityState: EnrollmentCapabilityBacking {
  private enum Commitment: Sendable {
    case interactive(DeviceEnrollmentCommitmentSignedEnvelopeV1)
    case token(DeviceEnrollmentCommitmentSignedEnvelopeV2)

    var fields: DeviceEnrollmentCommitmentSignedEnvelopeV1 {
      switch self {
      case .interactive(let envelope): envelope
      case .token(let envelope): envelope.signedFields
      }
    }
  }

  private struct CompletionReplay: Sendable {
    let body: Data
    let idempotencyKey: String
    let commitment: Commitment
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

  private struct Pairing: Equatable, Sendable {
    let selection: DeviceEnrollmentReaderSelectionV1
    let expected: DeviceEnrollmentReaderPairProposalV1
    let canonical: Data
  }

  // Held across both challenge retries and signed submission retries.
  private var pairing: Pairing?
  private var hasSelectedProposal = false
  private let origin: EnrollmentOrigin
  private var phase: Phase
  private let proofBuilder: DeviceIdentityProofBuilder
  private let transport: any EnrollmentHTTPTransport
  private let platformPrefixValidator: any EnrollmentPlatformPrefixValidationProviding
  private let unixSeconds: @Sendable () -> UInt64
  private let idempotencyKey: @Sendable () throws -> String
  /// The signed proof, kept so that a retry sends exactly the same bytes.
  private var signedProofBody: Data?
  private var completionUnauthorizedFailures = 0

  init(
    origin: EnrollmentOrigin,
    claim: EnrollmentTrustedClaim,
    proofBuilder: DeviceIdentityProofBuilder,
    transport: any EnrollmentHTTPTransport,
    platformPrefixValidator: any EnrollmentPlatformPrefixValidationProviding,
    unixSeconds: @escaping @Sendable () -> UInt64,
    idempotencyKey: @escaping @Sendable () throws -> String
  ) {
    self.origin = origin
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
    // For a token claim the server accepts the same proof bytes again after a commit.
    let proofIsRepeatable = claim.approvalProvenance == .organisationalAuthorisation

    do {
      let submission: Data
      if let replay = signedProofBody {
        submission = replay
      } else {
        submission = try await makeProofSubmission(
          envelope: claim.preapprovalEnvelope,
          publicKey: claim.publicKey
        )
      }
      signedProofBody = submission
      let response = try await transport.provePreapproval(
        body: submission,
        claimID: claim.claimId,
        claimSecret: claim.claimSecret
      )
      // The server refuses a second interactive proof, so a 502 or 504, which may
      // follow a commit, ends this claim.
      if [429, 503].contains(response.statusCode) || (proofIsRepeatable && (500...599).contains(response.statusCode)) {
        phase = .awaitingPreapproval(claim)
        throw EnrollmentTransportError.retryable(.preapproval)
      }
      guard response.statusCode == 204, response.body.isEmpty else {
        phase = .terminal
        throw EnrollmentTransportError.terminal
      }
      signedProofBody = nil
      phase = .awaitingCompletion(claim)
    } catch let error as EnrollmentTransportError {
      // A failure before dispatch, such as a proof key that is not the claim's key, ends the claim.
      if case .preapprovalInFlight = phase { phase = .terminal }
      throw error
    } catch let error as EnrollmentHTTPTransportError {
      switch error {
      case .cancelledPreDispatch:
        phase = .awaitingPreapproval(claim)
        throw EnrollmentTransportError.cancelled
      case .responseTooLarge, .invalidResponse, .transportFailedPostDispatch,
        .cancelledPostDispatch:
        if proofIsRepeatable {
          phase = .awaitingPreapproval(claim)
          throw EnrollmentTransportError.retryable(.preapproval)
        }
        phase = .awaitingCompletion(claim)
        throw EnrollmentTransportError.preapprovalOutcomeUnknown
      default:
        phase = .terminal
        throw EnrollmentTransportError.terminal
      }
    } catch is CancellationError {
      if proofIsRepeatable {
        phase = .awaitingPreapproval(claim)
        throw EnrollmentTransportError.retryable(.preapproval)
      }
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

  func completionWasSent() -> Bool {
    switch phase {
    case .completionRetryable, .completed: true
    default: false
    }
  }

  private struct AwaitingOwnerDecision: Error {}

  private func currentPairing(_ claim: EnrollmentTrustedClaim) async throws -> Pairing? {
    guard claim.approvalProvenance == .interactive else { return nil }
    // Selection failures are not challenge retries. In particular a missing
    // route on a device-only origin is never approval for an ordinary claim.
    guard let response = try? await transport.readerSelection(claimID: claim.claimId, claimSecret: claim.claimSecret),
      !Task.isCancelled
    else { throw EnrollmentTransportError.terminal }
    // The server also refuses a live claim while the Owner is deciding.
    // Before the first selection only, keep the same locator and let the
    // daemon back off. A refusal never permits a proposal or a downgrade.
    if response.statusCode == 403, !hasSelectedProposal, unixSeconds() < claim.expiresAt {
      throw AwaitingOwnerDecision()
    }
    if response.statusCode == 204, response.body.isEmpty { return nil }
    guard response.statusCode == 200,
      let selection = try? DeviceEnrollmentCommitmentProtocolV1.decodeReaderSelection(response.body),
      selection.claimId == claim.claimId, selection.instanceId == claim.instanceId,
      selection.deviceId == claim.deviceId, selection.keyId == claim.keyId,
      unixSeconds() < selection.expiresAt, selection.expiresAt <= claim.expiresAt
    else { throw EnrollmentTransportError.terminal }
    let expected = DeviceEnrollmentReaderPairProposalV1(
      authenticationGeneration: selection.authenticationGeneration, claimId: claim.claimId,
      deviceId: claim.deviceId, enrolmentId: selection.enrolmentId,
      instanceId: claim.instanceId, keyId: claim.keyId
    )
    return Pairing(
      selection: selection, expected: expected,
      canonical: try DeviceEnrollmentCommitmentProtocolV1.encodePairedProposal(expected)
    )
  }

  private func selectProposal(_ claim: EnrollmentTrustedClaim) async throws {
    let selected = try await currentPairing(claim)
    guard !hasSelectedProposal || pairing == selected else { throw EnrollmentTransportError.terminal }
    pairing = selected
    hasSelectedProposal = true
  }

  private func recheckPairing(
    _ claim: EnrollmentTrustedClaim, envelope: DeviceEnrollmentCommitmentSignedEnvelopeV1
  ) async throws {
    guard try await currentPairing(claim) == pairing else { throw EnrollmentTransportError.terminal }
    guard let pairing else { return }
    let now = unixSeconds()
    guard !Task.isCancelled, envelope.issuedAt <= now, now < envelope.expiresAt, now < pairing.selection.expiresAt else {
      throw EnrollmentTransportError.terminal
    }
    try DeviceEnrollmentCommitmentProtocolV1.matchPairedCommitment(
      pairing.canonical, envelope: envelope, expected: pairing.expected
    )
  }

  private func validatedPlatformPrefix() throws -> EnrollmentPlatformPrefixValidation {
    let validation = try platformPrefixValidator.beginValidation()
    let decodedProposal = try DeviceEnrollmentCommitmentProtocolV1
      .decodePlatformPrefixProposal(validation.canonicalProposal)
    guard validation.canonicalProposal == (try validation.binding.canonicalProposalData()),
      decodedProposal.platform == validation.binding.platform,
      decodedProposal.homebrewPrefix == validation.binding.homebrewPrefix
    else {
      throw EnrollmentTransportError.terminal
    }
    return validation
  }

  private func commitment(
    _ data: Data, claim: EnrollmentTrustedClaim, validation: EnrollmentPlatformPrefixValidation, proposal: Data
  ) throws -> Commitment {
    // Only a token claim uses initiation v3. The response cannot select the revision.
    if claim.approvalProvenance == .interactive {
      return .interactive(try completionEnvelope(data, claim: claim, validation: validation))
    }
    let decoded = try DeviceEnrollmentCommitmentProtocolV2.decodeChallengeTransport(data)
    let fields = decoded.signedFields
    let now = unixSeconds()
    guard fields.instanceId == claim.instanceId, fields.deviceId == claim.deviceId,
      fields.keyId == claim.keyId, fields.platform == validation.binding.platform,
      fields.homebrewPrefix == validation.binding.homebrewPrefix,
      decoded.deviceIdentityCustody == DeviceIdentityKeyBacking.systemKeychainRootHelper.rawValue,
      fields.issuedAt <= now, now < fields.expiresAt, fields.bodyDigest == Self.digest(proposal)
    else { throw EnrollmentTransportError.terminal }
    return .token(decoded)
  }

  private func startCompletion(claim: EnrollmentTrustedClaim) async throws -> EnrollmentResult {
    let challengeResponse: EnrollmentHTTPResponse
    let validation: EnrollmentPlatformPrefixValidation
    let proposal: Data
    do {
      validation = try validatedPlatformPrefix()
      try await selectProposal(claim)
      if claim.approvalProvenance == .organisationalAuthorisation {
        proposal = try JSONSerialization.data(withJSONObject: [
          "platform": validation.binding.platform, "homebrewPrefix": validation.binding.homebrewPrefix,
          "deviceIdentityCustody": DeviceIdentityKeyBacking.systemKeychainRootHelper.rawValue,
        ], options: [.sortedKeys, .withoutEscapingSlashes])
        _ = try DeviceEnrollmentCommitmentProtocolV2.decodePlatformPrefixProposal(proposal)
      } else {
        proposal = pairing?.canonical ?? validation.canonicalProposal
      }
      try validation.recheck()
      challengeResponse = try await transport.claimChallenge(
        body: proposal,
        claimID: claim.claimId,
        claimSecret: claim.claimSecret
      )
    } catch is AwaitingOwnerDecision {
      phase = .awaitingCompletion(claim)
      throw EnrollmentTransportError.retryable(.completion)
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

    if challengeResponse.isTemporarilyUnavailable {
      phase = .awaitingCompletion(claim)
      throw EnrollmentTransportError.retryable(.completion)
    }
    if challengeResponse.statusCode == 401 {
      guard completionUnauthorizedFailures == 0, unixSeconds() < claim.expiresAt else {
        phase = .terminal
        throw EnrollmentTransportError.terminal
      }
      completionUnauthorizedFailures += 1
      phase = .awaitingCompletion(claim)
      throw EnrollmentTransportError.retryable(.completion)
    }
    guard challengeResponse.statusCode == 200 else {
      phase = .terminal
      throw EnrollmentTransportError.terminal
    }

    do {
      let selected = try commitment(challengeResponse.body, claim: claim, validation: validation, proposal: proposal)
      try await recheckPairing(claim, envelope: selected.fields)
      try validation.recheck()
      let submission = try await makeCommitmentSubmission(selected, publicKey: claim.publicKey)
      let key = try idempotencyKey()
      guard Self.isCanonicalIdempotencyKey(key) else {
        throw EnrollmentTransportError.terminal
      }
      return try await submitCompletion(
        claim: claim,
        replay: CompletionReplay(
          body: submission,
          idempotencyKey: key,
          commitment: selected,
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
      try await recheckPairing(claim, envelope: replay.commitment.fields)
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

    if response.isTemporarilyUnavailable {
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
      if case .token(let commitment) = replay.commitment {
        let result = try EnrollmentApplicationModels.decodeTokenCompletion(
          response.body, claim: claim, commitment: commitment, origin: origin.url.absoluteString,
          platformPrefix: replay.validation.binding)
        phase = .completed(result)
        return result
      }
      let result = try EnrollmentApplicationModels.decodeCompletion(
        response.body,
        expected: ExpectedEnrollmentReceipt(
          instanceId: claim.instanceId,
          claimId: claim.claimId,
          deviceId: claim.deviceId,
          keyId: claim.keyId,
          deviceName: claim.deviceName,
          placement: claim.placement,
          deviceAuthorityVersion: replay.commitment.fields.deviceAuthorityVersion,
          expectedPolicyKeyEpoch: replay.commitment.fields.expectedPolicyKeyEpoch,
          approvalProvenance: claim.approvalProvenance
        ),
        platformPrefix: replay.validation.binding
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
      bodyDigest == Self.digest(pairing?.canonical ?? validation.canonicalProposal)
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
    _ commitment: Commitment, publicKey: String
  ) async throws -> Data {
    let envelope = commitment.fields
    let proof: DeviceIdentityProof
    switch commitment {
    case .token(let token): proof = try await proofBuilder.makeProof(envelope: token)
    case .interactive: proof = try await proofBuilder.makeProof(envelope: envelope)
    }
    guard proof.publicKey == publicKey else { throw EnrollmentTransportError.terminal }
    let expectedPolicyKeyEpoch: Any
    if let epoch = envelope.expectedPolicyKeyEpoch {
      expectedPolicyKeyEpoch = epoch
    } else {
      expectedPolicyKeyEpoch = NSNull()
    }
    var members: [String: Any] = [
        "messageType": "enrollment-commitment-submission",
        "protocolVersion": envelope.protocolVersion,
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
    ]
    if case .token(let token) = commitment { members["deviceIdentityCustody"] = token.deviceIdentityCustody }
    let data = try JSONSerialization.data(withJSONObject: members, options: [.sortedKeys, .withoutEscapingSlashes])
    switch commitment {
    case .token: _ = try DeviceEnrollmentCommitmentProtocolV2.decodeSubmissionTransport(data)
    case .interactive: _ = try DeviceEnrollmentCommitmentProtocolV1.decodeSubmissionTransport(data)
    }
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
