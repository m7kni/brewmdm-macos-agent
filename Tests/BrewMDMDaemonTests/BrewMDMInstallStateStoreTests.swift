import Darwin
import Dispatch
import Foundation
import Synchronization
import Testing
@testable import BrewMDMDaemon
@testable import BrewMDMHomebrewOwnership

@Suite("BrewMDM install-state store")
struct BrewMDMInstallStateStoreTests {
    @Test("The install record shared by 0.3.62 and 0.3.63 survives a full disk and a later upgrade")
    func upgradeAfterDiskFull() throws {
        let fixture = try InstallStateFixture()
        let prior = fixture.state(suffix: "prior")
        try fixture.writeLegacy(prior)
        // Both releases use BMIS version 2, with the volume identity after the account flag.
        var bytes = try Data(contentsOf: fixture.stateURL)
        bytes[4] = 2
        bytes.insert(contentsOf: UInt8(1)...UInt8(16), at: 6)
        try bytes.write(to: fixture.stateURL)
        try fixture.secureStateFile()
        #expect(try fixture.store().read() == prior)

        let replacement = fixture.state(suffix: "next")
        let full = fixture.systemCalls(write: { _, _, _ in
            errno = ENOSPC
            return -1
        })
        #expect(throws: BrewMDMInstallStateError.persistence) {
            try fixture.store(systemCalls: full).write(replacement)
        }
        #expect(try Data(contentsOf: fixture.stateURL) == bytes)
        try fixture.store().write(replacement)
        #expect(try fixture.store().read() == replacement)
    }

    @Test("an inherited descriptor holds the install lock only through the outer operation", arguments: [false, true])
    func inheritedInstallLockIsReleased(_ invalidate: Bool) throws {
        let fixture = try InstallStateFixture()
        let inherited = Mutex<Int32>(-1)
        defer { inherited.withLock { if $0 >= 0 { _ = close($0) } } }
        let store = DarwinBrewMDMInstallStateStore(testDirectory: fixture.directory.path, beforeOperationLock: { descriptor in
            inherited.withLock { $0 = fcntl(descriptor, F_DUPFD_CLOEXEC, 0) }
            if invalidate { #expect(fchmod(descriptor, S_IRUSR) == 0) }
        })
        let url = fixture.directory.appending(path: ".install-state.v1.lock")
        let other = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, S_IRUSR | S_IWUSR)
        try #require(other >= 0)
        defer { _ = close(other) }
        if invalidate {
            #expect(throws: BrewMDMInstallStateError.unsafePath) {
                try store.withExclusiveOperation { Issue.record("Lock changed before acquisition") }
            }
        } else {
            try store.withExclusiveOperation {
                try store.withExclusiveOperation {}
                let result = flock(other, LOCK_EX | LOCK_NB)
                let code = errno
                #expect(result == -1 && code == EWOULDBLOCK)
            }
        }
        #expect(inherited.withLock { $0 >= 0 })
        #expect(flock(other, LOCK_EX | LOCK_NB) == 0)
    }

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

    @Test("installer readback and restoration distinguish the exact names returned by the volume")
    func exactOwnershipNames() throws {
        let fixture = try InstallStateFixture()
        let store = fixture.store()
        let first = fixture.state(suffix: "K")
        let second = fixture.state(suffix: "\u{212A}")
        #expect(first != second)
        #expect(first.ownership != second.ownership)
        #expect(!BrewMDMHomebrewOwnershipRestorationPlan.matchesExactReadback(
            expected: first.ownership, observed: second.ownership
        ))

        let other = try #require(second.ownership.entries.last)
        let state = first.replacingOwnership(entries: first.ownership.entries + [other])
        try store.write(state)
        let decoded = try store.read()
        #expect(decoded.ownership.entries.map { Data($0.path.utf8) } == state.ownership.entries.map { Data($0.path.utf8) })
        let volume = try #require(decoded.prefixVolumeUUID)
        let restored = try BrewMDMHomebrewOwnershipRestorationPlan.make(
            original: decoded.ownership, current: state.ownership,
            recordedPrefixVolumeUUID: volume, currentPrefixVolumeUUID: volume
        )
        #expect(BrewMDMHomebrewOwnershipRestorationPlan.matchesExactReadback(
            expected: state.ownership, observed: restored
        ))
        let duplicate = first.replacingOwnership(entries: state.ownership.entries + [other])
        #expect(throws: BrewMDMInstallStateError.corrupt) { try store.write(duplicate) }
        #expect(try store.read() == state)
    }

    @Test("an ownership component may begin with a combining mark")
    func leadingMarkOwnership() throws {
        let fixture = try InstallStateFixture()
        let store = fixture.store()
        let state = fixture.state(suffix: "\u{301}tool")
        try HomebrewOwnershipMigration.requireExactTarget(state.ownership)
        try store.write(state)
        #expect(try store.read() == state)
        #expect(BrewMDMHomebrewOwnershipRestorationPlan.matchesExactReadback(
            expected: state.ownership, observed: state.ownership
        ))
    }

    @Test("a spelling change keeps the recorded owner only for the same inode")
    func renamedOwnership() throws {
        let fixture = try InstallStateFixture()
        let base = fixture.state(suffix: "K")
        let volume = try #require(base.prefixVolumeUUID)
        let recorded = HomebrewOwnershipEntry(
            path: "/opt/homebrew/K", kind: .regularFile, owner: "original", group: "original",
            ownerID: 812, groupID: 813, stableIdentity: .init(deviceID: 1, inode: 3)
        )
        let original = HomebrewOwnershipSnapshot(entries: Array(base.ownership.entries.dropLast()) + [recorded])
        for inode: UInt64 in [3, 4] {
            let current = HomebrewOwnershipEntry(
                path: "/opt/homebrew/\u{212A}", kind: .regularFile, owner: "brewmdm", group: "brewmdm",
                ownerID: 814, groupID: 815, stableIdentity: .init(deviceID: 2, inode: inode)
            )
            let restored = try BrewMDMHomebrewOwnershipRestorationPlan.make(
                original: original, current: .init(entries: Array(base.ownership.entries.dropLast()) + [current]),
                recordedPrefixVolumeUUID: volume, currentPrefixVolumeUUID: volume
            )
            let last = try #require(restored.entries.last)
            #expect(last.ownerID == (inode == 3 ? 812 : UInt32(geteuid())))
            #expect(last.groupID == (inode == 3 ? 813 : UInt32(getegid())))
        }
    }

    @Test("round-trips two paths that share one inode")
    func roundTripsSharedInodePaths() throws {
        let fixture = try InstallStateFixture()
        let store = fixture.store()
        let base = fixture.state()
        let shared = try #require(base.ownership.entries.last)
        let state = base.replacingOwnership(entries: base.ownership.entries + [
            HomebrewOwnershipEntry(
                path: "/opt/homebrew/state-link",
                kind: shared.kind,
                owner: shared.owner,
                group: shared.group,
                ownerID: shared.ownerID,
                groupID: shared.groupID,
                stableIdentity: shared.stableIdentity
            ),
        ])

        try store.write(state)

        let decoded = try store.read()
        #expect(decoded == state)
        #expect(decoded.ownership.entries.filter { $0.stableIdentity == shared.stableIdentity }.map(\.path)
            == ["/opt/homebrew/state", "/opt/homebrew/state-link"])
    }

    @Test("reads v1 device-and-inode provenance as a legacy record awaiting upgrade")
    func readsLegacyRecordWithoutVolumeUUID() throws {
        let fixture = try InstallStateFixture()
        let state = fixture.state()
        try fixture.writeLegacy(state)

        let decoded = try fixture.store().read()
        #expect(decoded.createdAccount == state.createdAccount)
        #expect(decoded.ownership.entries.map(\.path) == state.ownership.entries.map(\.path))
        #expect(decoded.ownership.entries.map(\.kind) == state.ownership.entries.map(\.kind))
        #expect(decoded.ownership.entries.map(\.ownerID) == state.ownership.entries.map(\.ownerID))
        #expect(decoded.ownership.entries.map(\.groupID) == state.ownership.entries.map(\.groupID))
        #expect(decoded.ownership.entries.map(\.stableIdentity) == state.ownership.entries.map(\.stableIdentity))
        #expect(decoded.prefixVolumeUUID == nil)
    }

    @Test("rejects a legacy snapshot containing an outside-prefix entry")
    func rejectsLegacyOutsidePrefixSnapshot() throws {
        let fixture = try InstallStateFixture()
        let state = fixture.state().replacingOwnership(
            entries: fixture.state().ownership.entries + [
                .init(
                    path: "/private/tmp/substitution",
                    kind: .regularFile,
                    owner: "installer",
                    group: "staff",
                    ownerID: UInt32(geteuid()),
                    groupID: UInt32(getegid()),
                    stableIdentity: .init(deviceID: 1, inode: 99)
                ),
            ]
        )
        try fixture.writeLegacy(state)

        #expect(throws: BrewMDMInstallStateError.corrupt) {
            _ = try fixture.store().read()
        }
    }

    @Test("rejects a legacy snapshot missing the brew executable")
    func rejectsLegacySnapshotMissingBrew() throws {
        let fixture = try InstallStateFixture()
        let state = fixture.state().replacingOwnership(
            entries: fixture.state().ownership.entries.filter {
                $0.path != "/opt/homebrew/bin/brew"
            }
        )
        try fixture.writeLegacy(state)

        #expect(throws: BrewMDMInstallStateError.corrupt) {
            _ = try fixture.store().read()
        }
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
        let holder = fixture.store()
        let state = fixture.state(suffix: "serialized")
        try checkInstallerContention(holder: holder, directory: fixture.directory) { store in
            try store.write(state)
        }
        #expect(try holder.read() == state)
        try checkInstallerContention(holder: holder, directory: fixture.directory) { store in
            try store.remove()
        }
        #expect(throws: BrewMDMInstallStateError.absent) { try holder.read() }
    }
}

