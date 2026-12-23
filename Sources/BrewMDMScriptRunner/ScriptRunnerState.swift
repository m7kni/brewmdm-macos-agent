import BrewMDMProtocol
import CryptoKit
import Foundation

enum ScriptRunnerStateReading<Value: Sendable>: Sendable {
    case absent
    /// Damaged: it was read and makes no sense, or it is not a file of this job's.
    case unreadable
    /// Written by a newer version. Guessing at it could run a script twice.
    case unknownVersion
    case value(Value)
}

/// The runner's own records, in a directory that only root can write.
struct ScriptRunnerState: Sendable {
    /// A local guard, not a protocol bound.
    static let maximumBytes = 4 * 1024 * 1024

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

    /// Throws when the file cannot be read now. That says nothing about what is in it, so nobody may
    /// take it for damaged and write over it.
    func load<Value: Decodable & Sendable>(
        _ file: ScriptRunnerFileName, as type: Value.Type, version: Int
    ) throws -> ScriptRunnerStateReading<Value> {
        do {
            guard let data = try directory.read(
                file.name, maximumBytes: Self.maximumBytes, owner: owner.userID
            ) else { return .absent }
            guard try JSONDecoder().decode(Version.self, from: data).schemaVersion == version else {
                return .unknownVersion
            }
            return .value(try JSONDecoder().decode(type, from: data))
        } catch ScriptRunnerFileError.unavailable {
            throw ScriptRunnerFileError.unavailable
        } catch {
            return .unreadable
        }
    }

    func save(_ value: some Encodable, as file: ScriptRunnerFileName) throws {
        let data = try Self.encode(value)
        // `load` would refuse it, and this Mac would forget what it ran.
        guard data.count <= Self.maximumBytes else { throw ScriptRunnerFileError.unavailable }
        try directory.replace(file, with: data, owner: owner, mode: 0o600)
    }

    func remove(_ file: ScriptRunnerFileName) throws {
        try directory.remove(file.name)
        try directory.remove(file.temporaryName)
    }
}
