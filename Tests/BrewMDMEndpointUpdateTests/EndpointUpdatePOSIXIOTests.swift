import BrewMDMProtocol
import CryptoKit
import Darwin
import Foundation
import Synchronization
import Testing

@testable import BrewMDMEndpointUpdate

@Suite("Endpoint update POSIX I/O EINTR retry")
struct EndpointUpdatePOSIXIOTests {
    private static let manifestID = "00000000-0000-4000-8000-000000000001"

    @Test("apply attempt store retries EINTR on flock, read, and write")
    func applyAttemptStoreRetriesEINTR() throws {
        let directory = try POSIXTestDirectory()
        let injector = SyscallFaultInjector(configuration: .init(
            flockInterrupts: 2,
            readInterruptCalls: [1, 3],
            writeInterrupts: 2,
            maxReadChunk: 16,
            maxWriteChunk: 16
        ))
        let store = DarwinEndpointUpdateApplyAttemptStore(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid(),
            syscalls: injector.syscalls()
        )

        #expect(
            try store.consumeAttempt(manifestID: Self.manifestID, maximumAttempts: 2)
                == .allowed(attempt: 1)
        )
        #expect(try store.hasFailedAttempt(manifestID: Self.manifestID))
        #expect(
            try store.consumeAttempt(manifestID: Self.manifestID, maximumAttempts: 2)
                == .allowed(attempt: 2)
        )
        try store.recordSuccess(manifestID: Self.manifestID)
        #expect(try !store.hasFailedAttempt(manifestID: Self.manifestID))

        let stats = injector.stats()
        #expect(stats.flockInterruptsInjected == 2)
        #expect(stats.readInterruptsInjected == 2)
        #expect(stats.writeInterruptsInjected == 2)
        #expect(stats.flockCalls > 2)
        #expect(stats.readCalls > 2)
        #expect(stats.writeCalls > 2)
    }

    @Test("apply attempt store maps non-EINTR flock error without retrying")
    func applyAttemptStoreMapsNonEINTRFailure() throws {
        let directory = try POSIXTestDirectory()
        let injector = SyscallFaultInjector(configuration: .init(flockError: EIO))
        let store = DarwinEndpointUpdateApplyAttemptStore(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid(),
            syscalls: injector.syscalls()
        )

        #expect(throws: EndpointUpdateApplyAttemptStoreError.persistence) {
            try store.consumeAttempt(manifestID: Self.manifestID, maximumAttempts: 2)
        }
        #expect(injector.stats().flockCalls == 1)
    }

    @Test("apply failure store retries EINTR on flock, read, and write")
    func applyFailureStoreRetriesEINTR() throws {
        let directory = try POSIXTestDirectory()
        let injector = SyscallFaultInjector(configuration: .init(
            flockInterrupts: 2,
            readInterruptCalls: [1, 3],
            writeInterrupts: 2,
            maxReadChunk: 16,
            maxWriteChunk: 16
        ))
        let store = DarwinEndpointUpdateApplyFailureStore(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid(),
            syscalls: injector.syscalls()
        )
        let drop = EndpointUpdateApplyFailureDrop(
            manifestID: Self.manifestID,
            stage: .apply,
            cause: .installerFailed
        )

        try store.write(drop)
        #expect(try store.read() == drop)
        try store.clear()
        #expect(try store.read() == nil)

        let stats = injector.stats()
        #expect(stats.flockInterruptsInjected == 2)
        #expect(stats.readInterruptsInjected == 2)
        #expect(stats.writeInterruptsInjected == 2)
        #expect(stats.flockCalls > 2)
        #expect(stats.readCalls > 2)
        #expect(stats.writeCalls > 2)
    }

    @Test("apply failure store maps non-EINTR flock error without retrying")
    func applyFailureStoreMapsNonEINTRFailure() throws {
        let directory = try POSIXTestDirectory()
        let injector = SyscallFaultInjector(configuration: .init(flockError: EIO))
        let store = DarwinEndpointUpdateApplyFailureStore(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid(),
            syscalls: injector.syscalls()
        )

        #expect(throws: EndpointUpdateStoreError.persistence) {
            _ = try store.read()
        }
        #expect(injector.stats().flockCalls == 1)
    }

    @Test("receipt store retries EINTR on flock, read, and write and preserves beforeCommit errors")
    func receiptStoreRetriesEINTR() throws {
        let directory = try POSIXTestDirectory()
        let injector = SyscallFaultInjector(configuration: .init(
            flockInterrupts: 2,
            readInterruptCalls: [1, 3],
            writeInterrupts: 2,
            maxReadChunk: 16,
            maxWriteChunk: 16
        ))
        let store = DarwinEndpointUpdateReceiptStore(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid(),
            syscalls: injector.syscalls()
        )
        let pending = EndpointUpdateReceiptState.stagePending(manifestID: Self.manifestID)
        let staged = EndpointUpdateReceiptState.staged(manifestID: Self.manifestID)

        try store.write(pending)
        #expect(try store.read() == pending)
        #expect(try store.compareAndSet(expected: pending, successor: staged))
        #expect(try store.read() == staged)

        #expect(throws: ReceiptCommitError.refused) {
            _ = try store.compareAndSet(
                expected: staged,
                successor: nil,
                beforeCommit: { throw ReceiptCommitError.refused }
            )
        }
        #expect(try store.read() == staged)

        let stats = injector.stats()
        #expect(stats.flockInterruptsInjected == 2)
        #expect(stats.readInterruptsInjected == 2)
        #expect(stats.writeInterruptsInjected == 2)
        #expect(stats.flockCalls > 2)
        #expect(stats.readCalls > 2)
        #expect(stats.writeCalls > 2)
    }

    @Test("receipt store maps non-EINTR read and write errors without retrying")
    func receiptStoreMapsNonEINTRFailure() throws {
        let directory = try POSIXTestDirectory()
        let state = EndpointUpdateReceiptState.staged(manifestID: Self.manifestID)

        let writeInjector = SyscallFaultInjector(configuration: .init(writeError: EIO))
        let writeFailing = DarwinEndpointUpdateReceiptStore(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid(),
            syscalls: writeInjector.syscalls()
        )
        #expect(throws: EndpointUpdateReceiptJournalError.persistence) {
            try writeFailing.write(state)
        }
        #expect(writeInjector.stats().writeCalls == 1)

        try DarwinEndpointUpdateReceiptStore(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        ).write(state)

        let readInjector = SyscallFaultInjector(configuration: .init(readError: EIO))
        let readFailing = DarwinEndpointUpdateReceiptStore(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid(),
            syscalls: readInjector.syscalls()
        )
        #expect(throws: EndpointUpdateReceiptJournalError.persistence) {
            _ = try readFailing.read()
        }
        #expect(readInjector.stats().readCalls == 1)
    }

    @Test("staging store and root reader retry EINTR on flock, read, and write")
    func stagingStoreAndRootReaderRetryEINTR() throws {
        let directory = try POSIXTestDirectory()
        let staged = try makeSmallStagedPackage()
        let writerInjector = SyscallFaultInjector(configuration: .init(
            flockInterrupts: 2,
            readInterruptCalls: [1, 3],
            writeInterrupts: 2,
            maxReadChunk: 16,
            maxWriteChunk: 16
        ))
        let writer = DarwinEndpointUpdateStore(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid(),
            syscalls: writerInjector.syscalls()
        )

        try writer.replace(staged)
        #expect(try writer.read() == staged)

        let readerInjector = SyscallFaultInjector(configuration: .init(
            flockInterrupts: 2,
            readInterruptCalls: [1, 3],
            maxReadChunk: 16
        ))
        let reader = DarwinEndpointUpdateRootStagedPackageReader(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid(),
            syscalls: readerInjector.syscalls()
        )
        #expect(try reader.read() == staged)

        try writer.clear()
        #expect(try writer.read() == nil)

        let writerStats = writerInjector.stats()
        #expect(writerStats.flockInterruptsInjected == 2)
        #expect(writerStats.readInterruptsInjected == 2)
        #expect(writerStats.writeInterruptsInjected == 2)

        let readerStats = readerInjector.stats()
        #expect(readerStats.flockInterruptsInjected == 2)
        #expect(readerStats.readInterruptsInjected == 2)
    }

    @Test("staging store maps non-EINTR flock and read errors without retrying")
    func stagingStoreMapsNonEINTRFailure() throws {
        let directory = try POSIXTestDirectory()
        let staged = try makeSmallStagedPackage()

        let flockInjector = SyscallFaultInjector(configuration: .init(flockError: EIO))
        let flockFailing = DarwinEndpointUpdateStore(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid(),
            syscalls: flockInjector.syscalls()
        )
        #expect(throws: EndpointUpdateStoreError.persistence) {
            try flockFailing.replace(staged)
        }
        #expect(flockInjector.stats().flockCalls == 1)

        try DarwinEndpointUpdateStore(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        ).replace(staged)

        let readInjector = SyscallFaultInjector(configuration: .init(readError: EIO))
        let readFailing = DarwinEndpointUpdateStore(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid(),
            syscalls: readInjector.syscalls()
        )
        #expect(throws: EndpointUpdateStoreError.persistence) {
            _ = try readFailing.read()
        }
        #expect(readInjector.stats().readCalls == 1)
    }

    @Test("rollback floor store retries EINTR on flock, write, body read, and trailing EOF read")
    func rollbackFloorStoreRetriesEINTR() throws {
        let directory = try POSIXTestDirectory()
        // For "100" (3 bytes) with maxReadChunk = 1:
        // call 1 = EINTR (body), calls 2..4 = 3 body bytes, call 5 = EINTR (trailing EOF), call 6 = 0 (EOF).
        let injector = SyscallFaultInjector(configuration: .init(
            flockInterrupts: 2,
            readInterruptCalls: [1, 5],
            writeInterrupts: 2,
            maxReadChunk: 1,
            maxWriteChunk: 1
        ))
        let store = DarwinEndpointUpdateRollbackFloorStore(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid(),
            syscalls: injector.syscalls()
        )

        #expect(try store.advance(to: 100) == .advanced)
        #expect(try store.current() == 100)
        #expect(try store.advance(to: 101) == .advanced)
        #expect(try store.current() == 101)

        let stats = injector.stats()
        #expect(stats.flockInterruptsInjected == 2)
        #expect(stats.readInterruptsInjected == 2)
        #expect(stats.writeInterruptsInjected == 2)
        #expect(stats.flockCalls > 2)
        #expect(stats.readCalls >= 6)
        #expect(stats.writeCalls > 2)
    }

    @Test("rollback floor store maps non-EINTR flock error without retrying")
    func rollbackFloorStoreMapsNonEINTRFailure() throws {
        let directory = try POSIXTestDirectory()
        let injector = SyscallFaultInjector(configuration: .init(flockError: EIO))
        let store = DarwinEndpointUpdateRollbackFloorStore(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid(),
            syscalls: injector.syscalls()
        )

        #expect(throws: EndpointUpdateStoreError.persistence) {
            _ = try store.advance(to: 100)
        }
        #expect(injector.stats().flockCalls == 1)
    }

    @Test("gatekeeper assessor retries EINTR on flock and write and preserves rejected verdicts")
    func gatekeeperAssessorRetriesEINTR() throws {
        let directory = try POSIXTestDirectory()
        let packageBytes = Data("synthetic-installer-package-payload".utf8)
        let sourcePackage = try POSIXTemporaryPackageFile(data: packageBytes)
        let injector = SyscallFaultInjector(configuration: .init(
            flockInterrupts: 2,
            writeInterrupts: 2,
            maxWriteChunk: 8
        ))
        let observedBytes = Mutex<Data?>(nil)
        let assessor = DarwinEndpointUpdateGatekeeperAssessor(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid(),
            syscalls: injector.syscalls(),
            evaluatePackage: { packageURL in
                let data = try Data(contentsOf: packageURL)
                observedBytes.withLock { $0 = data }
                return EndpointUpdateGatekeeperAssessment(developerTeamIdentifier: "ABCDE12345")
            }
        )

        let assessment = try assessor.assessInstallerPackage(sourcePackage.file)
        #expect(assessment == EndpointUpdateGatekeeperAssessment(developerTeamIdentifier: "ABCDE12345"))
        #expect(observedBytes.withLock { $0 } == packageBytes)
        #expect(!FileManager.default.fileExists(
            atPath: directory.path + "/.endpoint-update-assessment-v1.pkg"
        ))

        let stats = injector.stats()
        #expect(stats.flockInterruptsInjected == 2)
        #expect(stats.writeInterruptsInjected == 2)
        #expect(stats.flockCalls > 2)
        #expect(stats.writeCalls > 2)

        let rejectingAssessor = DarwinEndpointUpdateGatekeeperAssessor(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid(),
            syscalls: .live,
            evaluatePackage: { _ in throw EndpointUpdatePackageAssessmentError.rejected }
        )
        #expect(throws: EndpointUpdatePackageAssessmentError.rejected) {
            _ = try rejectingAssessor.assessInstallerPackage(sourcePackage.file)
        }
    }

    @Test("gatekeeper assessor maps non-EINTR flock and write errors without retrying")
    func gatekeeperAssessorMapsNonEINTRFailure() throws {
        let directory = try POSIXTestDirectory()
        let sourcePackage = try POSIXTemporaryPackageFile(data: Data("payload".utf8))

        let flockInjector = SyscallFaultInjector(configuration: .init(flockError: EIO))
        let flockFailing = DarwinEndpointUpdateGatekeeperAssessor(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid(),
            syscalls: flockInjector.syscalls(),
            evaluatePackage: { _ in EndpointUpdateGatekeeperAssessment(developerTeamIdentifier: "ABCDE12345") }
        )
        #expect(throws: EndpointUpdatePackageAssessmentError.persistence) {
            _ = try flockFailing.assessInstallerPackage(sourcePackage.file)
        }
        #expect(flockInjector.stats().flockCalls == 1)

        let writeInjector = SyscallFaultInjector(configuration: .init(writeError: ENOSPC))
        let writeFailing = DarwinEndpointUpdateGatekeeperAssessor(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid(),
            syscalls: writeInjector.syscalls(),
            evaluatePackage: { _ in EndpointUpdateGatekeeperAssessment(developerTeamIdentifier: "ABCDE12345") }
        )
        #expect(throws: EndpointUpdatePackageAssessmentError.persistence) {
            _ = try writeFailing.assessInstallerPackage(sourcePackage.file)
        }
        #expect(writeInjector.stats().writeCalls == 1)
    }

    @Test("package downloader retries EINTR on write and maps non-EINTR write errors to persistence")
    func packageDownloaderRetriesEINTR() async throws {
        let directory = try POSIXTestDirectory()
        let stagedInput = try makeSmallStagedPackage()
        let manifestTransport = try JSONEncoder().encode(stagedInput.manifest)
        let midpoint = stagedInput.packageData.count / 2
        let chunks = [
            Data(stagedInput.packageData.prefix(midpoint)),
            Data(stagedInput.packageData.dropFirst(midpoint)),
        ]

        let injector = SyscallFaultInjector(configuration: .init(
            writeInterrupts: 2,
            maxWriteChunk: 4
        ))
        let store = InMemoryEndpointUpdateStore()
        let stager = makeTestStager(manifest: stagedInput.manifest, store: store)
        let transport = POSIXDownloadTransport(
            contentLength: stagedInput.manifest.packageSizeBytes,
            chunks: chunks
        )
        let downloader = EndpointUpdatePackageDownloader(
            transport: transport,
            temporaryDirectory: directory.path,
            syscalls: injector.syscalls()
        )

        let staged = try await downloader.downloadAndStage(
            manifestTransport: manifestTransport,
            stager: stager,
            assessor: POSIXAcceptingAssessor()
        )
        #expect(staged == stagedInput)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)

        let stats = injector.stats()
        #expect(stats.writeInterruptsInjected == 2)
        #expect(stats.writeCalls > 2)

        let failingInjector = SyscallFaultInjector(configuration: .init(writeError: ENOSPC))
        let failingStore = InMemoryEndpointUpdateStore()
        let failingStager = makeTestStager(manifest: stagedInput.manifest, store: failingStore)
        let failingDownloader = EndpointUpdatePackageDownloader(
            transport: POSIXDownloadTransport(
                contentLength: stagedInput.manifest.packageSizeBytes,
                chunks: chunks
            ),
            temporaryDirectory: directory.path,
            syscalls: failingInjector.syscalls()
        )

        await #expect(throws: EndpointUpdatePackageDownloadError.persistence) {
            try await failingDownloader.downloadAndStage(
                manifestTransport: manifestTransport,
                stager: failingStager,
                assessor: POSIXAcceptingAssessor()
            )
        }
        #expect(failingInjector.stats().writeCalls == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    @Test("POSIX I/O helpers handle empty writes, zero-byte writes, bounds, and absent locks safely")
    func posixIOHelperEdgeCases() throws {
        let directory = try POSIXTestDirectory()
        let filePath = directory.path + "/edge-cases.bin"
        let descriptor = open(
            filePath,
            O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC,
            S_IRUSR | S_IWUSR
        )
        try #require(descriptor >= 0)
        defer { _ = close(descriptor) }

        let emptyWriteInjector = SyscallFaultInjector(configuration: .init())
        try EndpointUpdatePOSIXIO.writeAll(
            Data(),
            to: descriptor,
            syscalls: emptyWriteInjector.syscalls()
        )
        #expect(emptyWriteInjector.stats().writeCalls == 0)

        let zeroWriteSyscalls = EndpointUpdatePOSIXSyscalls(write: { _, _, _ in 0 })
        #expect(throws: EndpointUpdatePOSIXIOError.persistence) {
            try EndpointUpdatePOSIXIO.writeAll(
                Data("x".utf8),
                to: descriptor,
                syscalls: zeroWriteSyscalls
            )
        }

        try EndpointUpdatePOSIXIO.writeAll(Data("abcdef".utf8), to: descriptor)

        #expect(lseek(descriptor, 0, SEEK_SET) == 0)
        #expect(throws: EndpointUpdatePOSIXIOError.persistence) {
            _ = try EndpointUpdatePOSIXIO.readAll(descriptor, maximumBytes: 4)
        }

        #expect(lseek(descriptor, 0, SEEK_SET) == 0)
        #expect(throws: EndpointUpdatePOSIXIOError.persistence) {
            _ = try EndpointUpdatePOSIXIO.readExact(descriptor, expectedSize: 4)
        }

        #expect(lseek(descriptor, 0, SEEK_SET) == 0)
        #expect(throws: EndpointUpdatePOSIXIOError.persistence) {
            _ = try EndpointUpdatePOSIXIO.readExact(descriptor, expectedSize: 10)
        }

        let lockSafety = EndpointUpdateFileSafetyPolicy(
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid(),
            modeMask: 0o7777,
            size: .any
        )
        #expect(throws: EndpointUpdatePOSIXIOError.lockAbsent) {
            try EndpointUpdatePOSIXIO.withExclusiveDirectoryLock(
                configuration: EndpointUpdateDirectoryLockConfiguration(
                    directory: directory.path,
                    lockName: ".missing.lock",
                    expectedOwnerID: geteuid(),
                    expectedGroupID: getegid(),
                    directoryMode: .ownerOnly,
                    lockFile: .existingOnly(lockSafety)
                )
            ) { _ in }
        }
        #expect(!FileManager.default.fileExists(atPath: directory.path + "/.missing.lock"))
    }
}

