import Darwin
import Dispatch
import Foundation
import Testing

@testable import BrewMDMDaemon

@Suite("daemon durable FIFO rejection")
struct DurableReadFIFOTests {
    @Test("enrollment binding rejects a FIFO without a peer")
    func enrollmentBindingRejectsFIFO() throws {
        let fixture = try DaemonFIFOFixture()
        let fifo = try fixture.makeFIFO(named: "enrollment-binding.v2")
        let store = DarwinBrewMDMEnrollmentBindingStore(
            testDirectory: fixture.directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )

        let result = try probeDaemonFIFO(fifo) {
            _ = try store.read(verifyingWith: Data())
        }

        expectDaemonFIFO(result, rejects: BrewMDMEnrollmentBindingError.unsafeRecord)
        try fixture.expectFIFO(at: fifo)
    }

    @Test("install state rejects a FIFO without a peer")
    func installStateRejectsFIFO() throws {
        let fixture = try DaemonFIFOFixture()
        let fifo = try fixture.makeFIFO(named: "install-state.v1")
        let store = DarwinBrewMDMInstallStateStore(testDirectory: fixture.directory.path)

        let result = try probeDaemonFIFO(fifo) { _ = try store.read() }

        expectDaemonFIFO(result, rejects: BrewMDMInstallStateError.unsafePath)
        try fixture.expectFIFO(at: fifo)
    }

    @Test("enrollment configuration rejects a FIFO without a peer")
    func enrollmentConfigurationRejectsFIFO() throws {
        let fixture = try DaemonFIFOFixture()
        let fifo = try fixture.makeFIFO(named: "enrollment.json")
        let reader = DarwinBrewMDMEnrollmentConfigurationReader(
            testPath: fifo.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid(),
            expectedMode: S_IRUSR | S_IWUSR
        )

        let result = try probeDaemonFIFO(fifo) { _ = try reader.read() }

        expectDaemonFIFO(result, rejects: BrewMDMEnrollmentConfigurationError.unsafeRecord)
        try fixture.expectFIFO(at: fifo)
    }
}

private func probeDaemonFIFO(
    _ fifo: URL,
    operation: @escaping @Sendable () throws -> Void
) throws -> Result<Void, Error> {
    let probe = DaemonFIFOProbe()
    Task.detached {
        probe.started.signal()
        probe.finish(Result(catching: operation))
    }

    _ = probe.started.wait(timeout: .distantFuture)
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
        _ = probe.completion.wait(timeout: .distantFuture)
    }
    #expect(completedWithoutWriter)
    return try #require(probe.result)
}

private func expectDaemonFIFO<Expected: Error & Equatable>(
    _ result: Result<Void, Error>,
    rejects expected: Expected
) {
    switch result {
    case .success:
        #expect(Bool(false))
    case .failure(let error):
        #expect((error as? Expected) == expected)
    }
}

private final class DaemonFIFOProbe: @unchecked Sendable {
    let started = DispatchSemaphore(value: 0)
    let completion = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var storedResult: Result<Void, Error>?

    var result: Result<Void, Error>? { lock.withLock { storedResult } }

    func finish(_ result: Result<Void, Error>) {
        lock.withLock { storedResult = result }
        completion.signal()
    }
}

private final class DaemonFIFOFixture: @unchecked Sendable {
    let directory: URL
    private var originalStatuses = [String: DaemonFIFOStatus]()

    init() throws {
        directory = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appending(path: "brewmdm-daemon-fifo-\(UUID().uuidString)", directoryHint: .isDirectory)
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
        originalStatuses[fifo.path] = try status(at: fifo)
        return fifo
    }

    func expectFIFO(at url: URL) throws {
        #expect(try status(at: url) == originalStatuses[url.path])
    }

    private func status(at url: URL) throws -> DaemonFIFOStatus {
        var value = stat()
        guard lstat(url.path, &value) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return DaemonFIFOStatus(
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

private struct DaemonFIFOStatus: Equatable {
    let device: dev_t
    let inode: ino_t
    let mode: mode_t
    let links: nlink_t
    let owner: uid_t
    let group: gid_t
    let size: off_t
}
