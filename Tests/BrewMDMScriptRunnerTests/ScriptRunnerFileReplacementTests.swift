import Darwin
import Foundation
import Testing

@testable import BrewMDMScriptRunner

@Test("a failed script state replacement releases its temporary file and can be retried")
func failedScriptStateReplacement() throws {
    // Foundation leaves /var in the path, which is a symbolic link the runner refuses.
    let temporary = try #require(Darwin.realpath(NSTemporaryDirectory(), nil))
    defer { free(temporary) }
    let root = URL(filePath: String(cString: temporary)).appending(path: UUID().uuidString)
    let owner = ScriptRunnerOwner(userID: geteuid(), groupID: getegid())
    let directory = try ScriptRunnerDirectory.opened(path: root.path, owner: owner, mode: 0o700)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = ScriptRunnerFileName(name: "history", temporaryName: ".history.tmp")
    let destination = root.appending(path: file.name)
    let data = Data("new state".utf8)

    // A directory in the way forces the rename to fail after the temporary file is full.
    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
    #expect(throws: ScriptRunnerFileError.unavailable) {
        try directory.replace(file, with: data, owner: owner, mode: 0o600)
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == [file.name])

    try FileManager.default.removeItem(at: destination)
    try directory.replace(file, with: data, owner: owner, mode: 0o600)
    #expect(try directory.read(file.name, maximumBytes: data.count, owner: owner.userID) == data)
}
