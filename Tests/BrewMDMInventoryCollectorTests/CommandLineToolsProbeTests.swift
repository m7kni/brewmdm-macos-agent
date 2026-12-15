import BrewMDMProtocol
import Darwin
import Foundation
import Testing
@testable import BrewMDMInventoryCollector

/// The output Apple's Xcode documentation shows for `pkgutil --pkg-info`.
private let appleReceipt = """
package-id: com.apple.pkg.CLTools_Executables
version: 26.1.0.0.1.1760670222
volume: /
location: /
install-time: 1761350460
"""

private final class ToolsFixture {
    let directory: String

    init(tools: [String] = ["clang", "git"]) throws {
        directory = NSTemporaryDirectory() + UUID().uuidString
        try FileManager.default.createDirectory(atPath: directory + "/usr/bin", withIntermediateDirectories: true)
        for tool in tools { try write(tool) }
    }

    deinit { try? FileManager.default.removeItem(atPath: directory) }

    func path(_ tool: String) -> String { directory + "/usr/bin/" + tool }

    func write(_ tool: String, mode: mode_t = 0o755) throws {
        try Data("fixture only; never executed".utf8).write(to: URL(fileURLWithPath: path(tool)))
        #expect(chmod(path(tool), mode) == 0)
    }

    func collect(receipt: String? = appleReceipt) -> CommandLineToolsProbe.Observation {
        CommandLineToolsProbe.collect(toolsDirectory: directory) { receipt }
    }
}

private let notInstalled = CommandLineToolsProbe.Observation(state: .notInstalled, version: nil, path: nil)

@Test("installed command line tools report the receipt version and their path")
func commandLineToolsInstalled() throws {
    let fixture = try ToolsFixture()
    #expect(fixture.collect() == .init(
        state: .installed, version: "26.1.0.0.1.1760670222", path: fixture.directory
    ))
}

@Test("a receipt left behind by a removed directory is not an installation")
func commandLineToolsStaleReceipt() throws {
    let fixture = try ToolsFixture()
    try FileManager.default.removeItem(atPath: fixture.directory)
    #expect(fixture.collect() == notInstalled)
}

@Test("one usable tool is not the same as no installation", arguments: ["clang", "git"])
func commandLineToolsIncomplete(tool: String) throws {
    let absent = try ToolsFixture(tools: [])
    #expect(absent.collect() == notInstalled)

    let missing = try ToolsFixture()
    try FileManager.default.removeItem(atPath: missing.path(tool))

    let notExecutable = try ToolsFixture()
    try notExecutable.write(tool, mode: 0o644)

    let directory = try ToolsFixture()
    try FileManager.default.removeItem(atPath: directory.path(tool))
    try FileManager.default.createDirectory(atPath: directory.path(tool), withIntermediateDirectories: false)

    for fixture in [missing, notExecutable, directory] {
        let observation = fixture.collect()
        #expect(observation == .init(state: .incomplete, version: nil, path: nil))
    }
}

@Test("a tool that cannot be inspected is undetermined, not absent", arguments: ["clang", "git"])
func commandLineToolsUndetermined(tool: String) throws {
    let fixture = try ToolsFixture()
    try FileManager.default.removeItem(atPath: fixture.path(tool))
    // A link to itself fails with ELOOP whoever runs the test, root included.
    try FileManager.default.createSymbolicLink(atPath: fixture.path(tool), withDestinationPath: tool)
    #expect(fixture.collect() == .init(state: .undetermined, version: nil, path: nil))
}

@Test("a known missing tool does not rule out an undetermined installation", arguments: ["clang", "git"])
func commandLineToolsMissingAndUndetermined(tool: String) throws {
    let fixture = try ToolsFixture(tools: [])
    // Leave the other path absent; the self-link fails inspection with ELOOP.
    try FileManager.default.createSymbolicLink(atPath: fixture.path(tool), withDestinationPath: tool)
    #expect(fixture.collect() == .init(state: .undetermined, version: nil, path: nil))
}

private let receiptHeader = "package-id: com.apple.pkg.CLTools_Executables\n"

@Test("a missing or malformed receipt leaves installed tools with no version", arguments: [
    nil,
    "",
    receiptHeader,
    receiptHeader + "version:",
    "version: 26.1",
    appleReceipt.replacingOccurrences(of: "com.apple.pkg.CLTools_Executables", with: "com.example.other"),
    appleReceipt + "\npackage-id: com.apple.pkg.CLTools_Executables",
    appleReceipt + "\nversion: 26.1",
    appleReceipt + "\nmalformed line",
    appleReceipt + "\n\n",
    receiptHeader + "version: 26.1 beta",
    receiptHeader + "version: 26.1 ",
    receiptHeader + "version: 26..1",
    receiptHeader + "version: .26",
    receiptHeader + "version: 26.",
    receiptHeader + "version: " + String(repeating: "1", count: 65),
] as [String?])
func commandLineToolsWithoutVersion(receipt: String?) throws {
    let fixture = try ToolsFixture()
    #expect(fixture.collect(receipt: receipt) == .init(
        state: .installed, version: nil, path: fixture.directory
    ))
}

