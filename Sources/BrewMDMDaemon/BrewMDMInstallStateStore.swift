import BrewMDMHomebrewOwnership
import Darwin
import Foundation

package struct BrewMDMInstallState: Equatable, Sendable {
    private static let prefix = "/opt/homebrew"
    private static let brewExecutable = "/opt/homebrew/bin/brew"

    package let createdAccount: Bool
    package let ownership: HomebrewOwnershipSnapshot
    /// Present only after a legacy record has completed its one-time upgrade.
    /// The UUID is the reboot-stable volume identity for the fixed prefix root.
    package let prefixVolumeUUID: UUID?

    package init(
        createdAccount: Bool,
        ownership: HomebrewOwnershipSnapshot,
        prefixVolumeUUID: UUID? = nil
    ) {
        self.createdAccount = createdAccount
        self.ownership = ownership
        self.prefixVolumeUUID = prefixVolumeUUID
    }

    package static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.createdAccount == rhs.createdAccount,
              lhs.prefixVolumeUUID == rhs.prefixVolumeUUID,
              lhs.ownership.entries.count == rhs.ownership.entries.count
        else { return false }
        return zip(lhs.ownership.entries, rhs.ownership.entries).allSatisfy { left, right in
            left.path.utf8.elementsEqual(right.path.utf8)
                && left.kind == right.kind
                && left.ownerID == right.ownerID
                && left.groupID == right.groupID
                && left.stableIdentity == right.stableIdentity
        }
    }

    package func validateFixedPrefixSnapshot() throws {
        var paths = Set<Data>()
        var rootCount = 0
        var brewCount = 0
        for entry in ownership.entries {
            guard paths.insert(entry.pathBytes).inserted,
                  entry.ownerID != nil,
                  entry.groupID != nil,
                  entry.stableIdentity != nil,
                  Self.isWithinFixedPrefix(entry.path)
            else {
                throw BrewMDMInstallStateError.corrupt
            }
            if entry.path == Self.prefix {
                rootCount += 1
                guard entry.kind == .directory else {
                    throw BrewMDMInstallStateError.corrupt
                }
            }
            if entry.path == Self.brewExecutable {
                brewCount += 1
                guard entry.kind == .regularFile else {
                    throw BrewMDMInstallStateError.corrupt
                }
            }
        }
        guard rootCount == 1, brewCount == 1 else {
            throw BrewMDMInstallStateError.corrupt
        }
    }

    private static func isWithinFixedPrefix(_ path: String) -> Bool {
        HomebrewOwnershipEntry.relativeComponents(of: path, under: prefix) != nil
    }
}

package enum BrewMDMInstallStateError: Error, Equatable, Sendable {
    case absent
    case corrupt
    case unsafePath
    case persistence
}

package protocol BrewMDMInstallStateStoring: Sendable {
    func read() throws -> BrewMDMInstallState
    func write(_ state: BrewMDMInstallState) throws
    func remove() throws
    func withExclusiveOperation<Result>(_ body: () throws -> Result) throws -> Result
}

/// The only injectable durability boundary. Path resolution, descriptor
/// ownership, permissions, and codec handling deliberately remain concrete.
package struct BrewMDMInstallStateStoreSystemCalls: @unchecked Sendable {
    package let write: @Sendable (Int32, UnsafeRawPointer?, Int) -> Int
    package let fsync: @Sendable (Int32) -> Int32
    package let rename: @Sendable (Int32, Int32) -> Int32

    package init(
        write: @escaping @Sendable (Int32, UnsafeRawPointer?, Int) -> Int,
        fsync: @escaping @Sendable (Int32) -> Int32,
        rename: @escaping @Sendable (Int32, Int32) -> Int32
    ) {
        self.write = write
        self.fsync = fsync
        self.rename = rename
    }

    package static let live = Self(
        write: { Darwin.write($0, $1, $2) },
        fsync: { Darwin.fsync($0) },
        rename: { Darwin.renameat($0, ".install-state.v1.tmp", $1, "install-state.v1") }
    )
}

