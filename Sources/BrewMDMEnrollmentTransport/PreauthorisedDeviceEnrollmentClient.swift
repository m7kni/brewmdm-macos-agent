import BrewMDMBuild
import BrewMDMDeviceIdentity
import BrewMDMProtocol
import CryptoKit
import Foundation

public enum PreauthorisedEnrollmentError: Error, Equatable, Sendable {
  /// One generic outcome for every refusal. It deliberately carries no cause.
  case refused
  /// A used coordinate stays blocked unless authenticated Owner repair exists.
  case consumed
  /// Authenticated Owner repair exists; its coordinate remains helper-owned.
  case repairRequired
}

public enum PreauthorisedEnrollmentRequestMode: Equatable, Sendable {
  case first
  case recover
  case reconcile
}

/// Durable, capability-free phases of the pre-authorised enrolment attempt.
/// The recorder is deliberately supplied by the daemon so this package never
/// chooses filesystem ownership or paths.
public enum PreauthorisedEnrollmentTransitionPhase: String, Sendable {
  case bindingMayHaveDispatched = "binding-may-have-dispatched"
  case claimReceived = "claim-received"
  case proofMayHaveDispatched = "proof-may-have-dispatched"
  case approved
  case completionChallengeMayHaveDispatched = "completion-challenge-may-have-dispatched"
  case completionChallengeReceived = "completion-challenge-received"
  case completionMayHaveDispatched = "completion-may-have-dispatched"
  case enrolled
  case reconciledRevoked = "reconciled-revoked"
  case reconciledZeroUseTerminal = "reconciled-zero-use-terminal"
  case reconciledTerminalConsumed = "reconciled-terminal-consumed"
}

public struct PreauthorisedEnrollmentTransitionRecord: Sendable {
  public let phase: PreauthorisedEnrollmentTransitionPhase
  public let canonicalPayload: Data

  public init(
    phase: PreauthorisedEnrollmentTransitionPhase,
    canonicalPayload: Data
  ) throws {
    guard !canonicalPayload.isEmpty,
      canonicalPayload.count <= DeviceAuthenticationV2Limits.enrollmentIngressBytes,
      let value = try? JSONSerialization.jsonObject(with: canonicalPayload),
      JSONSerialization.isValidJSONObject(value),
      (try? JSONSerialization.data(
        withJSONObject: value,
        options: [.sortedKeys, .withoutEscapingSlashes]
      )) == canonicalPayload
    else {
      throw EnrollmentTransportError.invalidInput
    }
    self.phase = phase
    self.canonicalPayload = canonicalPayload
  }
}

public protocol PreauthorisedEnrollmentTransitionRecording: Sendable {
  func commit(_ record: PreauthorisedEnrollmentTransitionRecord) throws
}

package struct DiscardingPreauthorisedEnrollmentTransitionRecorder:
  PreauthorisedEnrollmentTransitionRecording
{
  package init() {}
  package func commit(_: PreauthorisedEnrollmentTransitionRecord) throws {}
}

/// The narrow bridge to package-authenticated root-helper request signing and
/// response verification. Implementations must never derive trust in the daemon.
public protocol PreauthorisedEnrollmentRequestAuthorizing: Sendable {
  func authorizeRequest(
    mode: PreauthorisedEnrollmentRequestMode,
    instanceId: String,
    authorizationId: String,
    proposedDeviceName: String,
    capability: Data?
  ) async throws -> Data

  func verifyResponse(_ response: Data) async throws -> Data
}

public final class PreauthorisedPendingEnrollmentCapability:
  CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable,
  Sendable
{
  let backing: any EnrollmentCapabilityBacking
  let preapproved: Bool

  init(backing: any EnrollmentCapabilityBacking, preapproved: Bool) {
    self.backing = backing
    self.preapproved = preapproved
  }

  public func provePreapproval() async throws {
    if !preapproved { try await backing.provePreapproval() }
  }

  public func complete() async throws -> EnrollmentResult {
    try await backing.complete()
  }

  public var description: String {
    "PreauthorisedPendingEnrollmentCapability(<redacted>)"
  }
  public var debugDescription: String { description }
  public var customMirror: Mirror {
    Mirror(self, children: ["value": "<redacted>"], displayStyle: .class)
  }
}