private enum ReceiptCommitError: Error, Equatable, Sendable {
    case refused
}

private struct SyscallFaultConfiguration: Sendable {
    var flockInterrupts = 0
    var readInterruptCalls: Set<Int> = []
    var writeInterrupts = 0
    var flockError: Int32?
    var readError: Int32?
    var writeError: Int32?
    var maxReadChunk: Int?
    var maxWriteChunk: Int?
}

private struct SyscallFaultStats: Sendable {
    let flockCalls: Int
    let flockInterruptsInjected: Int
    let readCalls: Int
    let readInterruptsInjected: Int
    let writeCalls: Int
    let writeInterruptsInjected: Int
}

private struct SyscallStepDecision: Sendable {
    let error: Int32?
    let chunkLimit: Int?
}

private final class SyscallFaultInjector: Sendable {
    private struct State: Sendable {
        var flockInterruptsRemaining: Int
        var readInterruptCalls: Set<Int>
        var writeInterruptsRemaining: Int
        let flockError: Int32?
        let readError: Int32?
        let writeError: Int32?
        let maxReadChunk: Int?
        let maxWriteChunk: Int?
        var flockCalls = 0
        var flockInterruptsInjected = 0
        var readCalls = 0
        var readInterruptsInjected = 0
        var writeCalls = 0
        var writeInterruptsInjected = 0
    }

