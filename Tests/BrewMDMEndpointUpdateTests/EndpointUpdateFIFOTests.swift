import Darwin
import Dispatch
import Foundation
import Testing

@testable import BrewMDMEndpointUpdate

@Suite("Endpoint update FIFO rejection")
struct EndpointUpdateFIFOTests {
    @Test("package mapping rejects a FIFO without a peer")
    func packageMappingRejectsFIFO() throws {
        let fixture = try FIFOFixture()
        let fifo = try fixture.makeFIFO(named: "package.pkg")

        let result = try probeFIFO(fifo) {
            _ = try EndpointUpdatePackageFile(url: fifo, size: 1).mappedData()
        }

        expect(result, rejects: EndpointUpdatePackageDownloadError.rejected)
        try fixture.expectFIFO(at: fifo)
    }

    @Test("staging store policy read rejects a FIFO without a peer")
    func stagingStoreReadRejectsFIFO() throws {
        let fixture = try FIFOFixture()
        let fifo = try fixture.makeFIFO(named: "endpoint-update-stage-v1.json")
        let store = DarwinEndpointUpdateStore(
            testDirectory: fixture.directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )

        let result = try probeFIFO(fifo) {
            _ = try store.read()
        }

        expect(result, rejects: EndpointUpdateStoreError.persistence)
        try fixture.expectFIFO(at: fifo)
    }

    @Test("rollback floor read rejects a FIFO without a peer")
    func rollbackFloorReadRejectsFIFO() throws {
        let fixture = try FIFOFixture()
        let fifo = try fixture.makeFIFO(named: "endpoint-update-rollback-floor-v1")
        let store = DarwinEndpointUpdateRollbackFloorStore(
            testDirectory: fixture.directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )

        let result = try probeFIFO(fifo) {
            _ = try store.current()
        }

        expect(result, rejects: EndpointUpdateStoreError.persistence)
        try fixture.expectFIFO(at: fifo)
    }

    @Test("receipt read rejects a FIFO without a peer")
    func receiptReadRejectsFIFO() throws {
        let fixture = try FIFOFixture()
        let fifo = try fixture.makeFIFO(named: "endpoint-update-receipt-v1.json")
        let store = fixture.receiptStore()

        let result = try probeFIFO(fifo) {
            _ = try store.read()
        }

        expect(result, rejects: EndpointUpdateReceiptJournalError.persistence)
        try fixture.expectFIFO(at: fifo)
    }

    @Test("receipt compare-and-set read rejects a FIFO without a peer")
    func receiptCompareAndSetReadRejectsFIFO() throws {
        let fixture = try FIFOFixture()
        let fifo = try fixture.makeFIFO(named: "endpoint-update-receipt-v1.json")
        let store = fixture.receiptStore()

        let result = try probeFIFO(fifo) {
            _ = try store.compareAndSet(expected: nil, successor: fixture.receiptState)
        }

        expect(result, rejects: EndpointUpdateReceiptJournalError.persistence)
        try fixture.expectFIFO(at: fifo)
    }

    @Test("receipt temporary cleanup rejects a FIFO without a peer")
    func receiptTemporaryCleanupRejectsFIFO() throws {
        let fixture = try FIFOFixture()
        let fifo = try fixture.makeFIFO(named: ".endpoint-update-receipt-v1.json.tmp")
        let store = fixture.receiptStore()

        let result = try probeFIFO(fifo) {
            try store.write(fixture.receiptState)
        }

        expect(result, rejects: EndpointUpdateReceiptJournalError.persistence)
        try fixture.expectFIFO(at: fifo)
    }

    @Test("apply failure read rejects a FIFO without a peer")
    func applyFailureReadRejectsFIFO() throws {
        let fixture = try FIFOFixture()
        let fifo = try fixture.makeFIFO(named: "endpoint-update-apply-failure-v1.json")
        let store = fixture.applyFailureStore()

        let result = try probeFIFO(fifo) {
            _ = try store.read()
        }

        expect(result, rejects: EndpointUpdateStoreError.persistence)
        try fixture.expectFIFO(at: fifo)
    }

    @Test("apply failure temporary cleanup rejects a FIFO without a peer")
    func applyFailureTemporaryCleanupRejectsFIFO() throws {
        let fixture = try FIFOFixture()
        let fifo = try fixture.makeFIFO(named: ".endpoint-update-apply-failure-v1.json.tmp")
        let store = fixture.applyFailureStore()

        let result = try probeFIFO(fifo) {
            try store.write(fixture.failureDrop)
        }

        expect(result, rejects: EndpointUpdateStoreError.persistence)
        try fixture.expectFIFO(at: fifo)
    }
}

private func probeFIFO(
    _ fifo: URL,
    operation: @escaping @Sendable () throws -> Void
) throws -> Result<Void, Error> {
    let probe = FIFOProbe()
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
        if writer >= 0 {
            _ = close(writer)
        }
        _ = probe.completion.wait(timeout: .distantFuture)
    }
    #expect(completedWithoutWriter)

    guard let result = probe.result else {
        throw POSIXError(.EIO)
    }
    return result
}

private func expect<Expected: Error & Equatable>(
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

private final class FIFOProbe: @unchecked Sendable {
    let started = DispatchSemaphore(value: 0)
    let completion = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var storedResult: Result<Void, Error>?

    var result: Result<Void, Error>? {
        lock.withLock { storedResult }
    }

    func finish(_ result: Result<Void, Error>) {
        lock.withLock { storedResult = result }
        completion.signal()
    }
}

private final class FIFOFixture: @unchecked Sendable {
    let directory: URL
    let receiptState = EndpointUpdateReceiptState.stagePending(
        manifestID: "00000000-0000-4000-8000-000000000001"
    )
    let failureDrop = EndpointUpdateApplyFailureDrop(
        manifestID: "00000000-0000-4000-8000-000000000001",
        stage: .apply,
        cause: .installerFailed
    )
    private var originalFIFOStatuses = [String: FIFOStatus]()

    init() throws {
        directory = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appending(path: "brewmdm-endpoint-update-fifo-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        guard chown(directory.path, geteuid(), getegid()) == 0,
              chmod(directory.path, S_IRWXU) == 0
        else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    func makeFIFO(named name: String) throws -> URL {
        let fifo = directory.appending(path: name)
        guard mkfifo(fifo.path, S_IRUSR | S_IWUSR) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        originalFIFOStatuses[fifo.path] = try fifoStatus(at: fifo)
        return fifo
    }

    func receiptStore() -> DarwinEndpointUpdateReceiptStore {
        DarwinEndpointUpdateReceiptStore(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )
    }

    func applyFailureStore() -> DarwinEndpointUpdateApplyFailureStore {
        DarwinEndpointUpdateApplyFailureStore(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )
    }

    func expectFIFO(at url: URL) throws {
        guard let original = originalFIFOStatuses[url.path] else {
            throw POSIXError(.ENOENT)
        }
        let current = try fifoStatus(at: url)
        #expect(current == original)
    }

    private func fifoStatus(at url: URL) throws -> FIFOStatus {
        var status = stat()
        guard lstat(url.path, &status) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return FIFOStatus(
            device: status.st_dev,
            inode: status.st_ino,
            mode: status.st_mode,
            links: status.st_nlink,
            owner: status.st_uid,
            group: status.st_gid,
            size: status.st_size
        )
    }
}

private struct FIFOStatus: Equatable {
    let device: dev_t
    let inode: ino_t
    let mode: mode_t
    let links: nlink_t
    let owner: uid_t
    let group: gid_t
    let size: off_t
}
