import Darwin
import Foundation
import Testing

@testable import BrewMDMPolicy

@Suite("policy trust FIFO rejection")
struct PolicyTrustStoreFIFOTests {
    @Test("policy trust record rejects a FIFO without a peer")
    func policyTrustRejectsFIFO() async throws {
        let fixture = try PolicyFIFOFixture()
        let fifo = try fixture.makeFIFO(named: "policy-trust-state.v2")
        let store = DarwinAtomicPolicyTrustStore(
            testDirectory: fixture.directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )
        do {
            _ = try await store.transaction { record in .noChange(record) }
            #expect(Bool(false))
        } catch {
            #expect((error as? PolicyTrustStoreError) == .persistenceFailure)
        }
        try fixture.expectFIFO(at: fifo)
    }
}

private final class PolicyFIFOFixture: @unchecked Sendable {
    let directory: URL
    private var originalStatus: PolicyFIFOStatus?

    init() throws {
        directory = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appending(path: "brewmdm-policy-fifo-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        guard chown(directory.path, geteuid(), getegid()) == 0,
              chmod(directory.path, S_IRWXU) == 0
        else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func makeFIFO(named name: String) throws -> URL {
        let fifo = directory.appending(path: name)
        guard mkfifo(fifo.path, S_IRUSR | S_IWUSR) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        originalStatus = try status(at: fifo)
        return fifo
    }

    func expectFIFO(at url: URL) throws {
        #expect(try status(at: url) == originalStatus)
    }

    private func status(at url: URL) throws -> PolicyFIFOStatus {
        var value = stat()
        guard lstat(url.path, &value) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return PolicyFIFOStatus(
            device: value.st_dev,
            inode: value.st_ino,
            mode: value.st_mode,
            links: value.st_nlink,
            owner: value.st_uid,
            group: value.st_gid,
            size: value.st_size
        )
    }
}

private struct PolicyFIFOStatus: Equatable {
    let device: dev_t
    let inode: ino_t
    let mode: mode_t
    let links: nlink_t
    let owner: uid_t
    let group: gid_t
    let size: off_t
}