    private let state: Mutex<State>

    init(configuration: SyscallFaultConfiguration) {
        state = Mutex(State(
            flockInterruptsRemaining: configuration.flockInterrupts,
            readInterruptCalls: configuration.readInterruptCalls,
            writeInterruptsRemaining: configuration.writeInterrupts,
            flockError: configuration.flockError,
            readError: configuration.readError,
            writeError: configuration.writeError,
            maxReadChunk: configuration.maxReadChunk,
            maxWriteChunk: configuration.maxWriteChunk
        ))
    }

    func syscalls() -> EndpointUpdatePOSIXSyscalls {
        EndpointUpdatePOSIXSyscalls(
            flock: { [self] descriptor, operation in
                if operation == LOCK_EX {
                    let error = state.withLock { state -> Int32? in
                        state.flockCalls += 1
                        if state.flockInterruptsRemaining > 0 {
                            state.flockInterruptsRemaining -= 1
                            state.flockInterruptsInjected += 1
                            return EINTR
                        }
                        return state.flockError
                    }
                    if let error {
                        errno = error
                        return -1
                    }
                }
                return Darwin.flock(descriptor, operation)
            },
            read: { [self] descriptor, buffer, count in
                let decision = state.withLock { state -> SyscallStepDecision in
                    state.readCalls += 1
                    if state.readInterruptCalls.remove(state.readCalls) != nil {
                        state.readInterruptsInjected += 1
                        return SyscallStepDecision(error: EINTR, chunkLimit: nil)
                    }
                    return SyscallStepDecision(error: state.readError, chunkLimit: state.maxReadChunk)
                }
                if let error = decision.error {
                    errno = error
                    return -1
                }
                let requested = decision.chunkLimit.map { min(count, $0) } ?? count
                return Darwin.read(descriptor, buffer, requested)
            },
            write: { [self] descriptor, buffer, count in
                let decision = state.withLock { state -> SyscallStepDecision in
                    state.writeCalls += 1
                    if state.writeInterruptsRemaining > 0 {
                        state.writeInterruptsRemaining -= 1
                        state.writeInterruptsInjected += 1
                        return SyscallStepDecision(error: EINTR, chunkLimit: nil)
                    }
                    return SyscallStepDecision(error: state.writeError, chunkLimit: state.maxWriteChunk)
                }
                if let error = decision.error {
                    errno = error
                    return -1
                }
                let requested = decision.chunkLimit.map { min(count, $0) } ?? count
                return Darwin.write(descriptor, buffer, requested)
            }
        )
    }

