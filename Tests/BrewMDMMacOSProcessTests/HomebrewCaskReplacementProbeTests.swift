import Foundation
import Testing

@testable import BrewMDMMacOSProcess

/// Real files and modes. Only root can create another account's files, so the tests that need one
/// tell the probe that it runs as a different account. The kernel still answers every access check.
@Suite("Cask replacement probe")
struct HomebrewCaskReplacementProbeTests {
    @Test("a nested directory of another owner that cannot be written refuses the upgrade")
    func nestedForeignDirectoryRefuses() throws {
        let fixture = try ProbeFixture()
        defer { fixture.remove() }
        try fixture.makeDirectory("Contents/Frameworks/Core.framework", mode: 0o555, file: "Core")

        #expect(fixture.probe(accountUID: geteuid() + 1).refusal(caskIdentity: ProbeFixture.cask)
            == HomebrewCaskReplacementRefusal(
                appName: "Example.app", blockedItem: "Contents/Frameworks/Core.framework", ownerUID: geteuid()
            ))
    }

    @Test("directories that Homebrew can remove do not refuse the upgrade")
    func removableDirectoriesDoNotRefuse() throws {
        let fixture = try ProbeFixture()
        defer { fixture.remove() }
        // Homebrew makes a directory of its own account writable.
        try fixture.makeDirectory("Contents/ReadOnly", mode: 0o555, file: "resource")
        #expect(fixture.probe().refusal(caskIdentity: ProbeFixture.cask) == nil)

        // Another owner: writable contents, and an empty directory in a writable parent.
        let foreign = try ProbeFixture()
        defer { foreign.remove() }
        try foreign.makeDirectory("Contents/Writable", mode: 0o755, file: "resource")
        try foreign.makeDirectory("Contents/Empty", mode: 0o555, file: nil)
        #expect(foreign.probe(accountUID: geteuid() + 1).refusal(caskIdentity: ProbeFixture.cask) == nil)
    }

    @Test("the walk does not follow a link out of the bundle")
    func walkDoesNotFollowLinks() throws {
        let fixture = try ProbeFixture()
        defer { fixture.remove() }
        let outside = fixture.root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        try Data("x".utf8).write(to: outside.appendingPathComponent("file"))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: outside.path)
        try FileManager.default.createSymbolicLink(
            at: fixture.bundle.appendingPathComponent("Contents/Link"), withDestinationURL: outside
        )

        #expect(fixture.probe(accountUID: geteuid() + 1).refusal(caskIdentity: ProbeFixture.cask) == nil)
    }

    @Test("an exhausted bound does not refuse the upgrade")
    func exhaustedBoundDoesNotRefuse() throws {
        let fixture = try ProbeFixture()
        defer { fixture.remove() }
        try fixture.makeDirectory("Contents/Foreign", mode: 0o555, file: "resource")

        func refusal(maximumEntries: Int) -> HomebrewCaskReplacementRefusal? {
            HomebrewCaskReplacementProbe(
                prefix: fixture.root, accountUID: geteuid() + 1, maximumEntries: maximumEntries
            ).refusal(caskIdentity: ProbeFixture.cask)
        }
        #expect(refusal(maximumEntries: 1) == nil)
        #expect(refusal(maximumEntries: 100) != nil)
    }

    @Test(
        "the app directory comes from the installed configuration in Homebrew's order",
        arguments: [
            (#"{"default":{"appdir":"/nonexistent"},"env":{},"explicit":{"appdir":"APPS"}}"#, true),
            (#"{"default":{"appdir":"/nonexistent"},"env":{"appdir":"APPS"},"explicit":{}}"#, true),
            (#"{"default":{"appdir":"APPS"},"env":{},"explicit":{}}"#, true),
            (#"{"default":{"appdir":"APPS"},"env":{},"explicit":{"appdir":"/nonexistent"}}"#, false),
        ]
    )
    func appDirectoryFollowsConfiguration(config: String, refuses: Bool) throws {
        let fixture = try ProbeFixture(config: config)
        defer { fixture.remove() }
        try fixture.setMode(0o555, of: fixture.bundle)

        #expect((fixture.probe().refusal(caskIdentity: ProbeFixture.cask) != nil) == refuses)
    }

    @Test("every app in a receipt is checked, whatever else the cask installs")
    func everyAppInReceiptIsChecked() throws {
        let fixture = try ProbeFixture(
            artifacts: #"[{"uninstall_preflight":null},{"binary":["tool"]},{"app":["Missing.app"]},{"app":["Example.app"]}]"#
        )
        defer { fixture.remove() }
        try fixture.setMode(0o555, of: fixture.bundle)

        #expect(fixture.probe().refusal(caskIdentity: ProbeFixture.cask)?.appName == "Example.app")
    }
}

private struct ProbeFixture {
    static let cask = "example/tap/exampleapp"

    let root: URL
    let bundle: URL

    init(
        artifacts: String = #"[{"app":["Example.app"]}]"#,
        config: String = #"{"explicit":{"appdir":"APPS"}}"#
    ) throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("brewmdm-cask-probe-\(UUID().uuidString)", isDirectory: true)
        let applications = root.appendingPathComponent("Applications", isDirectory: true)
        bundle = applications.appendingPathComponent("Example.app", isDirectory: true)
        let metadata = root.appendingPathComponent("Caskroom/exampleapp/.metadata", isDirectory: true)
        try FileManager.default.createDirectory(
            at: bundle.appendingPathComponent("Contents", isDirectory: true), withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: true)
        try Data(#"{"uninstall_artifacts":\#(artifacts)}"#.utf8)
            .write(to: metadata.appendingPathComponent("INSTALL_RECEIPT.json"))
        try Data(config.replacingOccurrences(of: "APPS", with: applications.path).utf8)
            .write(to: metadata.appendingPathComponent("config.json"))
    }

    func probe(accountUID: uid_t = geteuid()) -> HomebrewCaskReplacementProbe {
        HomebrewCaskReplacementProbe(prefix: root, accountUID: accountUID)
    }

    func makeDirectory(_ path: String, mode: Int, file: String?) throws {
        let directory = bundle.appendingPathComponent(path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let file { try Data("x".utf8).write(to: directory.appendingPathComponent(file)) }
        try setMode(mode, of: directory)
    }

    func setMode(_ mode: Int, of url: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    func remove() {
        let entries = FileManager.default.enumerator(atPath: root.path)?.compactMap { $0 as? String } ?? []
        for entry in entries {
            let url = root.appendingPathComponent(entry)
            let type = try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
            if type == .typeDirectory { try? setMode(0o755, of: url) }
        }
        try? FileManager.default.removeItem(at: root)
    }
}
