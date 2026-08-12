import BrewMDMProtocol
import BrewMDMLogging
import Darwin
import Foundation

/// The only cross-process diagnostics surface.  Its value is strictly bounded
/// protocol JSON; it is never a source of commands, paths, or authority.
public final class DarwinDiagnosticsLevelStore: @unchecked Sendable {
    private static let recordName = "diagnostics-levels.json"
    private static let temporaryName = ".diagnostics-levels.json.tmp"
    private let directory: String
    private let beforeTemporaryOpen: @Sendable () -> Void

    public init() {
        directory = "/private/var/db/brewmdm"
        beforeTemporaryOpen = {}
    }

    public init(testDirectory: String) {
        directory = testDirectory
        beforeTemporaryOpen = {}
    }

    init(testDirectory: String, beforeTemporaryOpen: @escaping @Sendable () -> Void) {
        directory = testDirectory
        self.beforeTemporaryOpen = beforeTemporaryOpen
    }

    /// Publishes only after the complete temp file has been synced and renamed.
    /// `openat` keeps both names beneath the service-account directory and
    /// final-component `O_NOFOLLOW` prevents a symlink replacement from
    /// redirecting writes. (macOS 14 rejects `O_NOFOLLOW_ANY` for a fresh
    /// directory, so do not replace this with that flag.)
    public func write(_ configuration: AgentDiagnosticsConfigurationV1) throws {
        guard AgentDiagnosticsProtocolV1.valid(configuration) else { throw DarwinDiagnosticsLevelStoreError.persistenceFailure }
        let bytes = try JSONEncoder().encode(configuration)
        guard bytes.count <= AgentDiagnosticsLimitsV1.outerIngressBytes else { throw DarwinDiagnosticsLevelStoreError.persistenceFailure }
        let directoryFD = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directoryFD >= 0 else { throw DarwinDiagnosticsLevelStoreError.persistenceFailure }
        defer { _ = close(directoryFD) }
        _ = unlinkat(directoryFD, Self.temporaryName, 0)
        beforeTemporaryOpen()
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
        let directoryFD = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directoryFD >= 0 else { return nil }
        defer { _ = close(directoryFD) }
        let fileFD = openat(directoryFD, Self.recordName, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW | O_RESOLVE_BENEATH)
        guard fileFD >= 0 else { return nil }
        defer { _ = close(fileFD) }
        var status = stat()
        guard fstat(fileFD, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG,
              status.st_size > 0, status.st_size <= AgentDiagnosticsLimitsV1.outerIngressBytes
        else { return nil }
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: Int(AgentDiagnosticsLimitsV1.outerIngressBytes))
        while true {
            let count = Darwin.read(fileFD, &buffer, buffer.count)
            guard count >= 0 else { return nil }
            if count == 0 { break }
            guard bytes.count <= Int(AgentDiagnosticsLimitsV1.outerIngressBytes) - count else { return nil }
            bytes.append(buffer, count: count)
        }
        guard bytes.count <= AgentDiagnosticsLimitsV1.outerIngressBytes,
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

/// A previously validated document remains effective through refresh failure
/// until its absolute expiry. With no live document, every reader falls back to
/// the source default.
package struct DarwinDiagnosticsLevelRefresh: Sendable {
    private let store: DarwinDiagnosticsLevelStore
    private let now: @Sendable () -> UInt64

    package init(store: DarwinDiagnosticsLevelStore, now: @escaping @Sendable () -> UInt64) {
        self.store = store
        self.now = now
    }

    package func refresh(_ fetch: () throws -> Data) -> AgentDiagnosticsConfigurationV1? {
        do {
            let configuration = try AgentDiagnosticsProtocolV1.decodeConfiguration(fetch())
            if AgentDiagnosticsProtocolV1.effectiveLevels(configuration, now: now()) == .fallback {
                try store.remove()
            } else {
                try store.write(configuration)
            }
        } catch {
            // The store re-validates and evaluates absolute expiry on every
            // read. A failed refresh cannot extend the document or replace it.
        }
        return try? store.read(now: now())
    }
}

/// Filters only closed-vocabulary records. The file never supplies a path,
/// command, or authority; it selects the floor for this component alone.
package struct DarwinDiagnosticsLevelLogger: BrewMDMEndpointLogging, Sendable {
    private let component: BrewMDMEndpointLogComponent
    private let base: any BrewMDMEndpointLogging
    private let store: DarwinDiagnosticsLevelStore
    private let now: @Sendable () -> UInt64

    package init(
        component: BrewMDMEndpointLogComponent,
        base: any BrewMDMEndpointLogging,
        store: DarwinDiagnosticsLevelStore = DarwinDiagnosticsLevelStore(),
        now: @escaping @Sendable () -> UInt64
    ) {
        self.component = component
        self.base = base
        self.store = store
        self.now = now
    }

    package func record(_ record: BrewMDMEndpointLogRecord) {
        guard record.component == component else { return }
        let levels = (try? store.read(now: now()))?.levels ?? .fallback
        let floor: AgentDiagnosticsLevelV1 = switch component {
        case .daemon: levels.daemon
        case .containment: levels.containment
        case .rootHelper: levels.rootHelper
        }
        guard permits(record.level, at: floor) else { return }
        base.record(record)
    }

    private func permits(_ event: BrewMDMEndpointLogLevel, at floor: AgentDiagnosticsLevelV1) -> Bool {
        switch (floor, event) {
        case (.error, .error),
             (.info, .error), (.info, .info),
             (.debug, .error), (.debug, .info), (.debug, .debug):
            true
        default:
            false
        }
    }
}
