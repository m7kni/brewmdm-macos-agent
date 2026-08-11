import BrewMDMProtocol
import Foundation
import Testing
@testable import BrewMDMMacOSProcess

@Test("configuration projection is atomic and only admits the compiled vocabulary")
func configurationProjectionIsAtomic() throws {
    let original = ["HOMEBREW_NO_ANALYTICS": "1", "PATH": "/usr/bin"]
    let valid = BrewConfigurationV1(
        hashRevision: BrewConfigurationV1Constants.hashRevision,
        revision: 7,
        issuedAt: "2026-08-11T12:00:00Z",
        settings: [
            .init(name: "HOMEBREW_NO_ANALYTICS", value: .bool(false)),
            .init(name: "HOMEBREW_DOWNLOAD_CONCURRENCY", value: .integer(4)),
        ]
    )
    let bytes = try BrewConfigurationProtocolV1.encode(valid)
    let applied = try HomebrewConfigurationEnvironment.applying(bytes, to: original)
    #expect(applied["HOMEBREW_NO_ANALYTICS"] == "0")
    #expect(applied["HOMEBREW_DOWNLOAD_CONCURRENCY"] == "4")
    #expect(applied["PATH"] == "/usr/bin")

    let invalid = Data("{\"hashRevision\":\"brewmdm.brew-configuration/v1\",\"revision\":8,\"issuedAt\":\"2026-08-11T12:00:00Z\",\"settings\":[{\"name\":\"HOMEBREW_BOTTLE_DOMAIN\",\"value\":true}]}".utf8)
    #expect(throws: HomebrewConfigurationEnvironment.Error.rejected) {
        try HomebrewConfigurationEnvironment.applying(invalid, to: original)
    }
    #expect(original == ["HOMEBREW_NO_ANALYTICS": "1", "PATH": "/usr/bin"])
}

@Test("configuration survives restart and projects into a fresh process environment")
func configurationPersistsAndProjectsAfterRestart() throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let configuration = BrewConfigurationV1(
        hashRevision: BrewConfigurationV1Constants.hashRevision,
        revision: 8,
        issuedAt: "2026-08-11T12:01:00Z",
        settings: [.init(name: "HOMEBREW_VERBOSE", value: .bool(true))]
    )
    let bytes = try BrewConfigurationProtocolV1.encode(configuration)
    let initial = DarwinHomebrewConfigurationStore(testDirectory: directory.path)

    try initial.apply(bytes)

    let restarted = DarwinHomebrewConfigurationStore(testDirectory: directory.path)
    #expect(try restarted.effective() == configuration)
    #expect(try restarted.environment(over: ["PATH": "/usr/bin"])["HOMEBREW_VERBOSE"] == "1")
}

@Test("acknowledges receipt only after persistence and reports the effective document")
func configurationSynchronizerAcknowledgesAndReportsEffectiveState() async throws {
    let directory = try makeConfigurationDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let configuration = configuration(revision: 9)
    let bytes = try BrewConfigurationProtocolV1.encode(configuration)
    let recorder = ConfigurationSyncRecorder()
    let synchronizer = HomebrewConfigurationSynchronizer(
        store: DarwinHomebrewConfigurationStore(testDirectory: directory.path)
    )

    try await synchronizer.synchronize(
        fetch: { bytes },
        acknowledge: { revision, digest in await recorder.acknowledge(revision, digest) },
        reportEffective: { await recorder.report($0) }
    )

    let acknowledgements = await recorder.acknowledgements
    let effective = await recorder.effective
    #expect(acknowledgements.count == 1)
    #expect(acknowledgements.first?.0 == configuration.revision)
    #expect(acknowledgements.first?.1.count == 64)
    #expect(effective == [configuration])
}

private func makeConfigurationDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

private func configuration(revision: UInt64) -> BrewConfigurationV1 {
    BrewConfigurationV1(
        hashRevision: BrewConfigurationV1Constants.hashRevision,
        revision: revision,
        issuedAt: "2026-08-11T12:01:00Z",
        settings: [.init(name: "HOMEBREW_VERBOSE", value: .bool(true))]
    )
}

private actor ConfigurationSyncRecorder {
    private(set) var acknowledgements: [(UInt64, String)] = []
    private(set) var effective: [BrewConfigurationV1] = []
    func acknowledge(_ revision: UInt64, _ digest: String) { acknowledgements.append((revision, digest)) }
    func report(_ configuration: BrewConfigurationV1) { effective.append(configuration) }
}