public struct PreauthorisedDeviceEnrollmentClient: Sendable {
  private let signingKey: any DeviceIdentitySigningKey
  private let authorizer: any PreauthorisedEnrollmentRequestAuthorizing
  private let transport: any EnrollmentHTTPTransport
  private let platformPrefixValidator: any EnrollmentPlatformPrefixValidationProviding
  private let unixSeconds: @Sendable () -> UInt64
  private let idempotencyKey: @Sendable () throws -> String
  private let transitionRecorder: any PreauthorisedEnrollmentTransitionRecording
  private let macIdentity: EnrollmentMacIdentity?

  public init(
    origin: EnrollmentOrigin,
    signingKey: any DeviceIdentitySigningKey,
    macIdentity: EnrollmentMacIdentity? = nil,
    authorizer: any PreauthorisedEnrollmentRequestAuthorizing,
    unixSeconds: @escaping @Sendable () -> UInt64,
    idempotencyKey: @escaping @Sendable () throws -> String,
    transitionRecorder: any PreauthorisedEnrollmentTransitionRecording
  ) {
    self.init(
      signingKey: signingKey,
      macIdentity: macIdentity,
      authorizer: authorizer,
      transport: URLSessionEnrollmentHTTPTransport(origin: origin),
      platformPrefixValidator: ProductionMacOSEnrollmentPlatformPrefixValidator(),
      unixSeconds: unixSeconds,
      idempotencyKey: idempotencyKey,
      transitionRecorder: transitionRecorder
    )
  }

  init(
    signingKey: any DeviceIdentitySigningKey,
    macIdentity: EnrollmentMacIdentity? = nil,
    authorizer: any PreauthorisedEnrollmentRequestAuthorizing,
    transport: any EnrollmentHTTPTransport,
    platformPrefixValidator: any EnrollmentPlatformPrefixValidationProviding,
    unixSeconds: @escaping @Sendable () -> UInt64,
    idempotencyKey: @escaping @Sendable () throws -> String,
    transitionRecorder: any PreauthorisedEnrollmentTransitionRecording
  ) {
    self.signingKey = signingKey
    self.authorizer = authorizer
    self.transport = transport
    self.platformPrefixValidator = platformPrefixValidator
    self.unixSeconds = unixSeconds
    self.idempotencyKey = idempotencyKey
    self.transitionRecorder = transitionRecorder
    self.macIdentity = macIdentity
  }

  public func begin(
    instanceId: String,
    authorizationId: String,
    proposedDeviceName: String,
    proposedPlacement: String?,
    capability: Data?
  ) async throws -> PreauthorisedPendingEnrollmentCapability {
    try await begin(
      instanceId: instanceId, authorizationId: authorizationId,
      proposedDeviceName: proposedDeviceName, proposedPlacement: proposedPlacement,
      capability: capability, resuming: nil
    )
  }