    func stats() -> SyscallFaultStats {
        state.withLock { state in
            SyscallFaultStats(
                flockCalls: state.flockCalls,
                flockInterruptsInjected: state.flockInterruptsInjected,
                readCalls: state.readCalls,
                readInterruptsInjected: state.readInterruptsInjected,
                writeCalls: state.writeCalls,
                writeInterruptsInjected: state.writeInterruptsInjected
            )
        }
    }
}

private final class POSIXTestDirectory {
    let path: String

    init() throws {
        let url = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("brewmdm-posix-io-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        guard chown(url.path, geteuid(), getegid()) == 0,
              chmod(url.path, S_IRWXU) == 0
        else {
            try? FileManager.default.removeItem(at: url)
            throw POSIXError(.EPERM)
        }
        path = url.path
    }

    deinit {
        try? FileManager.default.removeItem(atPath: path)
    }
}

private final class POSIXTemporaryPackageFile {
    let file: EndpointUpdatePackageFile

    init(data: Data) throws {
        let url = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("brewmdm-posix-pkg-\(UUID().uuidString).pkg")
        try data.write(to: url, options: .withoutOverwriting)
        guard chown(url.path, geteuid(), getegid()) == 0,
              chmod(url.path, S_IRUSR | S_IWUSR) == 0
        else {
            try? FileManager.default.removeItem(at: url)
            throw POSIXError(.EPERM)
        }
        file = EndpointUpdatePackageFile(url: url, size: UInt64(data.count))
    }

