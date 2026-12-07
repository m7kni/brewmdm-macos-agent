import BrewMDMProtocol
import CryptoKit
import Foundation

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
  }

  package static func decode(_ data: Data) throws -> Self {
    if let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      root["schemaId"] as? String == "urn:brewmdm:protocol:effective-policy:v3"
    {
      return try decodeV3(data)
    }
    guard data.count <= EffectivePolicyV2Generated.outerIngressBytes,
          let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
          Set(root.keys) == Set([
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
    versionLockAssignment: VersionLockAssignmentV1?
  ) {
    self.envelope = envelope
    self.canonicalPayloadBytes = canonicalPayloadBytes
    self.authenticatedEnvelopeBytes = authenticatedEnvelopeBytes
    self.signedBytes = signedBytes
    self.protocolVersion = protocolVersion
    self.versionLockAssignment = versionLockAssignment
  }

  package static func projectKnownPayload(from canonicalBytes: Data) throws
    -> EffectivePolicyPayloadV2
  {
    try projectKnownPayload(from: canonicalBytes, protocolVersion: 2).payload
  }

  package static func projectKnownPayload(
    from canonicalBytes: Data,
    protocolVersion: UInt8
  ) throws -> (payload: EffectivePolicyPayloadV2, versionLockAssignment: VersionLockAssignmentV1?) {
    switch protocolVersion {
    case 2:
      guard let object = try JSONSerialization.jsonObject(with: canonicalBytes) as? [String: Any],
            try canonicalJSON(object) == canonicalBytes
      else { throw TolerantEffectivePolicyEnvelopeError.invalidEnvelope }
      return (
        try EffectivePolicyProtocolV2.decodePayload(
          from: canonicalJSON(projectV2Payload(object))
        ),
        nil
      )
    case 3:
      let payload = try JSONDecoder().decode(EffectivePolicyPayloadV3.self, from: canonicalBytes)
      guard try VersionLockProtocolV1.canonicalEffectivePolicyPayloadV3(payload) == canonicalBytes else {
        throw TolerantEffectivePolicyEnvelopeError.invalidEnvelope
      }
      return (
        EffectivePolicyPayloadV2(
          schemaRevision: "brewmdm.effective-policy/v2", formulae: payload.formulae,
          casks: payload.casks, forbiddenLicences: payload.forbiddenLicences,
          forbiddenPackages: payload.forbiddenPackages, allowedTaps: payload.allowedTaps,
          administratorContact: payload.administratorContact, upgradeSafety: payload.upgradeSafety
        ),
        payload.versionLockAssignment
      )
    default:
      throw TolerantEffectivePolicyEnvelopeError.invalidEnvelope
    }
  }

  private static func projectV2Payload(_ object: [String: Any]) throws -> [String: Any] {
    // Tap trust needs its own negotiated envelope. Ignoring the term here could
    // acknowledge a policy without applying a trust change, including withdrawal.
    guard !object.keys.contains("tapTrust") else {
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