private struct ReceiptProcess: AppObservationProcessRunning {
    let result: AppObservationProcessResult?
    var mayRun = true

    func executablePath(forPID _: Int32) -> String? { nil }

    func run(
        executablePath: String, arguments: [String], maximumBytes: Int, timeout: TimeInterval
    ) -> AppObservationProcessResult? {
        #expect(mayRun, "The receipt must not be queried without both tools")
        #expect(executablePath == "/usr/sbin/pkgutil")
        #expect(arguments == ["--pkg-info=com.apple.pkg.CLTools_Executables"])
        #expect(maximumBytes > 0 && timeout > 0 && timeout.isFinite)
        return result
    }
}

@Test("Mac V4 facts report the exact receipt version from a successful bounded query")
func commandLineToolsReceiptInDeviceFacts() throws {
    let fixture = try ToolsFixture()
    let directory = fixture.directory
    let process = ReceiptProcess(result: .init(exitStatus: 0, stdout: Data((appleReceipt + "\n").utf8)))
    let collector = MacOSDeviceFactsCollector(probe: DeviceFactsHostProbe(
        now: { Date(timeIntervalSince1970: 1_893_585_600) },
        operatingSystem: { ("27.0.0", "26A100") },
        modelIdentifier: { nil }, marketingName: { nil }, architecture: { .arm64 }, chip: { nil },
        physicalMemoryBytes: { nil }, storage: { (nil, nil) }, uptimeSeconds: { nil },
        locale: { nil }, timeZone: { nil }, serialNumber: { nil },
        systemIntegrityProtectionEnabled: { nil }, fileVaultEnabled: { nil }, gatekeeperEnabled: { nil },
        firewallEnabled: { nil }, secureBoot: { nil }, xprotectVersion: { nil },
        daemonPrivacyGrants: { .init(fullDiskAccess: .undetermined, appManagement: .undetermined) },
        configurationProfiles: { nil },
        commandLineTools: {
            CommandLineToolsProbe.collectForDeviceFacts(toolsDirectory: directory, processRunner: process)
        }
    ))
    #expect(try collector.collectMacOSV4().commandLineTools == .init(
        state: .installed, version: "26.1.0.0.1.1760670222", path: "/Library/Developer/CommandLineTools"
    ))
    // Retain the synthetic files until after the collector's stat calls.
    withExtendedLifetime(fixture) {}
}

@Test("unsuccessful or over-bound receipt queries leave installed tools with no version")
func commandLineToolsReceiptProcessFailure() throws {
    let fixture = try ToolsFixture()
    let valid = Data(appleReceipt.utf8)
    let oversized = Data(appleReceipt.replacingOccurrences(
        of: "location: /", with: "location: /" + String(repeating: "a", count: 32_768)
    ).utf8)
    let results: [AppObservationProcessResult?] = [
        nil,
        .init(exitStatus: 1, stdout: valid),
        .init(exitStatus: 0, stdout: valid, truncated: true),
        .init(exitStatus: 0, stdout: valid, timedOut: true),
        .init(exitStatus: 0, stdout: oversized),
        .init(exitStatus: 0, stdout: valid + Data([0xff])),
    ]
    for result in results {
        let observation = CommandLineToolsProbe.collectForDeviceFacts(
            toolsDirectory: fixture.directory, processRunner: ReceiptProcess(result: result)
        )
        #expect(observation == .init(state: .installed, version: nil, path: fixture.directory))
    }
}

@Test("a missing or uninspectable fixed tool prevents the receipt query")
func commandLineToolsReceiptRequiresBothFiles() throws {
    let fixture = try ToolsFixture(tools: ["clang"])
    let process = ReceiptProcess(result: .init(exitStatus: 0, stdout: Data(appleReceipt.utf8)), mayRun: false)
    #expect(CommandLineToolsProbe.collectForDeviceFacts(toolsDirectory: fixture.directory, processRunner: process)
        == .init(state: .incomplete, version: nil, path: nil))
    try FileManager.default.createSymbolicLink(atPath: fixture.path("git"), withDestinationPath: "git")
    #expect(CommandLineToolsProbe.collectForDeviceFacts(toolsDirectory: fixture.directory, processRunner: process)
        == .init(state: .undetermined, version: nil, path: nil))
}

@Test("the live probe agrees with the tools in Apple's install location")
func commandLineToolsLive() {
    let installed = ["clang", "git"].allSatisfy {
        FileManager.default.isExecutableFile(atPath: "/Library/Developer/CommandLineTools/usr/bin/" + $0)
    }
    let observation = CommandLineToolsProbe.collect()
    #expect((observation.state == .installed) == installed)
    #expect(observation.path == (installed ? "/Library/Developer/CommandLineTools" : nil))
}