    deinit {
        try? FileManager.default.removeItem(at: file.url)
    }
}

private func makeSmallStagedPackage() throws -> EndpointUpdateStagedPackage {
    let packageData = Data("synthetic-endpoint-update-package-bytes".utf8)
    var manifest = try endpointUpdateTestVector().manifest
    manifest.packageSizeBytes = UInt64(packageData.count)
    manifest.packageSha256 = DeviceAuthenticationProtocolV1.encodeCanonicalBase64URL(
        Data(SHA256.hash(data: packageData))
    )
    return EndpointUpdateStagedPackage(manifest: manifest, packageData: packageData)
}

private func makeTestStager(
    manifest: EndpointUpdateManifestV1,
    store: InMemoryEndpointUpdateStore
) -> EndpointUpdateStager<InMemoryEndpointUpdateStore, POSIXAcceptingVerifier> {
    EndpointUpdateStager(
        store: store,
        verifier: POSIXAcceptingVerifier(),
        target: EndpointUpdateTarget(
            packageIdentifier: manifest.packageIdentifier,
            developerTeamIdentifier: manifest.developerTeamIdentifier,
            agentVersion: manifest.compatibility.minimumAgentVersion,
            macOSVersion: manifest.compatibility.minimumMacOSVersion
        ),
        now: { manifest.issuedAt }
    )
}

private struct POSIXAcceptingVerifier: EndpointUpdateSignatureVerifier {
    func verifyManifest(_: EndpointUpdateManifestV1) -> Bool { true }
    func verifyRollbackDirective(_: RollbackDirectiveV1) -> Bool { true }
    func carriesProjectReleaseRoot(_: String) -> Bool { true }
    var trustLineage: EndpointUpdateTrustLineage { .testOnly }
}

private struct POSIXAcceptingAssessor: EndpointUpdatePackageAssessing {
    func assess(
        packageFile: EndpointUpdatePackageFile,
        manifest: EndpointUpdateManifestV1
    ) throws -> EndpointUpdatePackageAssessment {
        EndpointUpdatePackageAssessment(
            packageIdentifier: manifest.packageIdentifier,
            developerTeamIdentifier: manifest.developerTeamIdentifier,
            releaseVersion: manifest.releaseVersion
        )
    }
}

private actor POSIXDownloadTransport: EndpointUpdatePackageTransport {
    private let contentLength: UInt64
    private let chunks: [Data]

    init(contentLength: UInt64, chunks: [Data]) {
        self.contentLength = contentLength
        self.chunks = chunks
    }

    func get(path: String) async throws -> EndpointUpdatePackageResponse {
        let payloadChunks = chunks
        let stream = AsyncThrowingStream<Data, Error> { continuation in
            for chunk in payloadChunks {
                continuation.yield(chunk)
            }
            continuation.finish()
        }
        return EndpointUpdatePackageResponse(
            head: EndpointUpdatePackageResponseHead(
                status: 200,
                contentType: "application/octet-stream",
                contentEncoding: nil,
                cacheControl: "no-store",
                contentLength: contentLength,
                redirected: false
            ),
            body: stream
        )
    }
}