  // Only the package's daemon custody reader may supply accepted durable state.
  // The branch count is the frozen signed-disposition state machine.
  // swiftlint:disable:next cyclomatic_complexity function_body_length function_parameter_count
  package func begin(
    instanceId: String,
    authorizationId: String,
    proposedDeviceName: String,
    proposedPlacement: String?,
    capability: Data?,
    resuming record: PreauthorisedEnrollmentTransitionRecord?
  ) async throws -> PreauthorisedPendingEnrollmentCapability {
    do {
      try Task.checkCancellation()
      try EnrollmentApplicationModels.validateHumanInput(
        deviceName: proposedDeviceName,
        placement: proposedPlacement
      )
      guard EnrollmentTransportCanonicalUUID.validate(instanceId),
        EnrollmentTransportCanonicalUUID.validate(authorizationId),
        capability == nil
          || capability?.count == DeviceAuthenticationV2Limits.credentialBytes
      else {
        throw EnrollmentTransportError.invalidInput
      }

      if let record, Self.replayPhases.contains(record.phase) {
        return try await resume(
          record, instanceId: instanceId, authorizationId: authorizationId,
          deviceName: proposedDeviceName, placement: proposedPlacement
        )
      }

      let mode: PreauthorisedEnrollmentRequestMode = capability == nil ? .recover : .first
      var value = try await disposition(
        mode: mode,
        instanceId: instanceId,
        authorizationId: authorizationId,
        proposedDeviceName: proposedDeviceName,
        capability: capability
      )
      if value["disposition"] as? String == "terminal-consumed" {
        value = try await disposition(
          mode: .reconcile,
          instanceId: instanceId,
          authorizationId: authorizationId,
          proposedDeviceName: proposedDeviceName,
          capability: nil
        )
      }
      switch value["disposition"] as? String {
      case "revoked":
        try transitionRecorder.commit(try Self.transitionRecord(
          phase: .reconciledRevoked,
          value: value
        ))
        throw PreauthorisedEnrollmentError.refused
      case "terminal-without-binding":
        try transitionRecorder.commit(try Self.transitionRecord(
          phase: .reconciledZeroUseTerminal,
          value: value
        ))
        throw PreauthorisedEnrollmentError.refused
      case "terminal-consumed":
        try transitionRecorder.commit(try Self.transitionRecord(
          phase: .reconciledTerminalConsumed,
          value: value
        ))
        throw value["repair"] == nil
          ? PreauthorisedEnrollmentError.consumed
          : PreauthorisedEnrollmentError.repairRequired
      case "replayable":
        break
      default:
        throw EnrollmentTransportError.terminal
      }
      guard let continuation = value["continuation"] as? [String: Any],
        let publicKey = value["publicKey"] as? String,
        let phase = continuation["phase"] as? String
      else {
        throw EnrollmentTransportError.terminal
      }

      var claim: EnrollmentTrustedClaim
      let preapproved: Bool
      var replayChallenge: Data?
      switch phase {
      case "bound-active":
        guard let capability else { throw EnrollmentTransportError.terminal }
        claim = try await Self.initiateClaim(
          transport: transport, unixSeconds: unixSeconds,
          capability: capability, publicKey: publicKey,
          proposal: EnrollmentClaimProposal(
            deviceName: proposedDeviceName, placement: proposedPlacement, macIdentity: macIdentity)
        )
        preapproved = false
      case "reserved-live":
        guard let created = continuation["claimCreated"] as? [String: Any] else {
          throw EnrollmentTransportError.terminal
        }
        claim = try EnrollmentApplicationModels.decodePreauthorisedCreatedClaim(
          created,
          expectedPublicKey: publicKey,
          expectedDeviceName: proposedDeviceName,
          expectedPlacement: proposedPlacement,
          macIdentity: macIdentity,
          replayed: true
        )
        guard try DeviceAuthenticationProtocolV2.isFresh(
          claim.preapprovalEnvelope!,
          serverUnixSeconds: unixSeconds()
        ), claim.expiresAt > unixSeconds() else {
          throw EnrollmentTransportError.terminal
        }
        preapproved = false
      case "approved-awaiting-completion-challenge",
        "approved-completion-challenge-live":
        claim = try Self.approvedClaim(
          continuation,
          instanceId: instanceId,
          publicKey: publicKey,
          deviceName: proposedDeviceName,
          placement: proposedPlacement
        )
        if let challenge = continuation["completionChallenge"] {
          replayChallenge = try JSONSerialization.data(
            withJSONObject: challenge,
            options: [.sortedKeys, .withoutEscapingSlashes]
          )
        }
        preapproved = true
      default:
        throw EnrollmentTransportError.terminal
      }

      guard claim.instanceId == instanceId else { throw EnrollmentTransportError.terminal }
      claim.authorizationId = authorizationId
      let state = EnrollmentCapabilityState(
        claim: claim,
        proofBuilder: DeviceIdentityProofBuilder(signingKey: signingKey),
        transport: transport,
        platformPrefixValidator: platformPrefixValidator,
        unixSeconds: unixSeconds,
        idempotencyKey: idempotencyKey,
        preapproved: preapproved,
        resumeChallenge: replayChallenge,
        transitionRecorder: transitionRecorder
      )
      try transitionRecorder.commit(try Self.transitionRecord(
        phase: .claimReceived,
        value: value
      ))
      return PreauthorisedPendingEnrollmentCapability(
        backing: state,
        preapproved: preapproved
      )
    } catch let error as PreauthorisedEnrollmentError {
      throw error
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

  private func disposition(
    mode: PreauthorisedEnrollmentRequestMode,
    instanceId: String,
    authorizationId: String,
    proposedDeviceName: String,
    capability: Data?
  ) async throws -> [String: Any] {
    let body = try await authorizer.authorizeRequest(
      mode: mode,
      instanceId: instanceId,
      authorizationId: authorizationId,
      proposedDeviceName: proposedDeviceName,
      capability: capability
    )
    let request = try PreauthorisedEnrollmentProtocolV2.decodeTransport(body)
    var secretFreeRequest = request
    secretFreeRequest.removeValue(forKey: "preAuthorization")
    try transitionRecorder.commit(try Self.transitionRecord(
      phase: .bindingMayHaveDispatched,
      value: secretFreeRequest
    ))
    let response = try await transport.preparePreauthorisedEnrollment(
      body: body,
      reconcile: mode == .reconcile
    )
    // Packet A r2 explicitly denies cleanup and fallback authority to a public
    // refusal. Only a verified signed terminal disposition reaches `.refused`.
    if response.statusCode == 403, Self.isOpaqueRefusal(response.body) {
      throw EnrollmentTransportError.retryable(.preapproval)
    }
    if response.isTemporarilyUnavailable {
      throw EnrollmentTransportError.retryable(.preapproval)
    }
    guard response.statusCode == 200 || response.statusCode == 201 else {
      throw EnrollmentTransportError.terminal
    }
    let verified = try await authorizer.verifyResponse(response.body)
    guard verified == response.body else { throw EnrollmentTransportError.terminal }
    return try PreauthorisedEnrollmentProtocolV2.decodeTransport(verified)
  }

  // Both token types use the same claim projection and device proof. Only
  // single-use callers prepare a coordinate before reaching this point.
  static func initiateClaim(
    transport: any EnrollmentHTTPTransport, unixSeconds: @Sendable () -> UInt64,
    capability: Data, publicKey: String, proposal: EnrollmentClaimProposal
  ) async throws -> EnrollmentTrustedClaim {
    var initiation: [String: Any] = [
      "messageType": "preauthorized-claim-initiation", "protocolVersion": 2,
      "endpointUpdateVariant": BrewMDMAgentBuild.variant.rawValue,
      "proposedDeviceName": proposal.deviceName, "publicKey": publicKey,
      "preAuthorization": DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(capability),
    ]
    for (name, value) in proposal.macIdentity?.claimMembers ?? [:] { initiation[name] = value }
    let body = try JSONSerialization.data(
      withJSONObject: initiation, options: [.sortedKeys, .withoutEscapingSlashes])
    _ = try PreauthorisedEnrollmentProtocolV2.decodeTransport(body)
    let response = try await transport.createClaim(body: body)
    if response.statusCode == 403 || response.isTemporarilyUnavailable {
      // Do not use a public refusal to release any one-use binding.
      throw EnrollmentTransportError.retryable(.preapproval)
    }
    guard [200, 201].contains(response.statusCode) else { throw EnrollmentTransportError.terminal }
    let value = try PreauthorisedEnrollmentProtocolV2.decodeTransport(response.body)
    let claim = try EnrollmentApplicationModels.decodePreauthorisedCreatedClaim(
      value, expectedPublicKey: publicKey,
      expectedDeviceName: proposal.deviceName, expectedPlacement: proposal.placement,
      macIdentity: proposal.macIdentity, replayed: response.statusCode == 200
    )
    guard let envelope = claim.preapprovalEnvelope,
      try DeviceAuthenticationProtocolV2.isFresh(envelope, serverUnixSeconds: unixSeconds()),
      claim.expiresAt > unixSeconds() else { throw EnrollmentTransportError.terminal }
    return claim
  }

  private static func approvedClaim(
    _ value: [String: Any],
    instanceId: String,
    publicKey: String,
    deviceName: String,
    placement: String?
  ) throws -> EnrollmentTrustedClaim {
    guard let claimId = value["claimId"] as? String,
      let deviceId = value["deviceId"] as? String,
      let keyId = value["keyId"] as? String,
      [claimId, deviceId, keyId].allSatisfy(EnrollmentTransportCanonicalUUID.validate),
      let encodedSecret = value["claimSecret"] as? String
    else {
      throw EnrollmentTransportError.terminal
    }
    let secret = try DeviceClaimSecret(bytes:
      DeviceAuthenticationProtocolV2.decodeCanonicalBase64URL(
        encodedSecret,
        expectedByteCount: DeviceAuthenticationV2Limits.credentialBytes
      ))
    return EnrollmentTrustedClaim(
      claimId: claimId,
      instanceId: instanceId,
      claimSecret: secret,
      deviceId: deviceId,
      keyId: keyId,
      publicKey: publicKey,
      deviceName: deviceName,
      placement: placement,
      expiresAt: UInt64(DeviceAuthenticationV2Limits.maximumUnixSeconds),
      preapprovalEnvelope: nil,
      approvalProvenance: .organisationalAuthorisation
    )
  }

  private static func isOpaqueRefusal(_ data: Data) -> Bool {
    guard let value = try? PreauthorisedEnrollmentProtocolV2.decodeTransport(data) else {
      return false
    }
    return value["messageType"] as? String == "preauthorized-claim-refused"
      && value["reason"] as? String == "authorization-refused"
  }

  private static func transitionRecord(
    phase: PreauthorisedEnrollmentTransitionPhase,
    value: [String: Any]
  ) throws -> PreauthorisedEnrollmentTransitionRecord {
    try PreauthorisedEnrollmentTransitionRecord(
      phase: phase,
      canonicalPayload: JSONSerialization.data(
        withJSONObject: value,
        options: [.sortedKeys, .withoutEscapingSlashes]
      )
    )
  }
}

extension PreauthorisedDeviceEnrollmentClient {
  private static let replayPhases: Set<PreauthorisedEnrollmentTransitionPhase> = [
    .proofMayHaveDispatched, .approved, .completionChallengeMayHaveDispatched,
    .completionChallengeReceived, .completionMayHaveDispatched, .enrolled,
  ]

  private func resume(
    _ record: PreauthorisedEnrollmentTransitionRecord,
    instanceId: String, authorizationId: String, deviceName: String, placement: String?
  ) async throws -> PreauthorisedPendingEnrollmentCapability {
    let payload = try EnrollmentJournalPayload(record)
    let publicKey = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
      try await signingKey.publicKeyX963()
    )
    let claim = try payload.claim(
      instanceId: instanceId, authorizationId: authorizationId,
      publicKey: publicKey, proposal: (deviceName, placement),
      now: unixSeconds()
    )
    let validation = try platformPrefixValidator.beginValidation()
    try validation.recheck()
    let completion = try payload.completion(claim: claim, validation: validation, now: unixSeconds())
    let result = try payload.result(claim: claim, completion: completion)
    let proofBody = try payload.proof(claim: claim, now: unixSeconds())
    let challengeRequest = record.phase == .completionChallengeMayHaveDispatched
      ? try payload.bytes("requestBody") : nil
    if let challengeRequest, challengeRequest != validation.canonicalProposal {
      throw EnrollmentTransportError.terminal
    }
    let state = EnrollmentCapabilityState(
      claim: claim, proofBuilder: DeviceIdentityProofBuilder(signingKey: signingKey),
      transport: transport, platformPrefixValidator: platformPrefixValidator,
      unixSeconds: unixSeconds, idempotencyKey: idempotencyKey,
      preapproved: record.phase != .proofMayHaveDispatched,
      resumeChallenge: record.phase == .completionChallengeReceived
        ? try payload.bytes("responseBody") : nil,
      resumeProofBody: proofBody, resumeChallengeRequest: challengeRequest,
      resumeCompletion: record.phase == .completionMayHaveDispatched ? completion : nil,
      completedResult: result, transitionRecorder: transitionRecorder
    )
    return PreauthorisedPendingEnrollmentCapability(
      backing: state, preapproved: record.phase != .proofMayHaveDispatched
    )
  }
}

/// Only accepted daemon custody can supply this payload. It is never a helper
/// receipt or a replacement for signed reconciliation of a quarantined journal.
private struct EnrollmentJournalPayload {
  let phase: PreauthorisedEnrollmentTransitionPhase
  let value: [String: Any]

