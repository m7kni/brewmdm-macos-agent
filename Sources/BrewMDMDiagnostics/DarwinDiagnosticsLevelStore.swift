import BrewMDMProtocol
import Darwin
import Foundation

/// The only cross-process diagnostics surface.  Its value is strictly bounded
/// protocol JSON; it is never a source of commands, paths, or authority.
public final class DarwinDiagnosticsLevelStore: @unchecked Sendable {
    private static let recordName = "diagnostics-levels.json"
    private static let temporaryName = ".diagnostics-levels.json.tmp"
    private let directory: String

    public init() { directory = "/private/var/db/brewmdm" }

    public init(testDirectory: String) { directory = testDirectory }

    /// Publishes only after the complete temp file has been synced and renamed.
    /// `openat` keeps both names beneath the service-account directory and
    /// `O_NOFOLLOW_ANY` prevents a symlink replacement from redirecting writes.
    public func write(_ configuration: AgentDiagnosticsConfigurationV1) throws {
        guard AgentDiagnosticsProtocolV1.valid(configuration) else { throw DarwinDiagnosticsLevelStoreError.persistenceFailure }
        let bytes = try JSONEncoder().encode(configuration)
        guard bytes.count <= AgentDiagnosticsLimitsV1.outerIngressBytes else { throw DarwinDiagnosticsLevelStoreError.persistenceFailure }
        let directoryFD = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directoryFD >= 0 else { throw DarwinDiagnosticsLevelStoreError.persistenceFailure }
        defer { _ = close(directoryFD) }
        _ = unlinkat(directoryFD, Self.temporaryName, 0)
        let fileFD = openat(directoryFD, Self.temporaryName, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW | O_RESOLVE_BENEATH, S_IRUSR | S_IWUSR)
        guard fileFD >= 0 else { throw DarwinDiagnosticsLevelStoreError.persistenceFailure }
        var committed = false
        defer { _ = close(fileFD); if !committed { _ = unlinkat(directoryFD, Self.temporaryName, 0) } }
        guard fchmod(fileFD, S_IRUSR | S_IWUSR) == 0 else { throw DarwinDiagnosticsLevelStoreError.persistenceFailure }
        try bytes.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(fileFD, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                guard written > 0 else { throw DarwinDiagnosticsLevelStoreError.persistenceFailure }
                offset += written
            }
        }
        // macOS does not guarantee that fsync accepts a directory descriptor.
        // The durable pre-commit point is the fully written, synced temp file;
        // rename is then the visibility commit point.  A directory sync is
        // best effort after that point, just as in the policy trust store.
        guard fsync(fileFD) == 0,
              renameat(directoryFD, Self.temporaryName, directoryFD, Self.recordName) == 0
        else { throw DarwinDiagnosticsLevelStoreError.persistenceFailure }
        committed = true
        _ = fsync(directoryFD)
    }

    /// Any bad reader input is deliberately indistinguishable from absence.
    public func read(now: UInt64) throws -> AgentDiagnosticsConfigurationV1? {
        let url = URL(fileURLWithPath: directory).appendingPathComponent(Self.recordName)
        guard let bytes = try? Data(contentsOf: url), bytes.count <= AgentDiagnosticsLimitsV1.outerIngressBytes,
              let value = try? AgentDiagnosticsProtocolV1.decodeConfiguration(bytes),
              !AgentDiagnosticsProtocolV1.expired(value, now: now)
        else { return nil }
        return value
    }

    public func remove() throws {
        let directoryFD = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directoryFD >= 0 else { throw DarwinDiagnosticsLevelStoreError.persistenceFailure }
        defer { _ = close(directoryFD) }
        guard unlinkat(directoryFD, Self.recordName, 0) == 0 || errno == ENOENT else { throw DarwinDiagnosticsLevelStoreError.persistenceFailure }
    }
}

public enum DarwinDiagnosticsLevelStoreError: Error, Equatable, Sendable { case persistenceFailure }