private extension BrewMDMInstallState {
    func replacingOwnership(entries: [HomebrewOwnershipEntry]) -> BrewMDMInstallState {
        BrewMDMInstallState(
            createdAccount: createdAccount,
            ownership: .init(entries: entries),
            prefixVolumeUUID: prefixVolumeUUID
        )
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
            let headerLength = 26
            guard data.count > headerLength else { throw FixtureError.invalidCodecData }
            let entry = data[headerLength...]
            data.replaceSubrange(22..<26, with: [0, 0, 0, 2])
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

// A separate thread can reach flock even when the cooperative pool is full.
// Probe the contender's actual descriptor while the holder still owns the lock.
func checkInstallerContention(
    holder: DarwinBrewMDMInstallStateStore,
    directory: URL,
    whileBlocked: () -> Void = {},
    operation: @escaping @Sendable (DarwinBrewMDMInstallStateStore) throws -> Void
) throws {
    let contended = DispatchSemaphore(value: 0)
    let completed = DispatchSemaphore(value: 0)
    let succeeded = DispatchSemaphore(value: 0)
    let contender = DarwinBrewMDMInstallStateStore(testDirectory: directory.path, beforeOperationLock: { descriptor in
        if flock(descriptor, LOCK_EX | LOCK_NB) == -1, errno == EWOULDBLOCK {
            contended.signal()
        }
    })
    try holder.withExclusiveOperation {
        Thread.detachNewThread {
            defer { completed.signal() }
            do {
                try operation(contender)
                succeeded.signal()
            } catch {
                Issue.record(error)
            }
        }
        try #require(contended.wait(timeout: .now() + 1) == .success)
        #expect(completed.wait(timeout: .now() + .milliseconds(200)) == .timedOut)
        whileBlocked()
    }
    try #require(completed.wait(timeout: .now() + 1) == .success)
    #expect(succeeded.wait(timeout: .now()) == .success)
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
                    path: "/opt/homebrew",
                    kind: .directory,
                    owner: "installer",
                    group: "staff",
                    ownerID: UInt32(geteuid()),
                    groupID: UInt32(getegid()),
                    stableIdentity: .init(deviceID: 1, inode: 1)
                ),
                HomebrewOwnershipEntry(
                    path: "/opt/homebrew/bin/brew",
                    kind: .regularFile,
                    owner: "installer",
                    group: "staff",
                    ownerID: UInt32(geteuid()),
                    groupID: UInt32(getegid()),
                    stableIdentity: .init(deviceID: 1, inode: 2)
                ),
                HomebrewOwnershipEntry(
                    path: "/opt/homebrew/\(suffix)",
                    kind: .regularFile,
                    owner: "installer",
                    group: "staff",
                    ownerID: UInt32(geteuid()),
                    groupID: UInt32(getegid()),
                    stableIdentity: .init(deviceID: 1, inode: 3)
                ),
            ]),
            prefixVolumeUUID: UUID(uuid: (1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16))
        )
    }

    func writeLegacy(_ state: BrewMDMInstallState) throws {
        var data = Data([0x42, 0x4D, 0x49, 0x53, 0x01, state.createdAccount ? 1 : 0])
        append(UInt32(state.ownership.entries.count), to: &data)
        for entry in state.ownership.entries {
            guard let ownerID = entry.ownerID,
                  let groupID = entry.groupID,
                  let identity = entry.stableIdentity,
                  let kind = legacyKindCode(entry.kind)
            else { throw FixtureError.invalidCodecData }
            let path = Data(entry.path.utf8)
            data.append(kind)
            append(ownerID, to: &data)
            append(groupID, to: &data)
            append(identity.deviceID, to: &data)
            append(identity.inode, to: &data)
            append(UInt32(path.count), to: &data)
            data.append(path)
        }
        try data.write(to: stateURL)
        try secureStateFile()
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

    private func legacyKindCode(_ kind: HomebrewOwnershipEntryKind) -> UInt8? {
        switch kind {
        case .directory: 1
        case .regularFile: 2
        case .symbolicLink: 3
        case .other: nil
        }
    }

    private func append<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var value = value.bigEndian
        withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
    }
}