  init(_ record: PreauthorisedEnrollmentTransitionRecord) throws {
    phase = record.phase
    guard let decoded = try JSONSerialization.jsonObject(with: record.canonicalPayload)
      as? [String: Any] else { throw EnrollmentTransportError.terminal }
    value = decoded
    var keys: Set<String> = [
      "authorizationId", "claimId", "claimSecret", "deviceId", "keyId", "instanceId",
      "publicKey", "deviceName", "placement", "expiresAt", "approvalProvenance",
    ]
    if value["preapprovalEnvelope"] != nil { keys.insert("preapprovalEnvelope") }
    switch phase {
    case .proofMayHaveDispatched, .completionChallengeMayHaveDispatched:
      keys.insert("requestBody")
    case .completionChallengeReceived: keys.insert("responseBody")
    case .completionMayHaveDispatched, .enrolled:
      keys.formUnion(["completionEnvelope", "deviceAuthorityVersion", "expectedPolicyKeyEpoch",
        "platform", "homebrewPrefix"])
      keys.formUnion(phase == .enrolled ? ["responseBody"] : ["requestBody", "idempotencyKey"])
    case .approved: break
    default: throw EnrollmentTransportError.terminal
    }
    guard Set(value.keys) == keys else { throw EnrollmentTransportError.terminal }
  }

