import BrewMDMPolicy
import BrewMDMProtocol
import CryptoKit
import Foundation
import Testing

@testable import BrewMDMMacOSProcess

/// The agent runs only entries of the accepted head, so a policy that cannot be
/// accepted gives none of its entries authority.
@Suite("managed script signed entries")
struct ManagedScriptSignedEntryTests {
    private let key = P256.Signing.PrivateKey()
    private let start = UInt64(Date().timeIntervalSince1970)

    @Test("a trusted signature over an entry outside the contract refuses the whole policy", arguments: SignedEntryChange.refused)
    func refusesEntryOutsideContract(change: SignedEntryChange) throws {
        let response = try signedResponse(change)

        #expect(throws: (any Error).self) { try verify(response) }
    }

    // The same signing path is accepted at each bound, so the refusals come
    // from the entries and not from a bad signature, digest or length.
    @Test("a signed entry at each bound is accepted", arguments: SignedEntryChange.accepted)
    func acceptsEntryAtBound(change: SignedEntryChange) throws {
        try verify(signedResponse(change))
    }

    private func signedResponse(_ change: SignedEntryChange) throws -> Data {
        let response = try ManagedScriptOnlineFixture.response(key: key, issued: start, revision: 14, recurring: false)
        return try ManagedScriptOnlineFixture.resigned(response, key: key) { change.apply(&$0, start) }
    }

    /// The decoding and verification every fetched policy passes before it can
    /// become the accepted head.
    private func verify(_ response: Data) throws {
        let publicKey = EffectivePolicyProtocolV2.encodeCanonicalBase64URL(key.publicKey.x963Representation)
        let trust = PolicyPinnedTrustV2(
            instanceId: "20000000-0000-4000-8000-000000000002",
            deviceId: "30000000-0000-4000-8000-000000000003",
            policyKeyEpoch: 7,
            policyRootPublicKey: publicKey,
            policyRootFingerprint: try EffectivePolicyProtocolV2.keyFingerprint(publicKey)
        )
        _ = try VerifiedPolicyStateCodec.makeLastKnownGood(
            pinnedTrust: trust, candidate: TolerantEffectivePolicyEnvelope.decode(response)
        )
    }
}

/// A change to the entries of an otherwise valid policy, given its issue time.
struct SignedEntryChange: Sendable, CustomTestStringConvertible {
    let testDescription: String
    let apply: @Sendable (inout [[String: Any]], UInt64) -> Void

    init(_ name: String, _ apply: @escaping @Sendable (inout [[String: Any]], UInt64) -> Void) {
        testDescription = name
        self.apply = apply
    }

    private static let bounds = ManagedScriptManifestLimits.pinned.admin
    private static let timeout = bounds.timeoutMilliseconds.upperBound
    private static let output = bounds.outputBytesPerStream.upperBound
    private static let interval = bounds.intervalSeconds.lowerBound
    private static let lifetime = ScriptAuthorityV3.maximumLifetimeSeconds

    static let refused: [SignedEntryChange] = [
        // An entry of the older contract has no expiry.
        SignedEntryChange("no expiry") { entries, _ in entries[0]["expiresAt"] = nil },
        expiry("expiry at issue", after: 0),
        expiry("expiry past the longest lifetime", after: lifetime + 1),
        SignedEntryChange("no context") { entries, _ in entries[0]["executionContext"] = nil },
        text("root context", "executionContext", "coordinator-root"),
        text("signed-in user context", "executionContext", "signed-in-user"),
        text("account override", "runAs", "fixture-account"),
        text("helper selection", "helper", "fixture-helper"),
        text("interpreter path", "interpreter", "/fixture/interpreter"),
        text("administrator entry with an attribute", "attribute", "fixture"),
        text("empty body", "body", ""),
        text("NUL in the body", "body", "a\u{0}b"),
        text("body over the bound in bytes only", "body", String(repeating: "\u{E9}", count: bounds.bodyBytes.upperBound / 2 + 1)),
        limits("no time", timeout: 0, output: output),
        limits("too much time", timeout: timeout + 1, output: output),
        limits("too much output", timeout: timeout, output: output + 1),
        schedule("interval too short", kind: "recurring", seconds: interval - 1),
        schedule("once with an interval", kind: "once", seconds: interval),
        count("too many entries", bounds.maximumScripts + 1),
        SignedEntryChange("empty list") { entries, _ in entries = [] },
        SignedEntryChange("repeated entry") { entries, _ in entries = [entries[0], entries[0]] },
    ]

    static let accepted: [SignedEntryChange] = [
        SignedEntryChange("unchanged") { _, _ in },
        expiry("longest lifetime", after: lifetime),
        text("largest body", "body", String(repeating: "a", count: bounds.bodyBytes.upperBound)),
        limits("largest limits", timeout: timeout, output: output),
        schedule("shortest interval", kind: "recurring", seconds: interval),
        count("most entries", bounds.maximumScripts),
    ]

    private static func text(_ name: String, _ member: String, _ value: String) -> SignedEntryChange {
        SignedEntryChange(name) { entries, _ in entries[0][member] = value }
    }

    private static func expiry(_ name: String, after seconds: UInt64) -> SignedEntryChange {
        SignedEntryChange(name) { entries, issued in entries[0]["expiresAt"] = issued + seconds }
    }

    private static func limits(_ name: String, timeout: UInt64, output: Int) -> SignedEntryChange {
        SignedEntryChange(name) { entries, _ in
            entries[0]["runLimits"] = ["timeoutMilliseconds": timeout, "outputBytesPerStream": output] as [String: Any]
        }
    }

    private static func schedule(_ name: String, kind: String, seconds: UInt64) -> SignedEntryChange {
        SignedEntryChange(name) { entries, _ in
            entries[0]["schedule"] = ["kind": kind, "intervalSeconds": seconds] as [String: Any]
        }
    }

    private static func count(_ name: String, _ total: Int) -> SignedEntryChange {
        SignedEntryChange(name) { entries, _ in
            let first = entries[0]
            entries = (1...total).map { index in
                var entry = first
                let identity = String(format: "10000000-0000-4000-8000-%012ld", index)
                entry["scriptId"] = identity
                entry["sourceId"] = identity
                return entry
            }
        }
    }
}
