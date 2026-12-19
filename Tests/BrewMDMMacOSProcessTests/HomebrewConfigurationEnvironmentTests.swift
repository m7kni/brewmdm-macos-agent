import BrewMDMProtocol
import CryptoKit
import Foundation
import Testing
@testable import BrewMDMMacOSProcess

@Test("unconfigured revision zero retains the runner's fresh safety environment")
func unconfiguredRevisionZeroRetainsFreshSafetyEnvironment() throws {
    let baseline = runnerBaseline()
    let unconfigured = BrewConfigurationV1(
        hashRevision: BrewConfigurationV1Constants.hashRevision,
        revision: 0,
        issuedAt: "1970-01-01T00:00:00Z",
        settings: []
    )

    let bytes = try BrewConfigurationProtocolV1.encode(unconfigured)
    let applied = try HomebrewConfigurationEnvironment.applying(bytes, to: baseline)

    #expect(applied == baseline)
}

@Test("a later revision removing an override returns to the fresh runner baseline")
func removedOverrideReturnsToFreshRunnerBaseline() throws {
    let directory = try makeConfigurationDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = DarwinHomebrewConfigurationStore(testDirectory: directory.path)
    let baseline = runnerBaseline()
    let override = BrewConfigurationV1(
        hashRevision: BrewConfigurationV1Constants.hashRevision,
        revision: 1,
        issuedAt: "2026-08-12T16:00:00Z",
        settings: [.init(name: "HOMEBREW_NO_AUTO_UPDATE", value: .bool(false))]
    )
    let removedOverride = BrewConfigurationV1(
        hashRevision: BrewConfigurationV1Constants.hashRevision,
        revision: 2,
        issuedAt: "2026-08-12T16:01:00Z",
        settings: []
    )

    try store.apply(BrewConfigurationProtocolV1.encode(override))
    #expect(try store.environment(over: baseline)["HOMEBREW_NO_AUTO_UPDATE"] == "0")

    try store.apply(BrewConfigurationProtocolV1.encode(removedOverride))
    #expect(try store.environment(over: baseline) == baseline)
}

@Test("explicit configuration replaces runner safety values including false")
func explicitConfigurationReplacesRunnerSafetyValuesIncludingFalse() throws {
    let baseline = runnerBaseline()
    let configuration = BrewConfigurationV1(
        hashRevision: BrewConfigurationV1Constants.hashRevision,
        revision: 1,
        issuedAt: "2026-08-12T16:00:00Z",
        settings: [
            .init(name: "HOMEBREW_NO_AUTO_UPDATE", value: .bool(false)),
            .init(name: "HOMEBREW_AUTO_UPDATE_SECS", value: .integer(300)),
        ]
    )

    let applied = try HomebrewConfigurationEnvironment.applying(
        BrewConfigurationProtocolV1.encode(configuration),
        to: baseline
    )

    #expect(applied["HOMEBREW_NO_AUTO_UPDATE"] == "0")
    #expect(applied["HOMEBREW_AUTO_UPDATE_SECS"] == "300")
    #expect(applied["HOMEBREW_NO_ANALYTICS"] == "1")
    #expect(applied["HOMEBREW_NO_INSTALL_CLEANUP"] == "1")
}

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
    #expect(try restarted.effective() == .legacy(configuration))
    #expect(try restarted.environment(over: ["PATH": "/usr/bin"])["HOMEBREW_VERBOSE"] == "1")
}

