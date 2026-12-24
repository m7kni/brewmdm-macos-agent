import BrewMDMXPC
import Darwin
import Foundation
import Testing

@testable import BrewMDMDaemon

@Suite("endpoint-log status persistence")
struct BrewMDMEndpointLogStatusStoreTests {
    @Test("uninstall cleanup needs no service identity after the status directory is gone")
    func uninstallCleanupConvergesAfterServiceIdentityRemoval() throws {
        let missingDirectory = URL(fileURLWithPath: "/private/var/tmp")
            .appendingPathComponent(UUID().uuidString)
        let remover = DarwinBrewMDMEndpointLogStatusArtifactRemover(
            directory: missingDirectory.path,
            resolveIdentity: {
                Issue.record("absent status directory must not require a removed service identity")
                return nil
            }
        )

        try remover.removeEndpointLogStatusArtifacts()
    }

    @Test("uninstall cleanup removes and proves absence of every fixed artifact")
    func uninstallCleanupRemovesAllArtifacts() throws {
        let directory = try endpointLogStatusTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = BrewMDMEndpointLogStatusStore(
            testDirectory: directory,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )
        try store.persist(.constructionFailed)
        let temporary = directory.appendingPathComponent(BrewMDMEndpointLogStatusStore.temporaryName)
        #expect(FileManager.default.createFile(
            atPath: temporary.path,
            contents: Data(),
            attributes: [.posixPermissions: 0o600]
        ))
        guard chown(temporary.path, geteuid(), getegid()) == 0 else { throw POSIXError(.EPERM) }

        try store.removeArtifacts()

        for name in [
            BrewMDMEndpointLogStatusStore.recordName,
            BrewMDMEndpointLogStatusStore.lockName,
            BrewMDMEndpointLogStatusStore.temporaryName,
        ] {
            #expect(!FileManager.default.fileExists(
                atPath: directory.appendingPathComponent(name).path
            ))
        }
    }

    @Test("a post-rename directory-sync ambiguity is reconciled before another mutation")
    func directorySyncAmbiguityRequiresLockedCanonicalReadback() throws {
        let directory = try endpointLogStatusTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fsync = EndpointLogStatusFsync()
        let store = BrewMDMEndpointLogStatusStore(
            testDirectory: directory,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid(),
            systemCalls: .init(fsync: { descriptor in fsync.call(descriptor) })
        )
        fsync.failDirectorySync()
        #expect(throws: BrewMDMEndpointLogStatusStoreError.directorySync) {
            try store.persist(.constructionFailed)
        }
        let record = directory.appendingPathComponent(BrewMDMEndpointLogStatusStore.recordName)
        let ambiguousBytes = Data("ambiguous-commit".utf8)
        try ambiguousBytes.write(to: record)
        guard chmod(record.path, 0o600) == 0,
              chown(record.path, geteuid(), getegid()) == 0
        else { throw POSIXError(.EPERM) }

        #expect(throws: BrewMDMEndpointLogStatusStoreError.readback) {
            try store.persist(.neverConfigured)
        }
        #expect(try Data(contentsOf: record) == ambiguousBytes)
    }

    @Test("enabled expiry uses one canonical representation on write and read")
    func enabledExpiryRoundTrips() throws {
        let directory = try endpointLogStatusTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = BrewMDMEndpointLogStatusStore(
            testDirectory: directory,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )
        let enabled = try BrewMDMDaemonEndpointLogStreamStatus(
            state: .enabled,
            expiresAt: 1_785_751_800,
            deliveryHealth: .transportRetrying,
            lastAcknowledgedSequence: 42
        )

        try store.persist(enabled)

        // A child between fork and exec can still hold the open file description.
        let inherited = try store.withExclusiveLock { _, descriptor in dup(descriptor) }
        defer { _ = close(inherited) }
        try #require(inherited >= 0)

        #expect(try store.read() == enabled)
    }

    @Test("an empty safe crash temporary artifact cannot block persistence")
    func emptyCrashTemporaryArtifactIsRemoved() throws {
        let directory = try endpointLogStatusTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let temporary = directory.appendingPathComponent(BrewMDMEndpointLogStatusStore.temporaryName)
        #expect(FileManager.default.createFile(
            atPath: temporary.path,
            contents: Data(),
            attributes: [.posixPermissions: 0o600]
        ))
        guard chown(temporary.path, geteuid(), getegid()) == 0 else { throw POSIXError(.EPERM) }
        let store = BrewMDMEndpointLogStatusStore(
            testDirectory: directory,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )

        try store.persist(.constructionFailed)

        #expect(try store.read() == .constructionFailed)
    }
}

private final class EndpointLogStatusFsync: @unchecked Sendable {
    private let lock = NSLock()
    private var remainingSuccessfulCalls: Int?

    func failDirectorySync() {
        lock.withLock { remainingSuccessfulCalls = 1 }
    }

    func call(_ descriptor: Int32) -> Int32 {
        lock.withLock {
            guard let remainingSuccessfulCalls else { return Darwin.fsync(descriptor) }
            if remainingSuccessfulCalls == 0 {
                self.remainingSuccessfulCalls = nil
                errno = EIO
                return -1
            }
            self.remainingSuccessfulCalls = remainingSuccessfulCalls - 1
            return Darwin.fsync(descriptor)
        }
    }
}

private func endpointLogStatusTemporaryDirectory() throws -> URL {
    let directory = URL(fileURLWithPath: "/private/var/tmp").appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    guard chown(directory.path, geteuid(), getegid()) == 0 else { throw POSIXError(.EPERM) }
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    return directory
}
