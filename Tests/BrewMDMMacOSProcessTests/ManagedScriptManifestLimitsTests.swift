import BrewMDMProtocol
import Foundation
import Testing

@testable import BrewMDMMacOSProcess

@Suite("managed script manifest limits")
struct ManagedScriptManifestLimitsTests {
    @Test("every bound comes from the protocol's limits manifest, per purpose")
    func readsManifest() throws {
        let raw = try manifestDefinitions()
        let limits = try managedScriptManifestLimits()

        #expect(limits.admin.maximumScripts == number(raw, "adminCount", "maxContains"))
        #expect(limits.attribute.maximumScripts == number(raw, "attributeCount", "maxContains"))
        #expect(limits.admin.bodyBytes.upperBound == number(raw, "adminBody", "maxLength"))
        #expect(limits.attribute.bodyBytes.upperBound == number(raw, "attributeBody", "maxLength"))
        #expect(limits.admin.timeoutMilliseconds.upperBound == UInt64(number(raw, "adminTimeoutMilliseconds", "maximum")))
        #expect(limits.attribute.intervalSeconds.lowerBound == UInt64(number(raw, "attributeIntervalSeconds", "minimum")))
        #expect(limits.admin.resultIngressBytes == number(raw, "adminResultIngressBytes", "maximum"))
        #expect(limits.durationMilliseconds.upperBound == UInt64(number(raw, "durationMilliseconds", "maximum")))
    }

    @Test("a manifest that lacks a bound is refused, so no bound has a default")
    func refusesIncompleteManifest() throws {
        var manifest = try manifestObject()
        var definitions = try #require(manifest["$defs"] as? [String: Any])
        definitions["adminBody"] = nil
        manifest["$defs"] = definitions
        let bytes = try JSONSerialization.data(withJSONObject: manifest)

        #expect(throws: ManagedScriptPolicyError.invalidManifest) { try ManagedScriptManifestLimits(manifest: bytes) }
    }
}

func managedScriptManifestLimits() throws -> ManagedScriptManifestLimits {
    try ManagedScriptManifestLimits(manifest: Data(contentsOf: manifestURL()))
}

private func manifestObject() throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL())) as? [String: Any])
}

private func manifestDefinitions() throws -> [String: Any] {
    try #require(manifestObject()["$defs"] as? [String: Any])
}

private func number(_ definitions: [String: Any], _ definition: String, _ keyword: String) -> Int {
    ((definitions[definition] as? [String: Any])?[keyword] as? NSNumber)?.intValue ?? -1
}

/// The pinned protocol checkout, as the other protocol-vector tests find it.
private func manifestURL() -> URL {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let protocolRoot = ProcessInfo.processInfo.environment["BREWMDM_PROTOCOL_ROOT"]
        .map { URL(fileURLWithPath: $0) }
        ?? root.appendingPathComponent(".build/checkouts/brewmdm-protocol")
    return protocolRoot.appendingPathComponent("schema/managed-script-limits.v1.json")
}
