import Darwin
import Dispatch
import Foundation
import Testing
@testable import BrewMDMDaemon
@testable import BrewMDMHomebrewOwnership

@Suite("BrewMDM install-state store")
struct BrewMDMInstallStateStoreTests {
    @Test("writes atomically and reads its exact provenance back")
    func writesAndReadsBack() throws {
        let fixture = try InstallStateFixture()
        let store = fixture.store()
        let first = fixture.state(createdAccount: true, suffix: "one")
        let second = fixture.state(createdAccount: false, suffix: "two")

        try store.write(first)
        #expect(try store.read() == first)
        try store.write(second)
        #expect(try store.read() == second)
        #expect(!FileManager.default.fileExists(atPath: fixture.temporaryURL.path))
    }

    @Test(arguments: [InstallStateMutation.corrupt, .trailing, .unknownVersion, .duplicateEntry])
    func rejectsMalformedCodecData(_ mutation: InstallStateMutation) throws {
        let fixture = try InstallStateFixture()
        let store = fixture.store()
        try store.write(fixture.state())
        var data = try Data(contentsOf: fixture.stateURL)
        try mutation.apply(to: &data)
        try data.write(to: fixture.stateURL, options: .atomic)
        try fixture.secureStateFile()

        #expect(throws: BrewMDMInstallStateError.corrupt) { try store.read() }
    }

    @Test("rejects a symlink in place of the state record")
    func rejectsSymlinkedStatePath() throws {
        let fixture = try InstallStateFixture()
        let store = fixture.store()
        try store.write(fixture.state())
        try FileManager.default.removeItem(at: fixture.stateURL)
        let replacement = fixture.directory.appending(path: "replacement")
        try Data([0]).write(to: replacement)
        try FileManager.default.createSymbolicLink(at: fixture.stateURL, withDestinationURL: replacement)

        #expect(throws: BrewMDMInstallStateError.unsafePath) { try store.read() }
    }

    @Test("rejects state records owned by another expected identity without root")
    func rejectsWrongOwnerWithoutRoot() throws {
        let fixture = try InstallStateFixture()
        let store = fixture.store()
        try store.write(fixture.state())
        let otherOwner = UInt32(geteuid()) == UInt32.max ? 0 : UInt32(geteuid()) + 1
        let reader = DarwinBrewMDMInstallStateStore(
            testDirectory: fixture.directory.path,
            expectedStateOwnerID: otherOwner
        )

        #expect(throws: BrewMDMInstallStateError.unsafePath) { try reader.read() }
    }

    @Test("rejects state records with permissions beyond root-only read/write")
    func rejectsWrongMode() throws {
        let fixture = try InstallStateFixture()
        let store = fixture.store()
        try store.write(fixture.state())
        #expect(chmod(fixture.stateURL.path, S_IRUSR | S_IWUSR | S_IRGRP) == 0)

        #expect(throws: BrewMDMInstallStateError.unsafePath) { try store.read() }
    }

