import BrewMDMProtocol
import CryptoKit
import Foundation

enum ScriptRunnerStateReading<Value: Sendable>: Sendable {
    case absent
    case unreadable
    /// Written by a newer version. Guessing at it could run a script twice.
    case unknownVersion
    case value(Value)
}

/// The runner's own records, in a directory that only root can write.
struct ScriptRunnerState: Sendable {
    /// A local guard, not a protocol bound.
    private static let maximumBytes = 4 * 1024 * 1024

    let directory: ScriptRunnerDirectory
    let owner: ScriptRunnerOwner

    private struct Version: Decodable {
        let schemaVersion: Int
    }

    static func encode(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    func load<Value: Decodable & Sendable>(
        _ file: ScriptRunnerFileName, as type: Value.Type, version: Int
    ) -> ScriptRunnerStateReading<Value> {
        do {
            guard let data = try directory.read(
                file.name, maximumBytes: Self.maximumBytes, owner: owner.userID
            ) else { return .absent }
            guard try JSONDecoder().decode(Version.self, from: data).schemaVersion == version else {
                return .unknownVersion
            }
            return .value(try JSONDecoder().decode(type, from: data))
        } catch {
            return .unreadable
        }
    }

    func save(_ value: some Encodable, as file: ScriptRunnerFileName) throws {
        try directory.replace(file, with: try Self.encode(value), owner: owner, mode: 0o600)
    }

    func remove(_ file: ScriptRunnerFileName) throws {
        try directory.remove(file.name)
        try directory.remove(file.temporaryName)
    }
}

/// What this Mac has accepted from one server.
struct ScriptRunnerHistory: Codable, Equatable, Sendable {
    static let currentVersion = 1

    let schemaVersion: Int
    let instanceId: String
    /// No document issued before this is accepted again.
    var issuedAtFloor: UInt64
    /// Names the newest accepted document. Nil in a new history, which accepts only later ones.
    var payloadDigest: String?

    /// A new history starts at the present moment, so a document saved before a reinstall
    /// cannot run again.
    init(instanceId: String, nowMilliseconds: UInt64) {
        schemaVersion = Self.currentVersion
        self.instanceId = instanceId
        issuedAtFloor = nowMilliseconds
        payloadDigest = nil
    }

    func admits(issuedAt: UInt64, digest: String) -> Bool {
        issuedAt > issuedAtFloor || (issuedAt == issuedAtFloor && payloadDigest == digest)
    }

    /// The clock is behind the newest accepted document by more than the protocol allows.
    func clockIsBehind(nowMilliseconds: UInt64) -> Bool {
        issuedAtFloor > nowMilliseconds
            && issuedAtFloor - nowMilliseconds > ScriptWorkLimitsV1.futureSkewMilliseconds
    }
}
