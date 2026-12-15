import BrewMDMProtocol
import CryptoKit
import Darwin
import Foundation

/// Persists only a strictly decoded, closed-vocabulary configuration. The
/// replacement is fully synced before rename, so every Homebrew invocation
/// observes either the prior complete configuration or the successor.
public final class DarwinHomebrewConfigurationStore: Sendable {
    private static let recordName = "brew-configuration.v1.json"
    private static let temporaryName = ".brew-configuration.v1.json.tmp"
    private let directory: String

    public init() {
        directory = "/private/var/db/brewmdm"
    }

    public init(testDirectory: String) {
        directory = testDirectory
    }

    /// Validates before touching disk. A rejected document leaves the current
    /// effective configuration unchanged.
    public func apply(_ document: Data) throws {
        let configuration: BrewConfigurationV1
        do {
            configuration = try HomebrewConfigurationCodec.decode(document)
            _ = try HomebrewConfigurationCodec.encode(configuration)
        } catch {
            throw HomebrewConfigurationStoreError.rejected
        }
        let canonical: Data
        do {
            canonical = try HomebrewConfigurationCodec.encode(configuration)
        } catch {
            throw HomebrewConfigurationStoreError.rejected
        }
        guard canonical.count <= BrewConfigurationLimitsV1.outerIngressBytes else {
            throw HomebrewConfigurationStoreError.rejected
        }
        try persist(canonical)
    }

    /// The independent receipt checks the selected immutable revision and its
    /// exact canonical byte digest. No disk write precedes successful receipt.
    func applyPublicProxy(
        _ bytes: Data, verify: (UInt64, String) async throws -> Void
    ) async throws {
        guard let document = try? HomebrewConfigurationCodec.decodeCanonicalV3(bytes) else {
            throw HomebrewConfigurationStoreError.rejected
        }
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        try await verify(document.revision, digest)
        try Task.checkCancellation()
        try persist(bytes)
    }

    /// Corrupt or absent persisted input is deliberately the default.
    public func effective() throws -> HomebrewConfigurationDocument? {
        guard let bytes = try readBytes() else { return nil }
        return try? HomebrewConfigurationCodec.decodeStored(bytes)
    }

    /// Projects the non-network settings over the supplied baseline. Only the
    /// public launch boundary may project the separate proxy block.
    public func environment(over baseline: [String: String]) throws -> [String: String] {
        try launchConfiguration(over: baseline).environment
    }

    func launchConfiguration(over baseline: [String: String]) throws -> (
        environment: [String: String], proxy: BrewConfigurationProxyV3?
    ) {
        guard let configuration = try effective() else { return (baseline, nil) }
        let proxy: BrewConfigurationProxyV3?
        if case .publicProxy(let document) = configuration { proxy = document.proxy } else { proxy = nil }
        return (HomebrewConfigurationEnvironment.applying(configuration.settings, to: baseline), proxy)
    }

    /// The managed settings alone, as they reach a brew child.
    package func managedEnvironment() throws -> [String: String] {
        try environment(over: [:])
    }

    private func persist(_ bytes: Data) throws {
        let directoryFD = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directoryFD >= 0 else { throw HomebrewConfigurationStoreError.persistenceFailure }
        defer { _ = close(directoryFD) }
        _ = unlinkat(directoryFD, Self.temporaryName, 0)
        let fileFD = openat(
            directoryFD, Self.temporaryName,
            O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW | O_RESOLVE_BENEATH,
            S_IRUSR | S_IWUSR
        )
        guard fileFD >= 0 else { throw HomebrewConfigurationStoreError.persistenceFailure }
        var published = false
        defer {
            _ = close(fileFD)
            if !published { _ = unlinkat(directoryFD, Self.temporaryName, 0) }
        }
        guard fchmod(fileFD, S_IRUSR | S_IWUSR) == 0 else {
            throw HomebrewConfigurationStoreError.persistenceFailure
        }
        try bytes.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(fileFD, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                guard written > 0 else { throw HomebrewConfigurationStoreError.persistenceFailure }
                offset += written
            }
        }
        guard fsync(fileFD) == 0,
              renameat(directoryFD, Self.temporaryName, directoryFD, Self.recordName) == 0
        else { throw HomebrewConfigurationStoreError.persistenceFailure }
        published = true
        _ = fsync(directoryFD)
    }

    private func readBytes() throws -> Data? {
        let directoryFD = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directoryFD >= 0 else { return nil }
        defer { _ = close(directoryFD) }
        let fileFD = openat(
            directoryFD, Self.recordName,
            O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW | O_RESOLVE_BENEATH
        )
        guard fileFD >= 0 else { return nil }
        defer { _ = close(fileFD) }
        var status = stat()
        guard fstat(fileFD, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG,
              status.st_size > 0, status.st_size <= BrewConfigurationLimitsV1.outerIngressBytes
        else { return nil }
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: Int(BrewConfigurationLimitsV1.outerIngressBytes))
        while true {
            let count = Darwin.read(fileFD, &buffer, buffer.count)
            guard count >= 0 else { return nil }
            if count == 0 { break }
            guard bytes.count <= Int(BrewConfigurationLimitsV1.outerIngressBytes) - count else { return nil }
            bytes.append(buffer, count: count)
        }
        return bytes
    }
}

extension DarwinHomebrewConfigurationStore: HomebrewManagedConfigurationReading {}

public enum HomebrewConfigurationStoreError: Error, Equatable, Sendable {
    case rejected
    case persistenceFailure
}