/// Fixed root-only provenance record. It is intentionally not an operation
/// journal: one install snapshot only, no command payloads or user data.
package final class DarwinBrewMDMInstallStateStore: BrewMDMInstallStateStoring, @unchecked Sendable {
    private static let productionDirectory = "/private/var/db/brewmdm-installer"
    private static let productionParentDirectory = "/private/var/db"
    private static let productionDirectoryName = "brewmdm-installer"
    private static let stateName = "install-state.v1"
    private static let temporaryName = ".install-state.v1.tmp"
    private static let lockName = ".install-state.v1.lock"
    private static let magicPrefix = Data([0x42, 0x4D, 0x49, 0x53])
    private static let legacyVersion: UInt8 = 0x01
    private static let currentVersion: UInt8 = 0x02

    private let directory: String
    private let expectedDirectoryOwnerID: uid_t
    private let expectedDirectoryGroupID: gid_t
    private let expectedStateOwnerID: uid_t
    private let expectedStateGroupID: gid_t
    private let systemCalls: BrewMDMInstallStateStoreSystemCalls
    private let provisionsProductionDirectory: Bool
    private let beforeOperationLock: (@Sendable (Int32) -> Void)?
    private let operationLock = NSRecursiveLock()
    private var operationDepth = 0
    private var operationDescriptor: Int32?

    package init() {
        directory = Self.productionDirectory
        expectedDirectoryOwnerID = 0
        expectedDirectoryGroupID = 0
        expectedStateOwnerID = 0
        expectedStateGroupID = 0
        beforeOperationLock = nil
        systemCalls = .live
        provisionsProductionDirectory = true
    }

    /// Test-only descriptor root injection; package-scoped so production
    /// consumers cannot select a state location.
    package init(
        testDirectory: String,
        expectedOwnerID: uid_t = geteuid(),
        expectedGroupID: gid_t = getegid(),
        expectedStateOwnerID: uid_t? = nil,
        expectedStateGroupID: gid_t? = nil,
        beforeOperationLock: (@Sendable (Int32) -> Void)? = nil,
        systemCalls: BrewMDMInstallStateStoreSystemCalls = .live
    ) {
        directory = testDirectory
        expectedDirectoryOwnerID = expectedOwnerID
        expectedDirectoryGroupID = expectedGroupID
        self.expectedStateOwnerID = expectedStateOwnerID ?? expectedOwnerID
        self.expectedStateGroupID = expectedStateGroupID ?? expectedGroupID
        self.beforeOperationLock = beforeOperationLock
        self.systemCalls = systemCalls
        provisionsProductionDirectory = false
    }

    package func read() throws -> BrewMDMInstallState {
        try withDirectory { descriptor in
            let file = openat(descriptor, Self.stateName, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_RESOLVE_BENEATH | O_NOFOLLOW_ANY)
            guard file >= 0 else {
                if errno == ENOENT { throw BrewMDMInstallStateError.absent }
                throw BrewMDMInstallStateError.unsafePath
            }
            defer { _ = close(file) }
            var status = stat()
            guard fstat(file, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG,
                  status.st_uid == expectedStateOwnerID, status.st_gid == expectedStateGroupID,
                  (status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRUSR | S_IWUSR,
                  status.st_size >= 0, status.st_size <= 64 * 1024 * 1024
            else { throw BrewMDMInstallStateError.unsafePath }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 8192)
            while true {
                let count = Darwin.read(file, &buffer, buffer.count)
                guard count >= 0 else { throw BrewMDMInstallStateError.persistence }
                if count == 0 { break }
                data.append(buffer, count: Int(count))
            }
            return try decode(data)
        }
    }

    package func write(_ state: BrewMDMInstallState) throws {
        try withExclusiveOperation {
            try writeLocked(state)
        }
    }

    package func remove() throws {
        try withExclusiveOperation {
            try removeLocked()
        }
    }

    package func withExclusiveOperation<Result>(_ body: () throws -> Result) throws -> Result {
        operationLock.lock()
        defer { operationLock.unlock() }

        if operationDepth == 0 {
            operationDescriptor = try acquireExclusiveOperationLock()
        }
        operationDepth += 1
        defer {
            operationDepth -= 1
            if operationDepth == 0, let descriptor = operationDescriptor {
                operationDescriptor = nil
                // End the outer operation even if a child still shares the descriptor.
                _ = flock(descriptor, LOCK_UN)
                _ = close(descriptor)
            }
        }
        return try body()
    }

    private func writeLocked(_ state: BrewMDMInstallState) throws {
        let data = try encode(state)
        if provisionsProductionDirectory {
            try provisionProductionDirectory()
        }
        try withDirectory { descriptor in
            let file = openat(descriptor, Self.temporaryName, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_RESOLVE_BENEATH | O_NOFOLLOW_ANY, S_IRUSR | S_IWUSR)
            guard file >= 0 else { throw BrewMDMInstallStateError.persistence }
            var renamed = false
            defer {
                _ = close(file)
                if !renamed { _ = unlinkat(descriptor, Self.temporaryName, 0) }
            }
            guard fchown(file, expectedStateOwnerID, expectedStateGroupID) == 0,
                  fchmod(file, S_IRUSR | S_IWUSR) == 0
            else { throw BrewMDMInstallStateError.persistence }
            try data.withUnsafeBytes { bytes in
                var offset = 0
                while offset < bytes.count {
                    let written = systemCalls.write(file, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                    guard written > 0 else { throw BrewMDMInstallStateError.persistence }
                    offset += Int(written)
                }
            }
            guard systemCalls.fsync(file) == 0 else { throw BrewMDMInstallStateError.persistence }
            guard systemCalls.rename(descriptor, descriptor) == 0 else { throw BrewMDMInstallStateError.persistence }
            renamed = true
            guard systemCalls.fsync(descriptor) == 0 else { throw BrewMDMInstallStateError.persistence }
        }
        guard try read() == state else { throw BrewMDMInstallStateError.persistence }
    }

    private func removeLocked() throws {
        try withDirectory { descriptor in
            let removed = unlinkat(descriptor, Self.stateName, 0)
            guard removed == 0 || errno == ENOENT, systemCalls.fsync(descriptor) == 0 else {
                throw BrewMDMInstallStateError.persistence
            }
        }
        do { _ = try read(); throw BrewMDMInstallStateError.persistence } catch BrewMDMInstallStateError.absent {}
    }

    private func withDirectory<Result>(_ body: (Int32) throws -> Result) throws -> Result {
        let descriptor = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard descriptor >= 0 else { throw BrewMDMInstallStateError.unsafePath }
        defer { _ = close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0, (status.st_mode & S_IFMT) == S_IFDIR,
              status.st_uid == expectedDirectoryOwnerID, status.st_gid == expectedDirectoryGroupID,
              (status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRWXU
        else { throw BrewMDMInstallStateError.unsafePath }
        return try body(descriptor)
    }

    private func provisionProductionDirectory() throws {
        let parent = open(
            Self.productionParentDirectory,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY
        )
        guard parent >= 0 else { throw BrewMDMInstallStateError.unsafePath }
        defer { _ = close(parent) }

        var status = stat()
        guard fstat(parent, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFDIR,
              status.st_uid == 0
        else { throw BrewMDMInstallStateError.unsafePath }

        guard mkdirat(parent, Self.productionDirectoryName, S_IRWXU) == 0 || errno == EEXIST else {
            throw BrewMDMInstallStateError.persistence
        }
    }

    private func acquireExclusiveOperationLock() throws -> Int32 {
        if provisionsProductionDirectory {
            try provisionProductionDirectory()
        }
        return try withDirectory { directory in
            let descriptor = openat(
                directory,
                Self.lockName,
                O_RDWR | O_CREAT | O_CLOEXEC | O_RESOLVE_BENEATH | O_NOFOLLOW_ANY,
                S_IRUSR | S_IWUSR
            )
            guard descriptor >= 0 else { throw BrewMDMInstallStateError.persistence }
            var retainDescriptor = false
            defer {
                if !retainDescriptor { _ = close(descriptor) }
            }
            var status = stat()
            guard fstat(descriptor, &status) == 0,
                  (status.st_mode & S_IFMT) == S_IFREG,
                  status.st_uid == expectedStateOwnerID,
                  status.st_gid == expectedStateGroupID,
                  (status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRUSR | S_IWUSR
            else { throw BrewMDMInstallStateError.unsafePath }
            beforeOperationLock?(descriptor)
            guard flock(descriptor, LOCK_EX) == 0 else { throw BrewMDMInstallStateError.unsafePath }
            defer {
                if !retainDescriptor { _ = flock(descriptor, LOCK_UN) }
            }
            guard fstat(descriptor, &status) == 0,
                  (status.st_mode & S_IFMT) == S_IFREG,
                  status.st_uid == expectedStateOwnerID,
                  status.st_gid == expectedStateGroupID,
                  (status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRUSR | S_IWUSR
            else { throw BrewMDMInstallStateError.unsafePath }
            retainDescriptor = true
            return descriptor
        }
    }

    private func encode(_ state: BrewMDMInstallState) throws -> Data {
        try state.validateFixedPrefixSnapshot()
        guard let prefixVolumeUUID = state.prefixVolumeUUID else {
            throw BrewMDMInstallStateError.corrupt
        }
        var data = Self.magicPrefix
        data.append(Self.currentVersion)
        data.append(state.createdAccount ? 1 : 0)
        var uuid = prefixVolumeUUID.uuid
        withUnsafeBytes(of: &uuid) { data.append(contentsOf: $0) }
        append(UInt32(state.ownership.entries.count), to: &data)
        var paths = Set<Data>()
        for entry in state.ownership.entries {
            guard paths.insert(entry.pathBytes).inserted, let uid = entry.ownerID, let gid = entry.groupID,
                  let identity = entry.stableIdentity, let kind = kindCode(entry.kind) else { throw BrewMDMInstallStateError.corrupt }
            let path = entry.pathBytes
            append(kind, to: &data); append(uid, to: &data); append(gid, to: &data)
            append(identity.deviceID, to: &data); append(identity.inode, to: &data); append(UInt32(path.count), to: &data); data.append(path)
        }
        return data
    }

    private func decode(_ data: Data) throws -> BrewMDMInstallState {
        var index = 0
        guard try takeData(Self.magicPrefix.count, data, &index) == Self.magicPrefix else { throw BrewMDMInstallStateError.corrupt }
        let version = try take(UInt8.self, data, &index)
        let created = try take(UInt8.self, data, &index)
        guard created <= 1 else { throw BrewMDMInstallStateError.corrupt }
        let prefixVolumeUUID: UUID?
        switch version {
        case Self.legacyVersion:
            prefixVolumeUUID = nil
        case Self.currentVersion:
            let uuidBytes = try takeData(MemoryLayout<uuid_t>.size, data, &index)
            let uuid = uuidBytes.withUnsafeBytes { $0.loadUnaligned(as: uuid_t.self) }
            prefixVolumeUUID = UUID(uuid: uuid)
        default:
            throw BrewMDMInstallStateError.corrupt
        }
        let count = try take(UInt32.self, data, &index)
        var entries: [HomebrewOwnershipEntry] = []; var paths = Set<Data>()
        for _ in 0..<count {
            let kind = try entryKind(take(UInt8.self, data, &index)); let uid = try take(UInt32.self, data, &index); let gid = try take(UInt32.self, data, &index)
            let dev = try take(UInt64.self, data, &index); let inode = try take(UInt64.self, data, &index); let length = try take(UInt32.self, data, &index)
            guard let path = String(data: try takeData(Int(length), data, &index), encoding: .utf8), paths.insert(Data(path.utf8)).inserted else { throw BrewMDMInstallStateError.corrupt }
            entries.append(.init(path: path, kind: kind, owner: "", group: "", ownerID: uid, groupID: gid, stableIdentity: .init(deviceID: dev, inode: inode)))
        }
        guard index == data.count else { throw BrewMDMInstallStateError.corrupt }
        let state = BrewMDMInstallState(
            createdAccount: created == 1,
            ownership: .init(entries: entries),
            prefixVolumeUUID: prefixVolumeUUID
        )
        try state.validateFixedPrefixSnapshot()
        return state
    }

    private func kindCode(_ kind: HomebrewOwnershipEntryKind) -> UInt8? { switch kind { case .directory: 1; case .regularFile: 2; case .symbolicLink: 3; case .other: nil } }
    private func entryKind(_ code: UInt8) throws -> HomebrewOwnershipEntryKind { switch code { case 1: .directory; case 2: .regularFile; case 3: .symbolicLink; default: throw BrewMDMInstallStateError.corrupt } }
    private func append<T: FixedWidthInteger>(_ value: T, to data: inout Data) { var v = value.bigEndian; withUnsafeBytes(of: &v) { data.append(contentsOf: $0) } }
    private func take<T: FixedWidthInteger>(_ type: T.Type, _ data: Data, _ index: inout Int) throws -> T { let bytes = try takeData(MemoryLayout<T>.size, data, &index); return bytes.withUnsafeBytes { $0.loadUnaligned(as: T.self).bigEndian } }
    private func takeData(_ count: Int, _ data: Data, _ index: inout Int) throws -> Data { guard count >= 0, index <= data.count, count <= data.count - index else { throw BrewMDMInstallStateError.corrupt }; defer { index += count }; return data.subdata(in: index..<(index + count)) }
}
