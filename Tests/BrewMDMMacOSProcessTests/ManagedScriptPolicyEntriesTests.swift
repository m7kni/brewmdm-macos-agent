import BrewMDMProtocol
import Foundation
import Testing

@testable import BrewMDMMacOSProcess

@Suite("managed script policy entries")
struct ManagedScriptPolicyEntriesTests {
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

    @Test("the protocol's context vectors decode with each context exactly as signed")
    func decodesContextVectors() throws {
        let scripts = try ManagedScriptPolicyEntries.decode(validEntries(), limits: managedScriptManifestLimits())

        #expect(scripts.map(\.identity) == [
            "10000000-0000-4000-8000-000000000001", "10000000-0000-4000-8000-000000000002",
            "10000000-0000-4000-8000-000000000003",
        ])
        #expect(scripts.map(\.executionContext) == [.coordinatorRoot, .daemonNonRoot, .signedInUser])
        #expect(scripts.map(\.purpose) == [
            .admin,
            .attribute(ManagedScriptAttributeBinding(
                definitionId: "20000000-0000-4000-8000-000000000001", valueType: .boolean
            )),
            .admin,
        ])
        #expect(scripts.map(\.interpreter) == [.zsh, .bash, .zsh])
        #expect(scripts.map(\.schedule) == [.once, .every(seconds: 3600), .once])
        #expect(scripts.map(\.revision) == [8, 2, 1])
        #expect(scripts[0].runLimits == ManagedScriptRunLimits(timeoutMilliseconds: 1000, outputBytesPerStream: 128))
        #expect(scripts[0].body == "# Inert fixture: administrator default")
    }

    @Test("a context or override the protocol refuses refuses the whole list", arguments: ManagedScriptEntryMutation.protocolCases)
    func refusesProtocolContextCases(mutation: ManagedScriptEntryMutation) throws {
        var entries = try validEntries()
        entries[mutation.entry] = mutation.apply(to: entries[mutation.entry])

        #expect(throws: ManagedScriptPolicyError.invalidEntry) {
            try ManagedScriptPolicyEntries.decode(entries, limits: managedScriptManifestLimits())
        }
    }

    @Test("an empty, unsorted or repeated list is refused, never repaired")
    func refusesListOrder() throws {
        let entries = try validEntries()
        let limits = try managedScriptManifestLimits()
        let candidates: [[Any]] = [[], [entries[1], entries[0]], [entries[0], entries[0]]]
        for candidate in candidates {
            #expect(throws: ManagedScriptPolicyError.invalidEntry) {
                try ManagedScriptPolicyEntries.decode(candidate, limits: limits)
            }
        }
    }

    @Test("the body bound counts UTF-8 bytes, not characters, and a NUL is refused")
    func bodyBoundCountsBytes() throws {
        let limits = try managedScriptManifestLimits()
        let maximum = limits.admin.bodyBytes.upperBound
        let atBound = String(repeating: "a", count: maximum)
        let overInBytes = String(repeating: "\u{E9}", count: maximum / 2 + 1)
        #expect(overInBytes.count <= maximum)

        #expect(try ManagedScriptPolicyEntries.decode([adminEntry(1, body: atBound)], limits: limits).count == 1)
        for body in [overInBytes, "a\u{0}b", ""] {
            #expect(throws: ManagedScriptPolicyError.invalidEntry) {
                try ManagedScriptPolicyEntries.decode([adminEntry(1, body: body)], limits: limits)
            }
        }
    }

    @Test("schedule and run limits are held to the manifest for the script's purpose")
    func holdsRunBoundsToManifest() throws {
        let limits = try managedScriptManifestLimits()
        let bounds = limits.admin
        let accepted: [[String: Any]] = [
            adminEntry(1, schedule: recurring(bounds.intervalSeconds.lowerBound)),
            adminEntry(1, runLimits: runLimits(bounds.timeoutMilliseconds.upperBound, bounds.outputBytesPerStream.upperBound)),
        ]
        let refused: [[String: Any]] = [
            adminEntry(1, schedule: recurring(bounds.intervalSeconds.lowerBound - 1)),
            adminEntry(1, schedule: ["kind": "once", "intervalSeconds": 3600]),
            adminEntry(1, schedule: ["kind": "recurring"]),
            adminEntry(1, runLimits: runLimits(bounds.timeoutMilliseconds.upperBound + 1, 128)),
            adminEntry(1, runLimits: runLimits(1000, bounds.outputBytesPerStream.upperBound + 1)),
            adminEntry(1, runLimits: runLimits(0, 128)),
        ]
        for entry in accepted {
            #expect(try ManagedScriptPolicyEntries.decode([entry], limits: limits).count == 1)
        }
        for entry in refused {
            #expect(throws: ManagedScriptPolicyError.invalidEntry) {
                try ManagedScriptPolicyEntries.decode([entry], limits: limits)
            }
        }
    }

    @Test("more administrator scripts than the manifest allows are refused")
    func refusesTooManyScripts() throws {
        let limits = try managedScriptManifestLimits()
        let allowed = (1...limits.admin.maximumScripts).map { adminEntry($0) }

        #expect(try ManagedScriptPolicyEntries.decode(allowed, limits: limits).count == allowed.count)
        #expect(throws: ManagedScriptPolicyError.invalidEntry) {
            try ManagedScriptPolicyEntries.decode(allowed + [adminEntry(limits.admin.maximumScripts + 1)], limits: limits)
        }
    }
}

