import CryptoKit
import Darwin
import Foundation
import Testing

@testable import BrewMDMInventoryCollector

@Suite("Definition file reader")
struct DefinitionFileReaderTests {
    /// A directory reached through no link, as the reader refuses every link.
    private func makeRoot() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let resolved = try #require(realpath(directory.path, nil))
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
    }

    private func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    @Test("reads regular files and leaves out absent, linked, oversized and non-regular locations")
    func readsOnlyRegularFiles() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = FileManager.default
        try Data("one".utf8).write(to: root.appendingPathComponent("one.sh"))
        try manager.createDirectory(at: root.appendingPathComponent("real"), withIntermediateDirectories: true)
        try Data("two".utf8).write(to: root.appendingPathComponent("real/two.sh"))
        try Data("too large".utf8).write(to: root.appendingPathComponent("large.sh"))
        try manager.createSymbolicLink(
            at: root.appendingPathComponent("link.sh"), withDestinationURL: root.appendingPathComponent("one.sh")
        )
        try manager.createSymbolicLink(
            at: root.appendingPathComponent("linked"), withDestinationURL: root.appendingPathComponent("real")
        )

        let files = DarwinDefinitionFileReader(rootDirectory: root.path + "/").read(
            paths: ["absent.sh", "large.sh", "link.sh", "linked/two.sh", "one.sh", "one.sh/below", "real", "real/two.sh"],
            maximumBytes: 3
        )

        #expect(files == [
            ObservedDefinitionFile(path: "one.sh", size: 3, sha256: digest("one")),
            ObservedDefinitionFile(path: "real/two.sh", size: 3, sha256: digest("two")),
        ])
    }

    @Test("an absent root holds no files")
    func absentRoot() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let reader = DarwinDefinitionFileReader(rootDirectory: root.path + "/absent/")

        #expect(reader.read(paths: ["one.sh"], maximumBytes: 3) == [])
    }

    @Test("a file that cannot be opened fails the whole reading")
    func unreadableFileFailsReading() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let readable = root.appendingPathComponent("one.sh")
        let unreadable = root.appendingPathComponent("two.sh")
        try Data("one".utf8).write(to: readable)
        try Data("two".utf8).write(to: unreadable)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadable.path)
        let reader = DarwinDefinitionFileReader(rootDirectory: root.path + "/")

        #expect(reader.read(paths: ["one.sh", "two.sh"], maximumBytes: 3) == nil)
    }
}