    @Test("an exclusive temporary collision leaves the prior state intact")
    func exclusiveTemporaryCollisionPreservesState() throws {
        let fixture = try InstallStateFixture()
        let store = fixture.store()
        let original = fixture.state(suffix: "original")
        try store.write(original)
        try Data([0x7F]).write(to: fixture.temporaryURL)

        #expect(throws: BrewMDMInstallStateError.persistence) {
            try store.write(fixture.state(suffix: "replacement"))
        }
        #expect(try store.read() == original)
    }

    @Test("a torn partial temporary write is discarded and cannot replace prior state")
    func partialWritePreservesStateAndCleansTemporary() throws {
        let fixture = try InstallStateFixture()
        let originalStore = fixture.store()
        let original = fixture.state(suffix: "original")
        try originalStore.write(original)
        let calls = InstallStateCallCounter()
        let systemCalls = fixture.systemCalls(write: { descriptor, bytes, count in
            calls.value += 1
            return calls.value == 1 ? Darwin.write(descriptor, bytes, min(count, 1)) : -1
        })
        let store = fixture.store(systemCalls: systemCalls)

        #expect(throws: BrewMDMInstallStateError.persistence) {
            try store.write(fixture.state(suffix: "replacement"))
        }
        #expect(try originalStore.read() == original)
        #expect(!FileManager.default.fileExists(atPath: fixture.temporaryURL.path))
    }

    @Test("a substituted post-rename record fails exact read-back validation")
    func substitutedDataFailsReadBack() throws {
        let fixture = try InstallStateFixture()
        let substituted = fixture.state(suffix: "substituted")
        let substituteURL = fixture.directory.appending(path: "substitute")
        let donor = fixture.directory.appending(path: "donor")
        let donorStore = fixture.store(directory: donor)
        try FileManager.default.createDirectory(at: donor, withIntermediateDirectories: true)
        try fixture.secureDirectory(donor)
        try donorStore.write(substituted)
        try FileManager.default.copyItem(at: donor.appending(path: "install-state.v1"), to: substituteURL)
        try fixture.secureStateFile(substituteURL)
        let systemCalls = fixture.systemCalls(rename: { from, to in
            guard Darwin.renameat(from, ".install-state.v1.tmp", to, "install-state.v1") == 0 else { return -1 }
            do {
                try FileManager.default.removeItem(at: fixture.stateURL)
                try FileManager.default.copyItem(at: substituteURL, to: fixture.stateURL)
                try fixture.secureStateFile()
                return 0
            } catch {
                return -1
            }
        })
        let store = fixture.store(systemCalls: systemCalls)

        #expect(throws: BrewMDMInstallStateError.persistence) {
            try store.write(fixture.state(suffix: "intended"))
        }
        #expect(try fixture.store().read() == substituted)
    }

    @Test("fsync and rename failures preserve the previous state and clean temporary data")
    func durabilityFailuresPreserveState() throws {
        let fixture = try InstallStateFixture()
        let original = fixture.state(suffix: "original")
        let originalStore = fixture.store()
        try originalStore.write(original)

        let fsyncFailing = fixture.store(systemCalls: fixture.systemCalls(fsync: { _ in -1 }))
        #expect(throws: BrewMDMInstallStateError.persistence) {
            try fsyncFailing.write(fixture.state(suffix: "fsync"))
        }
        #expect(try originalStore.read() == original)
        #expect(!FileManager.default.fileExists(atPath: fixture.temporaryURL.path))

        let renameFailing = fixture.store(systemCalls: fixture.systemCalls(rename: { _, _ in -1 }))
        #expect(throws: BrewMDMInstallStateError.persistence) {
            try renameFailing.write(fixture.state(suffix: "rename"))
        }
        #expect(try originalStore.read() == original)
        #expect(!FileManager.default.fileExists(atPath: fixture.temporaryURL.path))
    }

    @Test("remove is idempotent and read-back remains absent")
    func removeIsIdempotent() throws {
        let fixture = try InstallStateFixture()
        let store = fixture.store()
        try store.write(fixture.state())
        try store.remove()
        try store.remove()

        #expect(throws: BrewMDMInstallStateError.absent) { try store.read() }
    }

    @Test("write and remove wait for the fixed exclusive installer lock")
    func writesAndRemovesSerializeAcrossStoreInstances() throws {
        let fixture = try InstallStateFixture()
        let first = fixture.store()
        let second = fixture.store()
        let gate = InstallStateOperationGate()

        DispatchQueue.global().async {
            try? first.withExclusiveOperation {
                gate.lockHeld.signal()
                _ = gate.releaseLock.wait(timeout: .distantFuture)
            }
        }
        #expect(gate.lockHeld.wait(timeout: .now() + 1) == .success)

        DispatchQueue.global().async {
            try? second.write(fixture.state(suffix: "serialized"))
            gate.operationCompleted.signal()
        }
        #expect(gate.operationCompleted.wait(timeout: .now()) == .timedOut)
        gate.releaseLock.signal()
        #expect(gate.operationCompleted.wait(timeout: .now() + 1) == .success)

        DispatchQueue.global().async {
            try? first.withExclusiveOperation {
                gate.lockHeld.signal()
                _ = gate.releaseLock.wait(timeout: .distantFuture)
            }
        }
        #expect(gate.lockHeld.wait(timeout: .now() + 1) == .success)
        DispatchQueue.global().async {
            try? second.remove()
            gate.operationCompleted.signal()
        }
        #expect(gate.operationCompleted.wait(timeout: .now()) == .timedOut)
        gate.releaseLock.signal()
        #expect(gate.operationCompleted.wait(timeout: .now() + 1) == .success)
    }
}

