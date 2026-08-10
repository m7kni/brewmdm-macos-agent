import Darwin
import Dispatch
import Foundation
import Testing

@testable import BrewMDMPolicy

@Suite("policy trust FIFO rejection")
struct PolicyTrustStoreFIFOTests {
    @Test("policy trust record rejects a FIFO without a peer")
    func policyTrustRejectsFIFO() throws {
        let fixture = try PolicyFIFOFixture()
        let fifo = try fixture.makeFIFO(named: "policy-trust-state.v2")
        let store = DarwinAtomicPolicyTrustStore(
            testDirectory: fixture.directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )
        let probe = PolicyFIFOProbe()
        Task.detached {
            do {
                _ = try await store.transaction { record in .noChange(record) }
                probe.finish(.success(()))
            } catch {
                probe.finish(.failure(error))
            }
        }

        let result = try probePolicyFIFO(fifo, probe: probe)

        switch result {
        case .success:
            #expect(Bool(false))
        case .failure(let error):
            #expect((error as? PolicyTrustStoreError) == .persistenceFailure)
        }
        try fixture.expectFIFO(at: fifo)
    }
}

private func probePolicyFIFO(
    _ fifo: URL,
    probe: PolicyFIFOProbe
) throws -> Result<Void, Error> {
    let completedWithoutWriter = probe.completion.wait(timeout: .now() + .milliseconds(250)) == .success
    if !completedWithoutWriter {
        let deadline = DispatchTime.now() + .seconds(1)
        var writer: Int32 = -1
        repeat {
            writer = open(fifo.path, O_WRONLY | O_NONBLOCK | O_CLOEXEC)
            if writer < 0 {
                guard errno == ENXIO || errno == EINTR else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                usleep(10_000)
            }
        } while writer < 0 && probe.result == nil && DispatchTime.now() < deadline
        if writer >= 0 { _ = close(writer) }
        #expect(probe.completion.wait(timeout: .now() + .seconds(1)) == .success)
    }
    #expect(completedWithoutWriter)
    return try #require(probe.result)
}

private final class PolicyFIFOProbe: @unchecked Sendable {
    let completion = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var storedResult: Result<Void, Error>?
    var result: Result<Void, Error>? { lock.withLock { storedResult } }

    func finish(_ result: Result<Void, Error>) {
        lock.withLock { storedResult = result }
        completion.signal()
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
