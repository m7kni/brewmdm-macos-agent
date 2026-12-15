import BrewMDMProtocol
import CryptoKit
import Foundation
import Testing

@testable import BrewMDMPolicy

@Suite("tolerant effective policy v2 decoding and projection")
struct TolerantEffectivePolicyEnvelopeTests {
  @Test("pinned canonical quoting survives ingress and projection byte for byte")
  func preservesPinnedCanonicalQuoting() throws {
    let vectors = try policyVectors()
    let bundle = try #require(vectors["bundle"] as? [String: Any])
    let sample = try #require(vectors["upgradeSafetyCanonicalization"] as? [String: Any])
    var payload = try #require(sample["payload"] as? [String: Any])
    var upgradeSafety = try #require(payload["upgradeSafety"] as? [String: Any])
    var packages = try #require(upgradeSafety["packages"] as? [[String: Any]])
    try #require(packages.count == 1)
    let quoting = try #require(vectors["canonicalQuoting"] as? [String: Any])
    let cases = try #require(quoting["cases"] as? [[String: Any]])
    #expect(cases.count == 17)

    for entry in cases {
      let id = try #require(entry["id"] as? String)
      let version = try #require(entry["targetVersion"] as? String)
      let expected = try Data(#require(entry["canonicalPayload"] as? String).utf8)
      var input = bundle
      packages[0]["targetVersion"] = version
      upgradeSafety["packages"] = packages
      payload["upgradeSafety"] = upgradeSafety
      input["payload"] = payload
      input["canonicalPayloadLength"] = try #require(entry["canonicalPayloadLength"] as? Int)
      input["canonicalPayloadSha256"] = try #require(entry["canonicalPayloadSha256"] as? String)

      // This is a decoding fixture, not a signature verification fixture.
      do {
        let candidate = try TolerantEffectivePolicyEnvelope.decode(
          JSONSerialization.data(withJSONObject: input)
        )
        #expect(candidate.canonicalPayloadBytes == expected, "ingress: \(id)")
      } catch {
        Issue.record("ingress: \(id) threw \(error)")
      }
      do {
        let projected = try TolerantEffectivePolicyEnvelope.projectKnownPayload(from: expected)
        let projectedBytes = try EffectivePolicyProtocolV2.canonicalPayloadBytes(projected)
        #expect(projectedBytes == expected, "projection: \(id)")
      } catch {
        Issue.record("projection: \(id) threw \(error)")
      }
    }
  }

  @Test("v2 keeps administrator contact in both known-payload projections")
  func retainsAdministratorContact() throws {
    let vectors = try policyVectors()
    var bundle = try #require(vectors["bundle"] as? [String: Any])
    var payload = try #require(bundle["payload"] as? [String: Any])
    let email = "it-support@example.com"
    payload["administratorContact"] = ["email": email]
    let typed = try EffectivePolicyProtocolV2.decodePayload(
      from: JSONSerialization.data(withJSONObject: payload)
    )
    let canonical = try EffectivePolicyProtocolV2.canonicalPayloadBytes(typed)

    bundle["payload"] = payload
    bundle["canonicalPayloadLength"] = canonical.count
    bundle["canonicalPayloadSha256"] = EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
      Data(SHA256.hash(data: canonical))
    )
    let decoded = try TolerantEffectivePolicyEnvelope.decode(
      JSONSerialization.data(withJSONObject: bundle)
    )
    #expect(decoded.canonicalPayloadBytes == canonical)
    #expect(decoded.envelope.payload.administratorContact?.email == email, "ingress")

    let projected = try TolerantEffectivePolicyEnvelope.projectKnownPayload(from: canonical)
    #expect(projected.administratorContact?.email == email, "projection")
  }

  @Test("v2 refuses tap-trust terms rather than silently discarding them",
        arguments: ["[]", "null"])
  func refusesUnnegotiatedTapTrust(term: String) throws {
    let vectors = try policyVectors()
    var bundle = try #require(vectors["bundle"] as? [String: Any])
    var payload = try #require(bundle["payload"] as? [String: Any])
    // Neither an apparent withdrawal nor a malformed term belongs on a v2 envelope.
    payload["tapTrust"] = try JSONSerialization.jsonObject(
      with: Data(term.utf8), options: [.fragmentsAllowed]
    )
    let canonical = try JSONSerialization.data(
      withJSONObject: payload, options: [.sortedKeys, .withoutEscapingSlashes]
    )
    bundle["payload"] = payload
    bundle["canonicalPayloadLength"] = canonical.count
    bundle["canonicalPayloadSha256"] = EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
      Data(SHA256.hash(data: canonical))
    )
    let ingress = try JSONSerialization.data(withJSONObject: bundle)

    // Use the pinned vector's signature shape; this tests the decoder, not verification.
    #expect(throws: TolerantEffectivePolicyEnvelopeError.invalidEnvelope) {
      _ = try TolerantEffectivePolicyEnvelope.decode(ingress)
    }
    #expect(throws: TolerantEffectivePolicyEnvelopeError.invalidEnvelope) {
      _ = try TolerantEffectivePolicyEnvelope.projectKnownPayload(from: canonical)
    }
  }

  private func policyVectors() throws -> [String: Any] {
    let root = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let protocolRoot = ProcessInfo.processInfo.environment["BREWMDM_PROTOCOL_ROOT"]
      .map { URL(fileURLWithPath: $0) }
      ?? root.appendingPathComponent(".build/checkouts/brewmdm-protocol")
    let url = protocolRoot.appendingPathComponent("vectors/valid/effective-policy-v2.json")
    return try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
  }
}
