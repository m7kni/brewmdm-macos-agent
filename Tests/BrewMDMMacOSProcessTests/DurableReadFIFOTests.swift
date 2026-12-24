import Darwin
import Dispatch
import Foundation
import Testing
import BrewMDMProtocol

@testable import BrewMDMMacOSProcess

// The report latch serialises all directories on one process lock. Give each
// timed latch probe its own process so another fixture's fsync cannot delay the read.
@Suite("operation durable FIFO rejection")
struct DurableReadFIFOTests {
    @Test("remote operation journal rejects a FIFO without a peer")
    func remoteJournalRejectsFIFO() throws {
        let fixture = try ProcessFIFOFixture()
        let fifo = try fixture.makeFIFO(named: "homebrew-remote-operation.v1")
        let journal = DarwinHomebrewRemoteOperationJournal(testDirectory: fixture.directory.path)

        let result = try probeProcessFIFO(fifo) { _ = try journal.read() }

        expectProcessFIFO(result, rejects: HomebrewRemoteOperationJournalError.unavailable)
        try fixture.expectFIFO(at: fifo)
    }

    @Test("containment report read rejects a FIFO without a peer")
    func containmentReportReadRejectsFIFO() async {
        await #expect(processExitsWith: .success) {
            let fixture = try ProcessFIFOFixture()
            let fifo = try fixture.makeFIFO(named: "homebrew-containment-report.v1.pending")
            let latch = fixture.latch()

            let result = try probeProcessFIFO(fifo) { _ = try latch.pendingReport() }

            expectProcessFIFO(result, rejects: HomebrewContainmentReportLatchError.invalidState)
            try fixture.expectFIFO(at: fifo)
        }
    }

    @Test("containment temporary cleanup rejects a FIFO without a peer")
    func containmentTemporaryCleanupRejectsFIFO() async {
        await #expect(processExitsWith: .success) {
            let fixture = try ProcessFIFOFixture()
            let fifo = try fixture.makeFIFO(named: ".homebrew-containment-report.v1.pending.tmp")
            let latch = fixture.latch()

            let result = try probeProcessFIFO(fifo) {
                try latch.retain(try fifoContainmentReport(
                    executionID: "20000000-0000-4000-8000-000000000099"
                ))
            }

            expectProcessFIFO(result, rejects: HomebrewContainmentReportLatchError.invalidState)
            try fixture.expectFIFO(at: fifo)
        }
    }
}

private func fifoContainmentReport(executionID: String) throws -> HomebrewContainmentReportV1 {
    let digest = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
        Data(repeating: 0x41, count: Int(HomebrewContainmentReportV1Limits.digestBytes))
    )
    let report = HomebrewContainmentReportV1(
        executionId: executionID,
        operation: .install,
        target: HomebrewPackageReferenceV1(kind: .formula, identity: "homebrew/core/git"),
        effectiveRevision: 1,
        authenticatedEnvelopeDigest: digest,
        planDigest: digest,
        preStateDigest: digest,
        postStateDigest: nil,
        outcome: .targetDenied,
        unexpectedChanges: []
    )
    _ = try buildHomebrewContainmentReportBytesV1(report)
    return report
}

private func probeProcessFIFO(
    _ fifo: URL,
    operation: @escaping @Sendable () throws -> Void
) throws -> Result<Void, Error> {
    let probe = ProcessFIFOProbe()
    Thread.detachNewThread {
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

private func expectProcessFIFO<Expected: Error & Equatable>(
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

private final class ProcessFIFOProbe: @unchecked Sendable {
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

private final class ProcessFIFOFixture: @unchecked Sendable {
    let directory: URL
    private var originalStatuses = [String: ProcessFIFOStatus]()

    init() throws {
        directory = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appending(path: "brewmdm-process-fifo-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        guard chown(directory.path, geteuid(), getegid()) == 0,
              chmod(directory.path, S_IRWXU) == 0
        else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func latch() -> DarwinHomebrewContainmentReportLatch {
        DarwinHomebrewContainmentReportLatch(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )
    }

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

    private func status(at url: URL) throws -> ProcessFIFOStatus {
        var value = stat()
        guard lstat(url.path, &value) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return ProcessFIFOStatus(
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

private struct ProcessFIFOStatus: Equatable {
    let device: dev_t
    let inode: ino_t
    let mode: mode_t
    let links: nlink_t
    let owner: uid_t
    let group: gid_t
    let size: off_t
}