  func bytes(_ key: String) throws -> Data {
    guard let text = value[key] as? String, let data = Data(base64Encoded: text),
      !data.isEmpty, data.base64EncodedString() == text else {
      throw EnrollmentTransportError.terminal
    }
    return data
  }

  private func integer(_ key: String) throws -> UInt64 {
    guard let number = value[key] as? NSNumber,
      CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue >= 0,
      number.doubleValue <= Double(DeviceEnrollmentCommitmentV1Limits.maximumSafeInteger),
      number.doubleValue == Double(number.uint64Value) else {
      throw EnrollmentTransportError.terminal
    }
    return number.uint64Value
  }

  func claim(
    instanceId: String, authorizationId: String, publicKey: String,
    proposal: (name: String, placement: String?), now: UInt64
  ) throws -> EnrollmentTrustedClaim {
    let (deviceName, placement) = proposal
    guard value["instanceId"] as? String == instanceId,
      value["authorizationId"] as? String == authorizationId,
      value["publicKey"] as? String == publicKey,
      value["deviceName"] as? String == deviceName,
      value["placement"] as? String == placement,
      placement != nil || value["placement"] is NSNull,
      value["approvalProvenance"] as? String == "organisational-authorisation",
      let claimId = value["claimId"] as? String, let deviceId = value["deviceId"] as? String,
      let keyId = value["keyId"] as? String,
      [claimId, deviceId, keyId].allSatisfy(EnrollmentTransportCanonicalUUID.validate),
      let secret = value["claimSecret"] as? String else { throw EnrollmentTransportError.terminal }
    _ = try DeviceAuthenticationProtocolV2.validateP256PublicKey(publicKey)
    let expiresAt = try integer("expiresAt")
    guard expiresAt <= DeviceAuthenticationV2Limits.maximumUnixSeconds,
      phase == .enrolled || now < expiresAt else { throw EnrollmentTransportError.terminal }
    let envelope = value["preapprovalEnvelope"] == nil ? nil
      : try DeviceAuthenticationProtocolV2.parseSignedBytes(bytes("preapprovalEnvelope"))
    if let envelope {
      guard envelope.instanceId == instanceId, envelope.deviceId == deviceId,
        envelope.keyId == keyId, envelope.proofKind == .enrollmentKeyPossession else {
        throw EnrollmentTransportError.terminal
      }
    }
    return EnrollmentTrustedClaim(
      claimId: claimId, instanceId: instanceId,
      claimSecret: try DeviceClaimSecret(bytes: DeviceAuthenticationProtocolV2
        .decodeCanonicalBase64URL(secret, expectedByteCount: DeviceAuthenticationV2Limits.credentialBytes)),
      deviceId: deviceId, keyId: keyId, publicKey: publicKey, deviceName: deviceName,
      placement: placement, expiresAt: expiresAt, preapprovalEnvelope: envelope,
      approvalProvenance: .organisationalAuthorisation, authorizationId: authorizationId
    )
  }