@Test("package execution retains explicit persistent cache and log paths")
func packageExecutionRetainsPersistentCacheAndLogPaths() {
    let environment = HomebrewProcessEnvironment.packageExecutionProtected(
        accountName: "agent-user",
        serviceHomeDirectory: "/private/var/db/brewmdm",
        executionHomeDirectory: "/private/var/db/brewmdm/package-homes/unique",
        temporaryDirectory: "/private/tmp/brewmdm/"
    )

    #expect(environment["HOME"] == "/private/var/db/brewmdm/package-homes/unique")
    #expect(environment["HOMEBREW_USER_CONFIG_HOME"] == "/private/var/db/brewmdm/package-homes/unique")
    #expect(environment["HOMEBREW_CACHE"] == "/private/var/db/brewmdm/Library/Caches/Homebrew")
    #expect(environment["HOMEBREW_LOGS"] == "/private/var/db/brewmdm/Library/Logs/Homebrew")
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

@Test("a v2 attestation document is persisted, projected into the child environment and reported as v2")
func v2AttestationDocumentSurvivesStoreAndSynchronizer() async throws {
    let directory = try makeConfigurationDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let document = BrewConfigurationV2(
        hashRevision: BrewConfigurationV2Constants.hashRevision,
        revision: 11,
        issuedAt: "2026-11-28T12:00:00Z",
        settings: [.init(name: "HOMEBREW_VERIFY_ATTESTATIONS", value: .bool(true))]
    )
    // The exact bytes the control plane stores and digests (Go encoder order).
    let canonicalText = #"{"hashRevision":"brewmdm.brew-configuration/v2","revision":11,"#
        + #""issuedAt":"2026-11-28T12:00:00Z","settings":[{"name":"HOMEBREW_VERIFY_ATTESTATIONS","value":true}]}"#
    let bytes = Data(canonicalText.utf8)
    #expect(try BrewConfigurationProtocolV2.decode(bytes) == document)
    let store = DarwinHomebrewConfigurationStore(testDirectory: directory.path)
    let recorder = ConfigurationSyncRecorder()

    try await HomebrewConfigurationSynchronizer(store: store).synchronize(
        fetch: { bytes },
        acknowledge: { revision, digest in await recorder.acknowledge(revision, digest) },
        reportEffective: { await recorder.report($0) }
    )

    let effective = await recorder.effective
    #expect(effective.count == 1)
    #expect(effective.first?.hashRevision == BrewConfigurationV2Constants.hashRevision)
    #expect(try HomebrewConfigurationCodec.decode(bytes) == effective.first)
    let acknowledgements = await recorder.acknowledgements
    #expect(acknowledgements.first?.0 == 11)
    // Deterministic: the digest is over the control plane's canonical bytes, not over
    // whatever key order a Swift encoder happened to produce.
    let canonical = try HomebrewConfigurationCodec.encode(try #require(effective.first))
    #expect(canonical == bytes)
    #expect(acknowledgements.first?.1 == SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
    let restarted = DarwinHomebrewConfigurationStore(testDirectory: directory.path)
    #expect(try restarted.environment(over: ["PATH": "/usr/bin"])["HOMEBREW_VERIFY_ATTESTATIONS"] == "1")
}

/// The control plane's field order, independent of the receiving encoder.
enum PublicProxyConfigurationFixture {
    // Synthetic global-unicast literals. The launch fixtures never connect to them.
    static let allKeys = #"{"https_proxy":"https://[2fff::1]:443","http_proxy":"http://[2fff::1]:8080","all_proxy":"socks5h://[2fff::1]:1080","no_proxy":"2fff::2"}"#
    static let digest = "d2d931ea6b70f59949ba1ef9d03d70ab0bdeeb4c1dd2f2d358afc59f16eeaeac"

    static func bytes(revision: Int = 12, proxy: String = PublicProxyConfigurationFixture.allKeys) -> Data {
        let header = #"{"hashRevision":"brewmdm.brew-configuration/v3","revision":\#(revision),"issuedAt":"2026-12-15T00:00:00Z","#
        return Data((header + #""settings":[{"name":"HOMEBREW_VERBOSE","value":true}],"proxy":\#(proxy)}"#).utf8)
    }
}

@Test("V3 is verified against the exact canonical digest before the effective record is replaced")
func publicProxyReceiptPrecedesPersistence() async throws {
    let directory = try makeConfigurationDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = DarwinHomebrewConfigurationStore(testDirectory: directory.path)
    let legacy = configuration(revision: 9)
    let legacyBytes = try HomebrewConfigurationCodec.encode(legacy)
    let record = directory.appendingPathComponent("brew-configuration.v1.json")
    try store.apply(legacyBytes)
    let bytes = PublicProxyConfigurationFixture.bytes()
    let recorder = ConfigurationSyncRecorder()

    try await HomebrewConfigurationSynchronizer(store: store).synchronize(
        fetch: { bytes },
        acknowledge: { revision, digest in
            #expect(try Data(contentsOf: record) == legacyBytes)
            guard revision == 12, digest == PublicProxyConfigurationFixture.digest else { throw ReceiptFailure.mismatch }
            await recorder.acknowledge(revision, digest)
        },
        reportEffective: { await recorder.report($0) }
    )

    #expect(await recorder.acknowledgements.first?.0 == 12)
    #expect(await recorder.effective.isEmpty)
    #expect(try Data(contentsOf: record) == bytes)
}

@Test("a V3 mismatch or lost receipt response keeps the previous record", arguments: [ReceiptFailure.mismatch, .lost])
func refusedPublicProxyReceiptDoesNotReplaceEffective(refusal: ReceiptFailure) async throws {
    let directory = try makeConfigurationDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = DarwinHomebrewConfigurationStore(testDirectory: directory.path)
    let previous = PublicProxyConfigurationFixture.bytes()
    let record = directory.appendingPathComponent("brew-configuration.v1.json")
    let sync = HomebrewConfigurationSynchronizer(store: store)
    let recorder = ConfigurationSyncRecorder()
    try await sync.synchronize(
        fetch: { previous },
        acknowledge: { revision, digest in
            guard revision == 12, digest == PublicProxyConfigurationFixture.digest else { throw ReceiptFailure.mismatch }
        },
        reportEffective: { await recorder.report($0) }
    )
    let intendedDigest = "6bf3d7c1166f939926ac9ec90079b04cf00a59d25fd09d09bbb3a5b0926c301e"
    let incoming = refusal == .lost
        ? PublicProxyConfigurationFixture.bytes(revision: 13)
        : PublicProxyConfigurationFixture.bytes(revision: 13, proxy: #"{"no_proxy":""}"#)
    await #expect(throws: refusal) {
        try await sync.synchronize(
            fetch: { incoming },
            acknowledge: { revision, digest in
                await recorder.acknowledge(revision, digest)
                guard revision == 13, digest == intendedDigest else { throw ReceiptFailure.mismatch }
                throw ReceiptFailure.lost
            },
            reportEffective: { await recorder.report($0) }
        )
    }
    #expect(await recorder.acknowledgements.first?.0 == 13)
    #expect(await recorder.effective.isEmpty)
    #expect(try Data(contentsOf: record) == previous)
}

enum ReceiptFailure: Error, Equatable, Sendable { case mismatch, lost }

@Test("malformed, noncanonical and unassigned V3 never reach receipt or replace effective state", arguments: [
    PublicProxyConfigurationFixture.bytes(revision: 0),
    PublicProxyConfigurationFixture.bytes(proxy: #"{"https_proxy":"https://@edge.example:443"}"#),
    PublicProxyConfigurationFixture.bytes(proxy: #"{"http_proxy":{"url":"http://edge.example:8080"}}"#),
    PublicProxyConfigurationFixture.bytes(proxy: #"{"HTTP_PROXY":"http://edge.example:8080"}"#),
    PublicProxyConfigurationFixture.bytes(proxy: #"{"no_proxy":"","no_proxy":"*"}"#),
    PublicProxyConfigurationFixture.bytes(proxy: #"{"no_proxy":null}"#),
    PublicProxyConfigurationFixture.bytes(proxy: "{}"),
    PublicProxyConfigurationFixture.bytes(proxy: #"{"no_proxy":"","http_proxy":"http://[2fff::1]:8080"}"#),
])
func malformedPublicProxyDoesNotReplaceEffective(bytes: Data) async throws {
    try await expectPublicProxyRefusal(bytes: bytes)
}

@Test("R5 refuses non-public proxy or bypass literals before receipt", arguments: [
    #"{"https_proxy":"https://edge.example:443"}"#,
    #"{"http_proxy":"http://10.0.0.1:8080"}"#,
    #"{"http_proxy":"http://100.64.0.1:8080"}"#,
    #"{"http_proxy":"http://127.0.0.1:8080"}"#,
    #"{"http_proxy":"http://169.254.0.1:8080"}"#,
    #"{"http_proxy":"http://192.0.2.1:8080"}"#,
    proxyAtIPv4NetworkBase([192, 31, 196, 0]), // AS112-v4
    proxyAtIPv4NetworkBase([192, 52, 193, 0]), // AMT
    proxyAtIPv4NetworkBase([192, 175, 48, 0]), // Direct Delegation AS112
    #"{"no_proxy":"2620:4f:8000::"}"#, // Direct Delegation AS112
    #"{"all_proxy":"socks5h://[fc00::1]:1080"}"#,
    #"{"all_proxy":"socks5h://[fe80::1]:1080"}"#,
    #"{"all_proxy":"socks5h://[::ffff:a00:1]:1080"}"#,
    #"{"all_proxy":"socks5h://[64:ff9b::a00:1]:1080"}"#,
    #"{"all_proxy":"socks5h://[2002:a00:1::1]:1080"}"#,
    #"{"https_proxy":"https://[2fff::1]:443","no_proxy":"2fff::2,192.168.0.1"}"#,
    #"{"no_proxy":"edge.example"}"#,
    #"{"no_proxy":"2fff::/32"}"#,
    #"{"no_proxy":"*"}"#,
])
func nonPublicProxyDoesNotReplaceEffective(proxy: String) async throws {
    try await expectPublicProxyRefusal(bytes: PublicProxyConfigurationFixture.bytes(proxy: proxy))
}

// Use registry network bases, not the address of any particular service host.
private func proxyAtIPv4NetworkBase(_ octets: [UInt8]) -> String {
    let address = octets.map { String($0) }.joined(separator: ".")
    return #"{"http_proxy":"http://\#(address):8080"}"#
}

private func expectPublicProxyRefusal(bytes: Data) async throws {
    let directory = try makeConfigurationDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = DarwinHomebrewConfigurationStore(testDirectory: directory.path)
    let legacyBytes = try HomebrewConfigurationCodec.encode(configuration(revision: 9))
    let record = directory.appendingPathComponent("brew-configuration.v1.json")
    try store.apply(legacyBytes)
    let recorder = ConfigurationSyncRecorder()
    await #expect(throws: HomebrewConfigurationStoreError.rejected) {
        try await HomebrewConfigurationSynchronizer(store: store).synchronize(
            fetch: { bytes },
            acknowledge: { revision, digest in await recorder.acknowledge(revision, digest) },
            reportEffective: { await recorder.report($0) }
        )
    }
    #expect(await recorder.acknowledgements.isEmpty)
    #expect(await recorder.effective.isEmpty)
    #expect(try Data(contentsOf: record) == legacyBytes)
}

private func makeConfigurationDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

private func runnerBaseline() -> [String: String] {
    HomebrewProcessEnvironment.make(
        accountName: "agent-user",
        homeDirectory: "/Users/agent-user",
        temporaryDirectory: "/private/tmp/brewmdm/"
    )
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
