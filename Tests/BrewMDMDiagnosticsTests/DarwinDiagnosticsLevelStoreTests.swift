import BrewMDMDiagnostics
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
