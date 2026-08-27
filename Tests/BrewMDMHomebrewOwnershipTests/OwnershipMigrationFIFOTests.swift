import Darwin
import Dispatch
import Foundation
import Testing

@testable import BrewMDMHomebrewOwnership

@Suite("ownership migration FIFO rejection")
struct OwnershipMigrationFIFOTests {
    @Test("a regular leaf raced to a FIFO fails promptly without a peer")
    func racedRegularLeafRejectsFIFO() throws {
        let fixture = try OwnershipMigrationFIFOFixture()
        let system = DarwinHomebrewOwnershipMigrationSystem(
            testPrefixPath: fixture.prefix.path,
            testUserID: geteuid(),
            testGroupID: getegid(),
            afterRegularFileValidation: { path in
                try fixture.replaceRegularLeafWithFIFO(at: path)
            }
        )
        let inspection = try system.inspectBoundHomebrewOwnership()
        let probe = OwnershipMigrationFIFOProbe()
        let operation = Task.detached {
            let result = Result {
                try system.applyBrewMDMHomebrewOwnership(
                    from: inspection.snapshot,
                    expectedPrefixIdentity: inspection.prefixIdentity
                )
            }
            probe.finish(result)
        }

        try fixture.waitForReplacement()

        let completedWithoutPeer = probe.completion.wait(
            timeout: .now() + .milliseconds(250)
        ) == .success
        var cleanupPeer: Int32 = -1
        if !completedWithoutPeer {
            cleanupPeer = try fixture.openCleanupPeer()
            #expect(probe.completion.wait(timeout: .now() + .seconds(1)) == .success)
        }
        defer { if cleanupPeer >= 0 { _ = close(cleanupPeer) } }

        #expect(completedWithoutPeer)
        switch try #require(probe.result) {
        case .success:
            #expect(Bool(false))
        case .failure(let error):
            #expect((error as? HomebrewOwnershipMigrationError) == .applyFailed)
        }
        withExtendedLifetime(operation) {}
        try fixture.expectFIFOUnchanged()
    }
}

private final class OwnershipMigrationFIFOProbe: @unchecked Sendable {
    let completion = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var storedResult: Result<Void, Error>?

    var result: Result<Void, Error>? { lock.withLock { storedResult } }

    func finish(_ result: Result<Void, Error>) {
        lock.withLock { storedResult = result }
        completion.signal()
    }
}

private final class OwnershipMigrationFIFOFixture: @unchecked Sendable {
    let prefix: URL
    private let leaf: URL
    private let lock = NSLock()
    private let replacementComplete = DispatchSemaphore(value: 0)
    private var originalFIFOStatus: OwnershipMigrationFIFOStatus?

    init() throws {
        prefix = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appending(
                path: "brewmdm-ownership-fifo-\(UUID().uuidString)",
                directoryHint: .isDirectory
            )
        leaf = prefix.appending(path: "regular-leaf")
        try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: false)
        guard FileManager.default.createFile(
            atPath: leaf.path,
            contents: Data("regular".utf8)
        ) else {
            throw OwnershipMigrationFIFOFixtureError.createRegularFile
        }
    }

    deinit { try? FileManager.default.removeItem(at: prefix) }

    func replaceRegularLeafWithFIFO(at path: String) throws {
        guard path == leaf.path else {
            throw OwnershipMigrationFIFOFixtureError.unexpectedLeaf
        }
        let replacement = prefix.appending(path: ".raced-fifo-\(UUID().uuidString)")
        guard mkfifo(replacement.path, S_IRUSR | S_IWUSR) == 0 else {
            throw posixError()
        }
        guard rename(replacement.path, leaf.path) == 0 else {
            let error = posixError()
            _ = unlink(replacement.path)
            throw error
        }
        let status = try fifoStatus(at: leaf)
        lock.withLock { originalFIFOStatus = status }
        replacementComplete.signal()
    }

    func waitForReplacement() throws {
        guard replacementComplete.wait(timeout: .now() + .seconds(1)) == .success else {
            throw OwnershipMigrationFIFOFixtureError.replacementDeadlineExceeded
        }
    }

    func openCleanupPeer() throws -> Int32 {
        let descriptor = open(leaf.path, O_RDWR | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw posixError() }
        return descriptor
    }

    func expectFIFOUnchanged() throws {
        let original = try #require(lock.withLock { originalFIFOStatus })
        let current = try fifoStatus(at: leaf)
        #expect(original.mode & S_IFMT == S_IFIFO)
        #expect(current == original)
    }

    private func fifoStatus(at url: URL) throws -> OwnershipMigrationFIFOStatus {
        var value = stat()
        guard lstat(url.path, &value) == 0 else { throw posixError() }
        return OwnershipMigrationFIFOStatus(
            device: value.st_dev,
            inode: value.st_ino,
            mode: value.st_mode,
            links: value.st_nlink,
            owner: value.st_uid,
            group: value.st_gid,
            size: value.st_size
        )
    }

    private func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

private struct OwnershipMigrationFIFOStatus: Equatable {
    let device: dev_t
    let inode: ino_t
    let mode: mode_t
    let links: nlink_t
    let owner: uid_t
    let group: gid_t
    let size: off_t
}

private enum OwnershipMigrationFIFOFixtureError: Error {
    case createRegularFile
    case unexpectedLeaf
    case replacementDeadlineExceeded
}
