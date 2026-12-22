import BrewMDMProtocol
import CryptoKit
import Foundation

/// Legacy v9 envelopes still use their own closed capability set.
package enum MacEffectivePolicyReader {
  package static let capabilities = [
    localHomebrewWritesReaderCapabilityV1, ReaderCapabilitiesProtocolV1.upgradeSafetyReader,
    versionCeilingsEnforcementCapabilityV1,
  ]
  static let v9Capabilities = Set(capabilities)
}

/// Retains the authenticated payload bytes while projecting only policy terms
/// understood by this endpoint. Unknown terms remain covered by the signature
/// and monotonic digest. Terms that require a separate policy version are not projected away.
package struct TolerantEffectivePolicyEnvelope: Sendable {
  package let envelope: EffectivePolicyEnvelopeV2
  package let canonicalPayloadBytes: Data
  package let authenticatedEnvelopeBytes: Data
  package let signedBytes: Data
  package let protocolVersion: UInt8
  package let versionLockAssignment: VersionLockAssignmentV1?
  package let v9Envelope: EffectivePolicyEnvelopeV9?
  /// The exact bytes received for a v11 or v12 policy, the versions that carry scripts.
  package let originalBytes: Data?
  let v11Payload: EffectivePolicyPayloadV11?
  let v12Payload: EffectivePolicyPayloadV12?

  private static let knownV2PayloadKeys: Set<String> = [
    "schemaRevision", "formulae", "casks", "forbiddenLicences",
    "forbiddenPackages", "allowedTaps", "administratorContact", "upgradeSafety",
  ]

  package init(envelope: EffectivePolicyEnvelopeV2) throws {
    let payloadBytes = try EffectivePolicyProtocolV2.canonicalPayloadBytes(envelope.payload)
    self.envelope = envelope
    canonicalPayloadBytes = payloadBytes
    signedBytes = try EffectivePolicyProtocolV2.buildSignedBytes(envelope)
    authenticatedEnvelopeBytes = Self.authenticatedBytes(
      signedBytes: signedBytes,
      signatures: envelope.signatures
    )
    protocolVersion = 2
    versionLockAssignment = nil
    v9Envelope = nil
    originalBytes = nil
    v11Payload = nil
    v12Payload = nil
  }

  package static func decode(_ data: Data) throws -> Self {
    try decode(data, v9Capabilities: MacEffectivePolicyReader.v9Capabilities)
  }

  static func decode(_ data: Data, v9Capabilities: Set<String>) throws -> Self {
    guard data.count <= EffectivePolicyV2Generated.outerIngressBytes,
          let root = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { throw TolerantEffectivePolicyEnvelopeError.invalidEnvelope }
    switch root["schemaId"] as? String {
    case CombinedPolicyV12.policySchemaId:
      return try decodeV12(data)
    case ScriptAuthorityV3.policySchemaId:
      return try decodeV11(data)
    case effectivePolicySchemaIdV9:
      return try decodeV9(data, capabilities: v9Capabilities)
    case "urn:brewmdm:protocol:effective-policy:v3":
      return try decodeV3(data)
    default:
      return try decodeV2(root)
    }
  }

  private static func decodeV2(_ root: [String: Any]) throws -> Self {
    guard Set(root.keys) == Set([
            "schemaId", "protocolVersion", "instanceId", "deviceId", "baselineRevision",
            "effectiveRevision", "signingKeyEpoch", "issuedAt", "payload",
            "canonicalPayloadSha256", "canonicalPayloadLength", "signatures",
          ]),
          let rawPayload = root["payload"] as? [String: Any]
    else { throw TolerantEffectivePolicyEnvelopeError.invalidEnvelope }

    let canonicalPayloadBytes = try canonicalJSON(rawPayload)
    guard canonicalPayloadBytes.count <= EffectivePolicyV2Generated.canonicalPayloadBytes else {
      throw TolerantEffectivePolicyEnvelopeError.invalidEnvelope
    }
    let knownPayload = try projectV2Payload(rawPayload)
    let knownPayloadBytes = try canonicalJSON(knownPayload)
    let projectedPayload: EffectivePolicyPayloadV2
    do {
      projectedPayload = try EffectivePolicyProtocolV2.decodePayload(from: knownPayloadBytes)
    } catch {
      throw TolerantEffectivePolicyEnvelopeError.invalidEnvelope
    }

    let fullDigest = EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
      Data(SHA256.hash(data: canonicalPayloadBytes))
    )
    guard root["canonicalPayloadSha256"] as? String == fullDigest,
          integer(root["canonicalPayloadLength"]) == UInt64(canonicalPayloadBytes.count)
    else { throw TolerantEffectivePolicyEnvelopeError.invalidEnvelope }

    var projectedRoot = root
    projectedRoot["payload"] = knownPayload
    let projectedBytes = try EffectivePolicyProtocolV2.canonicalPayloadBytes(projectedPayload)
    projectedRoot["canonicalPayloadSha256"] = EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
      Data(SHA256.hash(data: projectedBytes))
    )
    projectedRoot["canonicalPayloadLength"] = projectedBytes.count
    let decoded: EffectivePolicyEnvelopeV2
    do {
      decoded = try EffectivePolicyProtocolV2.decodeEffectivePolicyEnvelope(
        from: JSONSerialization.data(
          withJSONObject: projectedRoot,
          options: [.sortedKeys, .withoutEscapingSlashes]
        )
      )
    } catch {
      throw TolerantEffectivePolicyEnvelopeError.invalidEnvelope
    }
    let envelope = EffectivePolicyEnvelopeV2(
      schemaId: decoded.schemaId,
      protocolVersion: decoded.protocolVersion,
      instanceId: decoded.instanceId,
      deviceId: decoded.deviceId,
      baselineRevision: decoded.baselineRevision,
      effectiveRevision: decoded.effectiveRevision,
      signingKeyEpoch: decoded.signingKeyEpoch,
      issuedAt: decoded.issuedAt,
      payload: decoded.payload,
      canonicalPayloadSha256: fullDigest,
      canonicalPayloadLength: UInt64(canonicalPayloadBytes.count),
      signatures: decoded.signatures
    )
    let projectedSignedBytes = try EffectivePolicyProtocolV2.buildSignedBytes(decoded)
    let signedBytes = try replacingPayloadCommitment(
      in: projectedSignedBytes,
      digest: Data(SHA256.hash(data: canonicalPayloadBytes)),
      length: UInt64(canonicalPayloadBytes.count)
    )
    return Self(
      envelope: envelope,
      canonicalPayloadBytes: canonicalPayloadBytes,
      authenticatedEnvelopeBytes: authenticatedBytes(
        signedBytes: signedBytes,
        signatures: envelope.signatures
      ),
      signedBytes: signedBytes,
      protocolVersion: 2,
      versionLockAssignment: nil
    )
  }

  private static func decodeV11(_ data: Data) throws -> Self {
    let set = ScriptAuthorityV3.readerSet
    let value = try EffectivePolicyProtocolV11.decode(data, capabilities: set)
    let terms = try projectV11(value.payload)
    let projected = EffectivePolicyEnvelopeV2(
      instanceId: value.instanceId, deviceId: value.deviceId, baselineRevision: value.baselineRevision,
      effectiveRevision: value.effectiveRevision, signingKeyEpoch: value.signingKeyEpoch, issuedAt: value.issuedAt,
      payload: terms.payload, canonicalPayloadSha256: value.canonicalPayloadSha256,
      canonicalPayloadLength: value.canonicalPayloadLength, signatures: value.signatures
    )
    let signed = try EffectivePolicyProtocolV11.signingInput(value, capabilities: set)
    return Self(
      envelope: projected, canonicalPayloadBytes: try EffectivePolicyProtocolV11.canonicalPayload(value.payload),
      authenticatedEnvelopeBytes: authenticatedBytes(signedBytes: signed, signatures: value.signatures),
      signedBytes: signed, protocolVersion: UInt8(value.protocolVersion),
      versionLockAssignment: terms.versionLockAssignment, originalBytes: data, v11Payload: value.payload
    )
  }

  private static func decodeV12(_ data: Data) throws -> Self {
    let set = CombinedPolicyV12.readerSet
    let value = try EffectivePolicyProtocolV12.decode(data, capabilities: set)
    let terms = try projectV12(value.payload)
    let projected = EffectivePolicyEnvelopeV2(
      instanceId: value.instanceId, deviceId: value.deviceId, baselineRevision: value.baselineRevision,
      effectiveRevision: value.effectiveRevision, signingKeyEpoch: value.signingKeyEpoch, issuedAt: value.issuedAt,
      payload: terms.payload, canonicalPayloadSha256: value.canonicalPayloadSha256,
      canonicalPayloadLength: value.canonicalPayloadLength, signatures: value.signatures
    )
    let signed = try EffectivePolicyProtocolV12.signingInput(value, capabilities: set)
    return Self(
      envelope: projected, canonicalPayloadBytes: try EffectivePolicyProtocolV12.canonicalPayload(value.payload),
      authenticatedEnvelopeBytes: authenticatedBytes(signedBytes: signed, signatures: value.signatures),
      signedBytes: signed, protocolVersion: UInt8(value.protocolVersion),
      versionLockAssignment: terms.versionLockAssignment, originalBytes: data, v12Payload: value.payload
    )
  }

  private static func projectV12(_ value: EffectivePolicyPayloadV12) throws -> KnownPayloadProjection {
    let inherited = EffectivePolicyPayloadV9(
      formulae: value.formulae, casks: value.casks, forbiddenLicences: value.forbiddenLicences,
      forbiddenPackages: value.forbiddenPackages, allowedTaps: value.allowedTaps,
      administratorContact: value.administratorContact, upgradeSafety: value.upgradeSafety,
      versionLockAssignment: value.versionLockAssignment, versionCeilings: value.versionCeilings,
      localHomebrewWrites: value.localHomebrewWrites
    )
    var terms = try projectV9(inherited, capabilities: Set(CombinedPolicyV12.readerSet))
    terms.tapTrust = value.tapTrust
    return terms
  }

  private static func projectV11(_ value: EffectivePolicyPayloadV11) throws -> KnownPayloadProjection {
    let inherited = EffectivePolicyPayloadV9(
      formulae: value.formulae, casks: value.casks, forbiddenLicences: value.forbiddenLicences,
      forbiddenPackages: value.forbiddenPackages, allowedTaps: value.allowedTaps,
      administratorContact: value.administratorContact, upgradeSafety: value.upgradeSafety,
      versionLockAssignment: value.versionLockAssignment, versionCeilings: value.versionCeilings,
      localHomebrewWrites: value.localHomebrewWrites
    )
    return try projectV9(inherited, capabilities: Set(ScriptAuthorityV3.readerSet))
  }

  private static func decodeV9(_ data: Data, capabilities: Set<String>) throws -> Self {
    let v9 = try EffectivePolicyProtocolV9.decodeEffectivePolicyV9(data, capabilities: capabilities)
    let terms = try projectV9(v9.payload, capabilities: capabilities)
    let projected = EffectivePolicyEnvelopeV2(
      instanceId: v9.instanceId, deviceId: v9.deviceId,
      baselineRevision: v9.baselineRevision, effectiveRevision: v9.effectiveRevision,
      signingKeyEpoch: v9.signingKeyEpoch, issuedAt: v9.issuedAt, payload: terms.payload,
      canonicalPayloadSha256: v9.canonicalPayloadSha256,
      canonicalPayloadLength: v9.canonicalPayloadLength, signatures: v9.signatures
    )
    let signed = try EffectivePolicyProtocolV9.buildEffectivePolicySignedBytesV9(v9, capabilities: capabilities)
    return Self(
      envelope: projected,
      canonicalPayloadBytes: try EffectivePolicyProtocolV9.canonicalEffectivePolicyPayloadV9(v9.payload),
      authenticatedEnvelopeBytes: authenticatedBytes(signedBytes: signed, signatures: v9.signatures),
      signedBytes: signed, protocolVersion: UInt8(effectivePolicyProtocolVersionV9),
      versionLockAssignment: terms.versionLockAssignment, v9Envelope: v9
    )
  }

  private static func projectV9(
    _ payload: EffectivePolicyPayloadV9, capabilities: Set<String>
  ) throws -> KnownPayloadProjection {
    // The caller supplies reader support at both ingress and cache readback.
    // Neither wire nor disk can grant support for a term the Mac cannot project.
    guard capabilities.contains(localHomebrewWritesReaderCapabilityV1),
          payload.upgradeSafety == nil || capabilities.contains(ReaderCapabilitiesProtocolV1.upgradeSafetyReader),
          payload.versionLockAssignment == nil || capabilities.contains(VersionLockProtocolV1.capability),
          payload.versionCeilings == nil || capabilities.contains(versionCeilingsEnforcementCapabilityV1),
          payload.managedScripts == nil
    else { throw TolerantEffectivePolicyEnvelopeError.invalidEnvelope }
    return KnownPayloadProjection(
      payload: EffectivePolicyPayloadV2(
        schemaRevision: "brewmdm.effective-policy/v2", formulae: payload.formulae,
        casks: payload.casks, forbiddenLicences: payload.forbiddenLicences,
        forbiddenPackages: payload.forbiddenPackages, allowedTaps: payload.allowedTaps,
        administratorContact: payload.administratorContact, upgradeSafety: payload.upgradeSafety
      ),
      versionLockAssignment: payload.versionLockAssignment, localHomebrewWrites: payload.localHomebrewWrites,
      versionCeilings: payload.versionCeilings
    )
  }

  private static func decodeV3(_ data: Data) throws -> Self {
    let v3 = try VersionLockProtocolV1.decodeEffectivePolicyV3(
      data, capabilities: [VersionLockProtocolV1.capability]
    )
    let inherited = EffectivePolicyPayloadV2(
      schemaRevision: "brewmdm.effective-policy/v2", formulae: v3.payload.formulae,
      casks: v3.payload.casks, forbiddenLicences: v3.payload.forbiddenLicences,
      forbiddenPackages: v3.payload.forbiddenPackages, allowedTaps: v3.payload.allowedTaps,
      administratorContact: v3.payload.administratorContact, upgradeSafety: v3.payload.upgradeSafety
    )
    let projected = EffectivePolicyEnvelopeV2(
      instanceId: v3.instanceId, deviceId: v3.deviceId,
      baselineRevision: v3.baselineRevision, effectiveRevision: v3.effectiveRevision,
      signingKeyEpoch: v3.signingKeyEpoch, issuedAt: v3.issuedAt, payload: inherited,
      canonicalPayloadSha256: v3.canonicalPayloadSha256,
      canonicalPayloadLength: v3.canonicalPayloadLength, signatures: v3.signatures
    )
    let canonicalPayloadBytes = try VersionLockProtocolV1.canonicalEffectivePolicyPayloadV3(v3.payload)
    let signedBytes = try VersionLockProtocolV1.buildEffectivePolicySignedBytesV3(
      v3, capabilities: [VersionLockProtocolV1.capability]
    )
    return Self(
      envelope: projected, canonicalPayloadBytes: canonicalPayloadBytes,
      authenticatedEnvelopeBytes: authenticatedBytes(signedBytes: signedBytes, signatures: v3.signatures),
      signedBytes: signedBytes, protocolVersion: 3,
      versionLockAssignment: v3.payload.versionLockAssignment
    )
  }

  private init(
    envelope: EffectivePolicyEnvelopeV2,
    canonicalPayloadBytes: Data,
    authenticatedEnvelopeBytes: Data,
    signedBytes: Data,
    protocolVersion: UInt8,
    versionLockAssignment: VersionLockAssignmentV1?,
    v9Envelope: EffectivePolicyEnvelopeV9? = nil,
    originalBytes: Data? = nil, v11Payload: EffectivePolicyPayloadV11? = nil,
    v12Payload: EffectivePolicyPayloadV12? = nil
  ) {
    self.envelope = envelope
    self.canonicalPayloadBytes = canonicalPayloadBytes
    self.authenticatedEnvelopeBytes = authenticatedEnvelopeBytes
    self.signedBytes = signedBytes
    self.protocolVersion = protocolVersion
    self.versionLockAssignment = versionLockAssignment
    self.v9Envelope = v9Envelope
    self.originalBytes = originalBytes
    self.v11Payload = v11Payload
    self.v12Payload = v12Payload
  }

  package static func projectKnownPayload(from canonicalBytes: Data) throws
    -> EffectivePolicyPayloadV2
  {
    try projectKnownPayload(from: canonicalBytes, protocolVersion: 2).payload
  }

  package struct KnownPayloadProjection {
    package let payload: EffectivePolicyPayloadV2
    package let versionLockAssignment: VersionLockAssignmentV1?
    package let localHomebrewWrites: LocalHomebrewWritesV1?
    package let versionCeilings: [VersionCeilingV1]?
    /// Present, possibly empty, only for a v12 policy.
    package var tapTrust: [TapTrustEntryV1]?
  }

  package static func projectKnownPayload(
    from canonicalBytes: Data,
    protocolVersion: UInt8
  ) throws -> KnownPayloadProjection {
    try projectKnownPayload(
      from: canonicalBytes, protocolVersion: protocolVersion, v9Capabilities: MacEffectivePolicyReader.v9Capabilities
    )
  }

  static func projectKnownPayload(
    from canonicalBytes: Data,
    protocolVersion: UInt8,
    v9Capabilities: Set<String>
  ) throws -> KnownPayloadProjection {
    switch protocolVersion {
    case 2:
      guard let object = try JSONSerialization.jsonObject(with: canonicalBytes) as? [String: Any],
            try canonicalJSON(object) == canonicalBytes
      else { throw TolerantEffectivePolicyEnvelopeError.invalidEnvelope }
      return KnownPayloadProjection(
        payload: try EffectivePolicyProtocolV2.decodePayload(
          from: canonicalJSON(projectV2Payload(object))
        ),
        versionLockAssignment: nil, localHomebrewWrites: nil, versionCeilings: nil
      )
    case 3:
      let payload = try JSONDecoder().decode(EffectivePolicyPayloadV3.self, from: canonicalBytes)
      guard try VersionLockProtocolV1.canonicalEffectivePolicyPayloadV3(payload) == canonicalBytes else {
        throw TolerantEffectivePolicyEnvelopeError.invalidEnvelope
      }
      return KnownPayloadProjection(
        payload: EffectivePolicyPayloadV2(
          schemaRevision: "brewmdm.effective-policy/v2", formulae: payload.formulae,
          casks: payload.casks, forbiddenLicences: payload.forbiddenLicences,
          forbiddenPackages: payload.forbiddenPackages, allowedTaps: payload.allowedTaps,
          administratorContact: payload.administratorContact, upgradeSafety: payload.upgradeSafety
        ),
        versionLockAssignment: payload.versionLockAssignment, localHomebrewWrites: nil, versionCeilings: nil
      )
    case UInt8(CombinedPolicyV12.protocolVersion):
      return try projectV12(EffectivePolicyProtocolV12.decodeCanonicalPayload(canonicalBytes))
    case UInt8(ScriptAuthorityV3.protocolVersion):
      return try projectV11(EffectivePolicyProtocolV11.decodeCanonicalPayload(canonicalBytes))
    case UInt8(effectivePolicyProtocolVersionV9):
      let payload = try EffectivePolicyProtocolV9.decodeCanonicalPayloadV9(canonicalBytes)
      return try projectV9(payload, capabilities: v9Capabilities)
    default:
      throw TolerantEffectivePolicyEnvelopeError.invalidEnvelope
    }
  }

  private static func projectV2Payload(_ object: [String: Any]) throws -> [String: Any] {
    // These terms need their own negotiated envelopes. Never acknowledge a
    // policy that would silently discard one of them.
    guard !object.keys.contains("tapTrust"), !object.keys.contains("localHomebrewWrites"),
          !object.keys.contains("versionCeilings") else {
      throw TolerantEffectivePolicyEnvelopeError.invalidEnvelope
    }
    return object.filter { knownV2PayloadKeys.contains($0.key) }
  }

  private static func canonicalJSON(_ object: Any) throws -> Data {
    guard JSONSerialization.isValidJSONObject(object) else {
      throw TolerantEffectivePolicyEnvelopeError.invalidEnvelope
    }
    return try JSONSerialization.data(
      withJSONObject: object,
      options: [.sortedKeys, .withoutEscapingSlashes]
    )
  }

  private static func integer(_ value: Any?) -> UInt64? {
    guard let number = value as? NSNumber,
          String(cString: number.objCType) != "c",
          number.doubleValue >= 0,
          number.doubleValue.rounded(.towardZero) == number.doubleValue
    else { return nil }
    return number.uint64Value
  }

  private static func replacingPayloadCommitment(
    in signedBytes: Data,
    digest: Data,
    length: UInt64
  ) throws -> Data {
    var offset = 0
    var frames: [Data] = []
    for _ in 0..<Int(EffectivePolicyV2Generated.effectivePolicySignedFrames) {
      guard signedBytes.count - offset >= 2 else {
        throw TolerantEffectivePolicyEnvelopeError.invalidEnvelope
      }
      let count = Int(signedBytes[offset]) << 8 | Int(signedBytes[offset + 1])
      offset += 2
      guard count <= signedBytes.count - offset else {
        throw TolerantEffectivePolicyEnvelopeError.invalidEnvelope
      }
      frames.append(Data(signedBytes[offset..<(offset + count)]))
      offset += count
    }
    guard offset == signedBytes.count, frames.count == 10 else {
      throw TolerantEffectivePolicyEnvelopeError.invalidEnvelope
    }
    frames[8] = digest
    frames[9] = unsigned64(length)
    var result = Data()
    for frame in frames {
      guard frame.count <= Int(UInt16.max) else {
        throw TolerantEffectivePolicyEnvelopeError.invalidEnvelope
      }
      result.append(UInt8((frame.count >> 8) & 0xff))
      result.append(UInt8(frame.count & 0xff))
      result.append(frame)
    }
    return result
  }

  private static func authenticatedBytes(
    signedBytes: Data,
    signatures: [EffectivePolicySignatureV2]
  ) -> Data {
    var result = signedBytes
    let values = signatures.map {
      "{\"epoch\":\($0.epoch),\"signature\":\"\($0.signature)\"}"
    }.joined(separator: ",")
    result.append(Data("[\(values)]".utf8))
    return result
  }

  private static func unsigned64(_ value: UInt64) -> Data {
    Data(stride(from: 56, through: 0, by: -8).map {
      UInt8((value >> UInt64($0)) & 0xff)
    })
  }
}

package enum TolerantEffectivePolicyEnvelopeError: Error, Equatable, Sendable {
  case invalidEnvelope
}