enum InstallStateMutation: CaseIterable {
    case corrupt
    case trailing
    case unknownVersion
    case duplicateEntry

    func apply(to data: inout Data) throws {
        switch self {
        case .corrupt:
            data[0] ^= 0xFF
        case .trailing:
            data.append(0)
        case .unknownVersion:
            data[4] = 0xFF
        case .duplicateEntry:
            let headerLength = 10
            guard data.count > headerLength else { throw FixtureError.invalidCodecData }
            let entry = data[headerLength...]
            data.replaceSubrange(6..<10, with: [0, 0, 0, 2])
            data.append(contentsOf: entry)
        }
    }
}

private enum FixtureError: Error {
    case invalidCodecData
}

private final class InstallStateCallCounter: @unchecked Sendable {
    var value = 0
}

private final class InstallStateOperationGate: @unchecked Sendable {
    let lockHeld = DispatchSemaphore(value: 0)
    let releaseLock = DispatchSemaphore(value: 0)
    let operationCompleted = DispatchSemaphore(value: 0)
}

private final class InstallStateFixture: @unchecked Sendable {
    let directory: URL
    var stateURL: URL { directory.appending(path: "install-state.v1") }
    var temporaryURL: URL { directory.appending(path: ".install-state.v1.tmp") }

    init() throws {
        directory = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appending(path: "brewmdm-install-state-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try secureDirectory(directory)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func store(
        directory: URL? = nil,
        systemCalls: BrewMDMInstallStateStoreSystemCalls = .live
    ) -> DarwinBrewMDMInstallStateStore {
        DarwinBrewMDMInstallStateStore(testDirectory: (directory ?? self.directory).path, systemCalls: systemCalls)
    }

    func state(createdAccount: Bool = true, suffix: String = "state") -> BrewMDMInstallState {
        BrewMDMInstallState(
            createdAccount: createdAccount,
            ownership: HomebrewOwnershipSnapshot(entries: [
                HomebrewOwnershipEntry(
                    path: "/opt/homebrew/\(suffix)",
                    kind: .regularFile,
                    owner: "installer",
                    group: "staff",
                    ownerID: UInt32(geteuid()),
                    groupID: UInt32(getegid()),
                    stableIdentity: .init(deviceID: 1, inode: 2)
                ),
            ])
        )
    }

    func systemCalls(
        write: @escaping @Sendable (Int32, UnsafeRawPointer?, Int) -> Int = { Darwin.write($0, $1, $2) },
        fsync: @escaping @Sendable (Int32) -> Int32 = { Darwin.fsync($0) },
        rename: @escaping @Sendable (Int32, Int32) -> Int32 = {
            Darwin.renameat($0, ".install-state.v1.tmp", $1, "install-state.v1")
        }
    ) -> BrewMDMInstallStateStoreSystemCalls {
        .init(write: write, fsync: fsync, rename: rename)
    }

    func secureDirectory(_ url: URL) throws {
        guard chown(url.path, geteuid(), getegid()) == 0,
              chmod(url.path, S_IRWXU) == 0
        else { throw POSIXError(.EPERM) }
    }

    func secureStateFile(_ url: URL? = nil) throws {
        guard chmod((url ?? stateURL).path, S_IRUSR | S_IWUSR) == 0 else { throw POSIXError(.EPERM) }
    }
}