  func proof(claim: EnrollmentTrustedClaim, now: UInt64) throws -> Data? {
    guard phase == .proofMayHaveDispatched else { return nil }
    let data = try bytes("requestBody")
    try EnrollmentApplicationModels.validateProofSubmission(data)
    guard let proof = try JSONSerialization.jsonObject(with: data) as? [String: Any],
      let envelope = claim.preapprovalEnvelope,
      try DeviceAuthenticationProtocolV2.isFresh(envelope, serverUnixSeconds: now),
      proof["challenge"] as? String == envelope.challenge,
      proof["challengeId"] as? String == envelope.challengeId,
      proof["deviceId"] as? String == envelope.deviceId,
      proof["keyId"] as? String == envelope.keyId,
      proof["bodyDigest"] as? String == envelope.bodyDigest,
      let signature = proof["signature"] as? String,
      try DeviceAuthenticationProtocolV2.verifySignature(
        publicKey: claim.publicKey, signature: signature, envelope: envelope
      ) else { throw EnrollmentTransportError.terminal }
    return data
  }

  func completion(
    claim: EnrollmentTrustedClaim, validation: EnrollmentPlatformPrefixValidation, now: UInt64
  ) throws -> EnrollmentCapabilityState.CompletionReplay? {
    guard phase == .completionMayHaveDispatched || phase == .enrolled else { return nil }
    let envelope = try DeviceEnrollmentCommitmentProtocolV1.parseSignedBytes(bytes("completionEnvelope"))
    guard envelope.instanceId == claim.instanceId, envelope.deviceId == claim.deviceId,
      envelope.keyId == claim.keyId, envelope.platform == validation.binding.platform,
      envelope.homebrewPrefix == validation.binding.homebrewPrefix,
      envelope.bodyDigest == DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
        Data(SHA256.hash(data: validation.canonicalProposal))),
      envelope.deviceAuthorityVersion == (try integer("deviceAuthorityVersion")),
      value["platform"] as? String == envelope.platform,
      value["homebrewPrefix"] as? String == envelope.homebrewPrefix,
      (value["expectedPolicyKeyEpoch"] is NSNull ? nil : try integer("expectedPolicyKeyEpoch"))
        == envelope.expectedPolicyKeyEpoch,
      envelope.expectedPolicyKeyEpoch != nil || value["expectedPolicyKeyEpoch"] is NSNull,
      phase == .enrolled || (envelope.issuedAt <= now && now < envelope.expiresAt)
    else { throw EnrollmentTransportError.terminal }
    let body = phase == .enrolled ? Data() : try bytes("requestBody")
    let key = phase == .enrolled ? "receipt-only-recovery" : value["idempotencyKey"] as? String ?? ""
    guard (16...128).contains(key.utf8.count), key.utf8.allSatisfy({ (0x21...0x7e).contains($0) })
    else { throw EnrollmentTransportError.terminal }
    if phase != .enrolled { try validateCompletion(body, claim: claim, envelope: envelope) }
    return EnrollmentCapabilityState.CompletionReplay(
      body: body, idempotencyKey: key, deviceAuthorityVersion: envelope.deviceAuthorityVersion,
      expectedPolicyKeyEpoch: envelope.expectedPolicyKeyEpoch,
      platformPrefix: validation.binding, validation: validation, envelope: envelope
    )
  }