/// One refused case from the protocol's `vectors/invalid/managed-script-contexts-v2.json`
/// (protocol 0496f023): the entry it changes and the member it sets or removes.
struct ManagedScriptEntryMutation: Sendable, CustomTestStringConvertible {
    enum Value: Sendable {
        case text(String)
        case number(Int)
    }

    let id: String
    let entry: Int
    let key: String
    let value: Value?

    var testDescription: String { id }

    func apply(to original: Any) -> Any {
        guard var object = original as? [String: Any] else { return original }
        switch value {
        case .text(let text): object[key] = text
        case .number(let number): object[key] = number
        case nil: object[key] = nil
        }
        return object
    }

    /// Entry 0 is the administrator default, 1 the attribute and 2 the signed-in user.
    static let protocolCases: [ManagedScriptEntryMutation] = [
        ManagedScriptEntryMutation(id: "missing-context-has-no-implicit-authority", entry: 0, key: "executionContext", value: nil),
        ManagedScriptEntryMutation(id: "unsupported-root-mode", entry: 0, key: "executionContext", value: .text("root")),
        ManagedScriptEntryMutation(
            id: "no-admin-service-account-fallback", entry: 2, key: "executionContext", value: .text("daemon-non-root")
        ),
        ManagedScriptEntryMutation(id: "no-uid-override", entry: 2, key: "uid", value: .number(0)),
        ManagedScriptEntryMutation(id: "no-account-override", entry: 2, key: "runAs", value: .text("fixture-account")),
        ManagedScriptEntryMutation(id: "no-helper-selection", entry: 0, key: "helper", value: .text("fixture-helper")),
        ManagedScriptEntryMutation(id: "no-attribute-root", entry: 1, key: "executionContext", value: .text("coordinator-root")),
        ManagedScriptEntryMutation(
            id: "no-attribute-user-selection", entry: 1, key: "executionContext", value: .text("signed-in-user")
        ),
        ManagedScriptEntryMutation(id: "interpreter-path", entry: 0, key: "interpreter", value: .text("/fixture/interpreter")),
        ManagedScriptEntryMutation(id: "admin-with-attribute", entry: 0, key: "attribute", value: .text("fixture")),
    ]
}

/// The entries of the protocol's `vectors/valid/managed-script-contexts-v2.json`
/// (protocol 0496f023) in script order. The pinned protocol predates that file.
private func validEntries() throws -> [Any] {
    let text = """
    [
      {"scriptId": "10000000-0000-4000-8000-000000000001", "scriptRevision": 8, "purpose": "admin",
       "interpreter": "zsh", "executionContext": "coordinator-root",
       "body": "# Inert fixture: administrator default", "schedule": {"kind": "once"},
       "runLimits": {"timeoutMilliseconds": 1000, "outputBytesPerStream": 128}},
      {"scriptId": "10000000-0000-4000-8000-000000000002", "scriptRevision": 2, "purpose": "attribute",
       "interpreter": "bash", "executionContext": "daemon-non-root", "body": "# Inert fixture: attribute",
       "schedule": {"kind": "recurring", "intervalSeconds": 3600},
       "runLimits": {"timeoutMilliseconds": 1000, "outputBytesPerStream": 128},
       "attribute": {"definitionId": "20000000-0000-4000-8000-000000000001", "valueType": "boolean"}},
      {"scriptId": "10000000-0000-4000-8000-000000000003", "scriptRevision": 1, "purpose": "admin",
       "interpreter": "zsh", "executionContext": "signed-in-user", "body": "# Inert fixture: signed-in user",
       "schedule": {"kind": "once"}, "runLimits": {"timeoutMilliseconds": 1000, "outputBytesPerStream": 128}}
    ]
    """
    return try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [Any])
}

private func adminEntry(
    _ index: Int,
    body: String = "exit 0",
    schedule: [String: Any] = ["kind": "once"],
    runLimits: [String: Any] = ["timeoutMilliseconds": 1000, "outputBytesPerStream": 128]
) -> [String: Any] {
    [
        "scriptId": String(format: "10000000-0000-4000-8000-%012ld", index),
        "scriptRevision": 1,
        "purpose": "admin",
        "interpreter": "zsh",
        "executionContext": "coordinator-root",
        "body": body,
        "schedule": schedule,
        "runLimits": runLimits,
    ]
}

private func recurring(_ seconds: UInt64) -> [String: Any] {
    ["kind": "recurring", "intervalSeconds": seconds]
}

private func runLimits(_ timeout: UInt64, _ output: Int) -> [String: Any] {
    ["timeoutMilliseconds": timeout, "outputBytesPerStream": output]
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
