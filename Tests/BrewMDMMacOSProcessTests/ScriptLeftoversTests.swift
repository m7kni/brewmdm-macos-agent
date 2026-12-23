import BrewMDMMacOSProcess
import Foundation
import Testing

@Suite("script files left by a daemon that stopped")
struct ScriptLeftoversTests {
    @Test("the daemon's start removes a stopped run's files and nothing else")
    func startRemovesLeftovers() throws {
        let home = URL(filePath: "/private/tmp/brewmdm-script-leftovers-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let root = home.appending(path: "managed-script-workspaces")
        let run = root.appending(path: UUID().uuidString.lowercased())
        for directory in [home, root, run, run.appending(path: "tmp")] {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
            )
        }
        try Data("echo left".utf8).write(to: run.appending(path: "script"))
        try Data("x".utf8).write(to: root.appending(path: "kept"))
        try Data("x".utf8).write(to: home.appending(path: "kept"))

        ScriptPolicyAdmission.removeLeftovers(in: home.path)

        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["kept"])
        #expect(FileManager.default.fileExists(atPath: home.appending(path: "kept").path))
    }

    @Test("a Mac that never ran a script gets no script folder")
    func startCreatesNothing() throws {
        let home = URL(filePath: "/private/tmp/brewmdm-script-leftovers-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)

        ScriptPolicyAdmission.removeLeftovers(in: home.path)

        #expect(try FileManager.default.contentsOfDirectory(atPath: home.path).isEmpty)
    }
}