  private func validateCompletion(
    _ body: Data, claim: EnrollmentTrustedClaim, envelope: DeviceEnrollmentCommitmentSignedEnvelopeV1
  ) throws {
    let proof = try DeviceEnrollmentCommitmentProtocolV1.decodeSubmissionTransport(body)
    guard proof["challenge"] as? String == envelope.challenge,
      proof["challengeId"] as? String == envelope.challengeId,
      proof["deviceId"] as? String == envelope.deviceId,
      proof["keyId"] as? String == envelope.keyId,
      proof["bodyDigest"] as? String == envelope.bodyDigest,
      proof["platform"] as? String == envelope.platform,
      proof["homebrewPrefix"] as? String == envelope.homebrewPrefix,
      (proof["deviceAuthorityVersion"] as? NSNumber)?.uint64Value == envelope.deviceAuthorityVersion,
      (proof["expectedPolicyKeyEpoch"] as? NSNumber)?.uint64Value == envelope.expectedPolicyKeyEpoch,
      let signature = proof["signature"] as? String,
      try DeviceEnrollmentCommitmentProtocolV1.verifySignature(
        publicKey: claim.publicKey, signature: signature, envelope: envelope
      ) else { throw EnrollmentTransportError.terminal }
  }

  func result(
    claim: EnrollmentTrustedClaim, completion: EnrollmentCapabilityState.CompletionReplay?
  ) throws -> EnrollmentResult? {
    guard phase == .enrolled, let completion else { return nil }
    let response = try bytes("responseBody")
    guard let body = try JSONSerialization.jsonObject(with: response) as? [String: Any],
      body["credentialState"] as? String == "not-reissued", body["session"] == nil else {
      throw EnrollmentTransportError.terminal
    }
    return try EnrollmentApplicationModels.decodeCompletion(
      response,
      expected: ExpectedEnrollmentReceipt(
        instanceId: claim.instanceId, claimId: claim.claimId, deviceId: claim.deviceId,
        keyId: claim.keyId, deviceName: claim.deviceName, placement: claim.placement,
        deviceAuthorityVersion: completion.deviceAuthorityVersion,
        expectedPolicyKeyEpoch: completion.expectedPolicyKeyEpoch,
        approvalProvenance: .organisationalAuthorisation
      ), platformPrefix: completion.platformPrefix
    )
  }
}
