import BrewMDMDiagnostics
import BrewMDMLogging
import BrewMDMProtocol
import Foundation
import Testing

@testable import BrewMDMDiagnostics

struct DarwinDiagnosticsLevelStoreTests {
    @Test("atomically persists a strictly-decodable diagnostics document")
    func persistsConfiguration() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let value = configuration()
        let store = DarwinDiagnosticsLevelStore(testDirectory: directory.path)
        try store.write(value)

        #expect(try store.read(now: value.issuedAt) == value)
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent(".diagnostics-levels.json.tmp").path))
    }

    @Test("missing, malformed, and expired files yield no level")
    func readerFailsQuietly() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DarwinDiagnosticsLevelStore(testDirectory: directory.path)
        #expect(try store.read(now: 1) == nil)
        try Data("not-json".utf8).write(to: directory.appendingPathComponent("diagnostics-levels.json"))
        #expect(try store.read(now: 1) == nil)
        try store.write(configuration())
        #expect(try store.read(now: 2_000) == nil)
    }

    @Test("a swapped temporary symlink cannot redirect the atomic write")
    func rejectsInjectedTemporarySymlink() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let outside = directory.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try Data("outside".utf8).write(to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }
        let store = DarwinDiagnosticsLevelStore(testDirectory: directory.path) {
            _ = symlink(outside.path, directory.appendingPathComponent(".diagnostics-levels.json.tmp").path)
        }

        #expect(throws: DarwinDiagnosticsLevelStoreError.persistenceFailure) {
            try store.write(configuration())
        }

        #expect(try Data(contentsOf: outside) == Data("outside".utf8))
        #expect(try store.read(now: 100) == nil)
    }

    @Test("unreadable and oversized files yield no level")
    func unreadableAndOversizedFilesFailQuietly() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let record = directory.appendingPathComponent("diagnostics-levels.json")
        let store = DarwinDiagnosticsLevelStore(testDirectory: directory.path)
        try Data("not-readable".utf8).write(to: record)
        #expect(chmod(record.path, 0) == 0)
        #expect(try store.read(now: 100) == nil)
        #expect(chmod(record.path, S_IRUSR | S_IWUSR) == 0)
        try Data(repeating: 0x61, count: Int(AgentDiagnosticsLimitsV1.outerIngressBytes) + 1).write(to: record)
        #expect(try store.read(now: 100) == nil)
    }

    @Test("removing the default leaves no cross-process record")
    func removalLeavesNoRecord() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DarwinDiagnosticsLevelStore(testDirectory: directory.path)
        try store.write(configuration())
        try store.remove()
        #expect(try store.read(now: 100) == nil)
    }

    @Test("a default refresh removes the distributed record")
    func defaultRefreshRemovesRecord() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DarwinDiagnosticsLevelStore(testDirectory: directory.path)
        try store.write(configuration())
        let defaultConfiguration = AgentDiagnosticsConfigurationV1(
            schemaId: AgentDiagnosticsConfigurationV1Constants.schemaId,
            protocolVersion: AgentDiagnosticsConfigurationV1Constants.protocolVersion,
            levels: .fallback,
            issuedAt: 100,
            expiresAt: 200
        )

        _ = DarwinDiagnosticsLevelRefresh(store: store, now: { 150 }).refresh {
            try JSONEncoder().encode(defaultConfiguration)
        }

        #expect(try store.read(now: 150) == nil)
    }

    @Test("each process applies only its own configured threshold")
    func componentLoggerUsesItsOwnThreshold() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DarwinDiagnosticsLevelStore(testDirectory: directory.path)
        try store.write(configuration())
        let recorder = LogRecorder()
        let containment = DarwinDiagnosticsLevelLogger(
            component: .containment, base: recorder, store: store, now: { 150 }
        )
        containment.record(.init(component: .containment, event: .containmentStarted))
        containment.record(.init(component: .containment, event: .rootHelperRequestRefused))

        #expect(recorder.records.map(\.event) == [.rootHelperRequestRefused])
    }

    @Test("a failed refresh retains a previously validated document until its absolute expiry")
    func failedRefreshRetainsUntilExpiry() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DarwinDiagnosticsLevelStore(testDirectory: directory.path)
        try store.write(configuration())
        let refresh = DarwinDiagnosticsLevelRefresh(store: store, now: { 150 })

        let observed = refresh.refresh { throw RefreshFailure.unavailable }

        #expect(observed == configuration())
        #expect(try store.read(now: 150) == configuration())
        #expect(try store.read(now: configuration().expiresAt) == nil)
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func configuration() -> AgentDiagnosticsConfigurationV1 {
        AgentDiagnosticsConfigurationV1(
            schemaId: AgentDiagnosticsConfigurationV1Constants.schemaId,
            protocolVersion: AgentDiagnosticsConfigurationV1Constants.protocolVersion,
            levels: AgentDiagnosticsLevelsV1(daemon: .debug, containment: .error, rootHelper: .info),
            issuedAt: 100,
            expiresAt: 200
        )
    }
}

private enum RefreshFailure: Error { case unavailable }

private final class LogRecorder: BrewMDMEndpointLogging, @unchecked Sendable {
    private(set) var records: [BrewMDMEndpointLogRecord] = []
    func record(_ record: BrewMDMEndpointLogRecord) { records.append(record) }
}
