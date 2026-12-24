import BrewMDMBuild
import BrewMDMEnrollmentTransport
import BrewMDMProtocol
import BrewMDMXPC
import Darwin
import Foundation
import OSLog
import Synchronization

package enum BrewMDMPreauthorisationCustodyError: Error, Equatable, Sendable {
    case absent
    case unsafeRecord
    /// The token's file was replaced on every try to lock it. A later try can succeed.
    case busy
}

package enum DarwinBrewMDMPreauthorisationCustodyContract {
    package static let fileMode: mode_t = 0o600
    /// How often a token's file is opened again after it was replaced before its lock.
    package static let tokenLockAttempts = 4
    package static let stagingParentMode: mode_t = 0o700
    package static let daemonParentMode = BrewMDMPreauthorisedCustodyLayout.mode
}

package protocol BrewMDMPreauthorisationConsuming: Sendable {
    func consume() throws -> Data?
    func remove(_ expected: Data) throws
    /// Locks the token's file, so that the installer does not replace it. Nil when it is gone.
    func hold(_ expected: Data) throws -> BrewMDMPreauthorisationHold?
}

extension BrewMDMPreauthorisationConsuming {
    package func remove(_: Data) throws {}
    package func hold(_: Data) throws -> BrewMDMPreauthorisationHold? { nil }
}

// A child between fork and exec can still share this open file description.
// End the lock when the token operation ends, even if another copy is open.
private func closeLockedToken(_ descriptor: Int32) {
    _ = flock(descriptor, LOCK_UN)
    _ = close(descriptor)
}

/// The lock on a staged token. It ends when it is released or the process stops.
package final class BrewMDMPreauthorisationHold: Sendable {
    private let descriptor: Mutex<Int32?>

    fileprivate init(_ descriptor: Int32) { self.descriptor = Mutex(descriptor) }
    deinit { release() }

    package func release() {
        descriptor.withLock { held in
            if let descriptor = held { closeLockedToken(descriptor) }
            held = nil
        }
    }
}

package struct BrewMDMAbsentPreauthorisationConsumer: BrewMDMPreauthorisationConsuming {
    package init() {}
    package func consume() throws -> Data? { nil }
}

package struct DarwinBrewMDMPreauthorisationConsumer: BrewMDMPreauthorisationConsuming {
    package static let daemonPath =
        "\(BrewMDMPreauthorisedCustodyLayout.directory)/\(BrewMDMPreauthorisedCustodyLayout.capabilityName)"

    package let testPath: String
    private let parentOwner: uid_t
    private let parentGroup: gid_t
    private let parentMode: mode_t
    private let fileOwner: uid_t
    private let fileGroup: gid_t
    private let beforeCapabilityUnlink: @Sendable () throws -> Void
    /// Runs between opening the token's file and locking it. Tests replace the file here.
    private let beforeTokenLock: @Sendable (Int32) throws -> Void

    package init() {
        let account = getpwnam("brewmdm")?.pointee
        testPath = Self.daemonPath
        parentOwner = 0
        parentGroup = account?.pw_gid ?? gid_t.max
        parentMode = DarwinBrewMDMPreauthorisationCustodyContract.daemonParentMode
        fileOwner = account?.pw_uid ?? uid_t.max
        fileGroup = account?.pw_gid ?? gid_t.max
        beforeCapabilityUnlink = {}
        beforeTokenLock = { _ in }
    }

    package init(
        testPath: String,
        parentOwner: uid_t,
        parentGroup: gid_t,
        parentMode: mode_t,
        fileOwner: uid_t,
        fileGroup: gid_t,
        beforeCapabilityUnlink: @escaping @Sendable () throws -> Void = {},
        beforeTokenLock: @escaping @Sendable (Int32) throws -> Void = { _ in }
    ) {
        self.testPath = testPath
        self.parentOwner = parentOwner
        self.parentGroup = parentGroup
        self.parentMode = parentMode
        self.fileOwner = fileOwner
        self.fileGroup = fileGroup
        self.beforeCapabilityUnlink = beforeCapabilityUnlink
        self.beforeTokenLock = beforeTokenLock
    }

    package func consume() throws -> Data? {
        let (parentPath, name) = splitCustodyPath(testPath)
        let parent: Int32
        do {
            parent = try openCustodyDirectory(parentPath)
        } catch BrewMDMPreauthorisationCustodyError.absent {
            return nil
        }
        defer { _ = close(parent) }

        guard let descriptor = try openLockedToken(parent, name) else { return nil }
        defer { closeLockedToken(descriptor) }

        try validateDirectory(
            parent,
            owner: parentOwner,
            group: parentGroup,
            mode: parentMode
        )
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFREG,
              status.st_uid == fileOwner,
              status.st_gid == fileGroup,
              (status.st_mode & 0o7777) == DarwinBrewMDMPreauthorisationCustodyContract.fileMode,
              status.st_nlink == 1,
              status.st_size == 43
        else {
            throw BrewMDMPreauthorisationCustodyError.unsafeRecord
        }
        let bytes = try readExactly43(from: descriptor)
        guard let encoded = String(bytes: bytes, encoding: .utf8),
              let material = try? DeviceAuthenticationProtocolV2.decodeCanonicalBase64URL(
                encoded,
                expectedByteCount: DeviceAuthenticationV2Limits.credentialBytes
              )
        else {
            throw BrewMDMPreauthorisationCustodyError.unsafeRecord
        }
        return material
    }

    /// An installer that has the lock is replacing the file now, which a read refuses.
    private func openLockedToken(_ parent: Int32, _ name: String) throws -> Int32? {
        do {
            return try openTokenAndLock(parent, name, beforeLock: beforeTokenLock)
        } catch is TokenLockHeld {
            throw BrewMDMPreauthorisationCustodyError.unsafeRecord
        }
    }

    package func hold(_ expected: Data) throws -> BrewMDMPreauthorisationHold? {
        let (parentPath, name) = splitCustodyPath(testPath)
        let parent = try openCustodyDirectory(parentPath)
        defer { _ = close(parent) }
        guard let descriptor = try openLockedToken(parent, name) else { return nil }
        let hold = BrewMDMPreauthorisationHold(descriptor)
        guard (try? readExactly43(from: descriptor)) == Array(
                DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(expected).utf8
              )
        else {
            hold.release()
            throw BrewMDMPreauthorisationCustodyError.unsafeRecord
        }
        return hold
    }

    package func remove(_ expected: Data) throws {
        let (parentPath, name) = splitCustodyPath(testPath)
        let parent = try openCustodyDirectory(parentPath)
        defer { _ = close(parent) }
        try validateDirectory(parent, owner: parentOwner, group: parentGroup, mode: parentMode)

        guard let descriptor = try openLockedToken(parent, name) else { return }
        defer { closeLockedToken(descriptor) }

        var opened = stat()
        guard fstat(descriptor, &opened) == 0,
              (opened.st_mode & S_IFMT) == S_IFREG,
              opened.st_uid == fileOwner,
              opened.st_gid == fileGroup,
              (opened.st_mode & 0o7777)
                == DarwinBrewMDMPreauthorisationCustodyContract.fileMode,
              opened.st_nlink == 1,
              opened.st_size == 43,
              (try? readExactly43(from: descriptor)) == Array(
                DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(expected).utf8
              )
        else {
            throw BrewMDMPreauthorisationCustodyError.unsafeRecord
        }

        var named = stat()
        guard fstatat(parent, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
              named.st_dev == opened.st_dev,
              named.st_ino == opened.st_ino,
              named.st_nlink == opened.st_nlink
        else {
            throw BrewMDMPreauthorisationCustodyError.unsafeRecord
        }
        // The daemon UID is trusted (decision ZZ). Descriptor-relative metadata
        // and identity checks reject other-UID records. Darwin unlinkat
        // cannot condition deletion on an inode: a concurrent writer with this
        // same trusted UID can still replace the name after fstatat. This
        // residual is explicit, not an authority delegated to the root helper.
        try beforeCapabilityUnlink()
        guard unlinkat(parent, name, 0) == 0,
              fsync(parent) == 0
        else {
            throw BrewMDMPreauthorisationCustodyError.unsafeRecord
        }
    }
}

/// What an install did with the staging area. It names no path and no token.
package enum BrewMDMPreauthorisationHandoffOutcome: String, Equatable, Sendable {
    case nothingStaged = "nothing-staged"
    case stored
    case replaced
    /// The daemon holds a claim made with the earlier token. The newer one stays staged.
    case claimHeld = "claim-held"
    /// The token in custody changed on every try to lock it. The newer one stays staged.
    case busy
    case refused
}

package struct DarwinBrewMDMPreauthorisationHandoff: Sendable {
    package static let stagingPath =
        "/private/var/db/brewmdm-bootstrap/pre-authorisation.v1"
    package static let daemonPath = DarwinBrewMDMPreauthorisationConsumer.daemonPath

    private let sourcePath: String
    private let targetPath: String
    private let sourceParentOwner: uid_t
    private let sourceParentGroup: gid_t
    private let sourceParentMode: mode_t
    private let sourceOwner: uid_t
    private let sourceGroup: gid_t
    private let targetParentOwner: uid_t
    private let targetParentGroup: gid_t
    private let targetParentMode: mode_t
    private let targetOwner: uid_t
    private let targetGroup: gid_t
    /// Runs between opening the token already in custody and locking it. Tests change it here.
    private let beforeTokenLock: @Sendable () throws -> Void

    package init() {
        let account = getpwnam("brewmdm")?.pointee
        sourcePath = Self.stagingPath
        targetPath = Self.daemonPath
        sourceParentOwner = 0
        sourceParentGroup = 0
        sourceParentMode = DarwinBrewMDMPreauthorisationCustodyContract.stagingParentMode
        sourceOwner = 0
        sourceGroup = 0
        targetParentOwner = 0
        targetParentGroup = account?.pw_gid ?? gid_t.max
        targetParentMode = DarwinBrewMDMPreauthorisationCustodyContract.daemonParentMode
        targetOwner = account?.pw_uid ?? uid_t.max
        targetGroup = account?.pw_gid ?? gid_t.max
        beforeTokenLock = {}
    }

    package init(
        testSourcePath: String,
        testTargetPath: String,
        sourceParentOwner: uid_t,
        sourceParentGroup: gid_t,
        sourceParentMode: mode_t,
        sourceOwner: uid_t,
        sourceGroup: gid_t,
        targetParentOwner: uid_t,
        targetParentGroup: gid_t,
        targetParentMode: mode_t,
        targetOwner: uid_t,
        targetGroup: gid_t,
        beforeTokenLock: @escaping @Sendable () throws -> Void = {}
    ) {
        sourcePath = testSourcePath
        targetPath = testTargetPath
        self.sourceParentOwner = sourceParentOwner
        self.sourceParentGroup = sourceParentGroup
        self.sourceParentMode = sourceParentMode
        self.sourceOwner = sourceOwner
        self.sourceGroup = sourceGroup
        self.targetParentOwner = targetParentOwner
        self.targetParentGroup = targetParentGroup
        self.targetParentMode = targetParentMode
        self.targetOwner = targetOwner
        self.targetGroup = targetGroup
        self.beforeTokenLock = beforeTokenLock
    }

    /// Prepare custody on every install, whether or not the deployment tool staged a file.
    /// Staging is optional and must not make an otherwise valid package fail.
    /// The installer log records the outcome.
    @discardableResult
    package func install() throws -> BrewMDMPreauthorisationHandoffOutcome {
        let outcome = try prepareAndTransfer()
        Logger(
            subsystem: BrewMDMAgentBuild.variant.productIdentifierPrefix,
            category: "installer-lifecycle"
        ).notice("enrolment token handoff: \(outcome.rawValue, privacy: .public)")
        return outcome
    }

    private func prepareAndTransfer() throws -> BrewMDMPreauthorisationHandoffOutcome {
        guard targetParentGroup != gid_t.max, targetOwner != uid_t.max else {
            throw BrewMDMPreauthorisationCustodyError.unsafeRecord
        }
        let custody = try openTargetDirectory()
        defer { _ = close(custody) }
        Self.dropRetiredRecords(custody)
        do {
            return try transferIfPresent()
        } catch BrewMDMPreauthorisationCustodyError.unsafeRecord {
            // Do not print the path, the bytes or the underlying read error.
            return .refused
        } catch BrewMDMPreauthorisationCustodyError.busy {
            return .busy
        }
    }

    /// Remove only the records this layout creates. The deployment tool owns staging.
    package func uninstall() throws {
        let (directory, _) = splitCustodyPath(targetPath)
        let (base, name) = splitCustodyPath(directory)
        let parent = try openInstallBase(base)
        defer { _ = close(parent) }
        let descriptor = openCustodyDirectoryEntry(parent, name)
        guard descriptor >= 0 else {
            if errno == ENOENT { return }
            throw BrewMDMPreauthorisationCustodyError.unsafeRecord
        }
        defer { _ = close(descriptor) }
        try validateDirectory(descriptor, owner: targetParentOwner, group: targetParentGroup, mode: targetParentMode)
        try removeCustodyRecords(descriptor)
        guard unlinkat(parent, name, AT_REMOVEDIR) == 0, fsync(parent) == 0 else {
            throw BrewMDMPreauthorisationCustodyError.unsafeRecord
        }
    }

    /// Remove what the retired one-use flow left behind. Nothing reads these files, so a
    /// failure must not stop an otherwise valid install. The next install tries again.
    private static func dropRetiredRecords(_ descriptor: Int32) {
        guard let names = try? entryNames(descriptor) else { return }
        for name in names where isRecord(name, of: BrewMDMPreauthorisedCustodyLayout.retiredNames) {
            _ = unlinkat(descriptor, name, 0)
        }
        _ = fsync(descriptor)
    }

    private func removeCustodyRecords(_ descriptor: Int32) throws {
        let records = BrewMDMPreauthorisedCustodyLayout.retiredNames
            .union([BrewMDMPreauthorisedCustodyLayout.capabilityName])
        let names = try Self.entryNames(descriptor)
        guard names.allSatisfy({ Self.isRecord($0, of: records) }) else {
            throw BrewMDMPreauthorisationCustodyError.unsafeRecord
        }
        for name in names {
            guard unlinkat(descriptor, name, 0) == 0 || errno == ENOENT else {
                throw BrewMDMPreauthorisationCustodyError.unsafeRecord
            }
        }
        guard fsync(descriptor) == 0 else { throw BrewMDMPreauthorisationCustodyError.unsafeRecord }
    }

    /// Whether `name` is one of `records` or a temporary file for one of them.
    private static func isRecord(_ name: String, of records: Set<String>) -> Bool {
        records.contains(name) || records.contains { record in
            let prefix = ".\(record).tmp."
            return name.hasPrefix(prefix) && UUID(uuidString: String(name.dropFirst(prefix.count))) != nil
        }
    }

    private static func entryNames(_ descriptor: Int32) throws -> [String] {
        let copy = dup(descriptor)
        guard copy >= 0 else { throw BrewMDMPreauthorisationCustodyError.unsafeRecord }
        guard let entries = fdopendir(copy) else {
            _ = close(copy)
            throw BrewMDMPreauthorisationCustodyError.unsafeRecord
        }
        defer { _ = closedir(entries) }
        var names = [String]()
        while true {
            errno = 0
            guard let entry = readdir(entries) else {
                guard errno == 0 else { throw BrewMDMPreauthorisationCustodyError.unsafeRecord }
                break
            }
            let capacity = Int(entry.pointee.d_namlen) + 1
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: capacity) {
                    String(validatingCString: $0)
                }
            }
            if name == "." || name == ".." { continue }
            guard let name else { throw BrewMDMPreauthorisationCustodyError.unsafeRecord }
            names.append(name)
        }
        return names
    }

    /// Opens the custody directory, creating it first when it is absent. The caller closes it.
    private func openTargetDirectory() throws -> Int32 {
        let (directory, _) = splitCustodyPath(targetPath)
        let (base, name) = splitCustodyPath(directory)
        let parent = try openInstallBase(base)
        defer { _ = close(parent) }
        let existing = openCustodyDirectoryEntry(parent, name)
        if existing >= 0 {
            do {
                try validateDirectory(existing, owner: targetParentOwner, group: targetParentGroup, mode: targetParentMode)
            } catch {
                _ = close(existing)
                throw error
            }
            return existing
        }
        guard errno == ENOENT else { throw BrewMDMPreauthorisationCustodyError.unsafeRecord }

        // Publish only an exact directory, never chown or chmod a pre-existing one.
        let temporary = ".\(name).\(UUID().uuidString)"
        guard mkdirat(parent, temporary, 0o700) == 0 else {
            throw BrewMDMPreauthorisationCustodyError.unsafeRecord
        }
        defer { _ = unlinkat(parent, temporary, AT_REMOVEDIR) }
        let created = openCustodyDirectoryEntry(parent, temporary)
        guard created >= 0 else { throw BrewMDMPreauthorisationCustodyError.unsafeRecord }
        var published = false
        defer { if !published { _ = close(created) } }
        guard fchown(created, targetParentOwner, targetParentGroup) == 0,
              fchmod(created, targetParentMode) == 0, fsync(created) == 0 else {
            throw BrewMDMPreauthorisationCustodyError.unsafeRecord
        }
        try validateDirectory(created, owner: targetParentOwner, group: targetParentGroup, mode: targetParentMode)
        guard renameatx_np(parent, temporary, parent, name, UInt32(RENAME_EXCL)) == 0,
              fsync(parent) == 0 else {
            throw BrewMDMPreauthorisationCustodyError.unsafeRecord
        }
        published = true
        return created
    }

    private func openInstallBase(_ path: String) throws -> Int32 {
        let parent = try openCustodyDirectory(path)
        var status = stat()
        guard fstat(parent, &status) == 0, status.st_uid == targetParentOwner,
              status.st_mode & (S_IWGRP | S_IWOTH) == 0 else {
            _ = close(parent)
            throw BrewMDMPreauthorisationCustodyError.unsafeRecord
        }
        return parent
    }

    /// Moves a staged token into the daemon's custody. A newer one replaces one that the
    /// daemon still keeps, unless the daemon holds a claim made with it.
    @discardableResult
    package func transferIfPresent() throws -> BrewMDMPreauthorisationHandoffOutcome {
        let (sourceParentPath, sourceName) = splitCustodyPath(sourcePath)
        let sourceParent: Int32
        do {
            sourceParent = try openCustodyDirectory(sourceParentPath)
        } catch BrewMDMPreauthorisationCustodyError.absent {
            return .nothingStaged
        }
        defer { _ = close(sourceParent) }
        try validateDirectory(sourceParent, owner: sourceParentOwner, group: sourceParentGroup, mode: sourceParentMode)

        let source = openat(
            sourceParent,
            sourceName,
            O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
        )
        guard source >= 0 else {
            if errno == ENOENT { return .nothingStaged }
            throw BrewMDMPreauthorisationCustodyError.unsafeRecord
        }
        guard flock(source, LOCK_EX | LOCK_NB) == 0 else {
            _ = close(source)
            throw BrewMDMPreauthorisationCustodyError.unsafeRecord
        }
        defer { closeLockedToken(source) }
        var sourceStatus = stat()
        guard fstat(source, &sourceStatus) == 0,
              (sourceStatus.st_mode & S_IFMT) == S_IFREG,
              sourceStatus.st_uid == sourceOwner,
              sourceStatus.st_gid == sourceGroup,
              (sourceStatus.st_mode & 0o7777)
                == DarwinBrewMDMPreauthorisationCustodyContract.fileMode,
              sourceStatus.st_nlink == 1,
              sourceStatus.st_size == 43
        else {
            throw BrewMDMPreauthorisationCustodyError.unsafeRecord
        }
        let bytes = try readExactly43(from: source)
        guard let text = String(bytes: bytes, encoding: .utf8),
              (try? DeviceAuthenticationProtocolV2.decodeCanonicalBase64URL(
                text,
                expectedByteCount: DeviceAuthenticationV2Limits.credentialBytes
              )) != nil
        else {
            try retireStagedFile(sourceParent, sourceName, sourceStatus)
            throw BrewMDMPreauthorisationCustodyError.unsafeRecord
        }

        let (targetParentPath, targetName) = splitCustodyPath(targetPath)
        let targetParent = try openCustodyDirectory(targetParentPath)
        defer { _ = close(targetParent) }
        try validateDirectory(
            targetParent,
            owner: targetParentOwner,
            group: targetParentGroup,
            mode: targetParentMode
        )
        // Held until the replacement is published, so the daemon cannot claim with the old
        // token in between.
        let retained: Int32?
        do {
            retained = try openRetainedToken(targetParent, targetName)
        } catch is TokenLockHeld {
            return .claimHeld
        }
        defer { if let retained { closeLockedToken(retained) } }
        // Prepare an unpublished file while holding the staging inode lock. Retire
        // the source durably before publishing the target, so an interrupted install
        // cannot offer a second copy on retry. If interrupted here, restage a new grant.
        let temporary = ".\(targetName).tmp.\(UUID().uuidString)"
        let target = openat(
            targetParent,
            temporary,
            O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH,
            DarwinBrewMDMPreauthorisationCustodyContract.fileMode
        )
        guard target >= 0 else { throw BrewMDMPreauthorisationCustodyError.unsafeRecord }
        var published = false
        defer {
            _ = close(target)
            if !published { _ = unlinkat(targetParent, temporary, 0) }
        }
        guard fchmod(target, DarwinBrewMDMPreauthorisationCustodyContract.fileMode) == 0,
              writeAll(bytes, to: target), fsync(target) == 0 else {
            throw BrewMDMPreauthorisationCustodyError.unsafeRecord
        }
        try retireStagedFile(sourceParent, sourceName, sourceStatus)
        guard fchown(target, targetOwner, targetGroup) == 0, fsync(target) == 0,
              renameatx_np(
                targetParent, temporary, targetParent, targetName, retained == nil ? UInt32(RENAME_EXCL) : 0
              ) == 0 else {
            throw BrewMDMPreauthorisationCustodyError.unsafeRecord
        }
        published = true
        guard fsync(targetParent) == 0 else { throw BrewMDMPreauthorisationCustodyError.unsafeRecord }
        return retained == nil ? .stored : .replaced
    }

    /// The locked token file already in custody, or nil when there is none. Anything that the
    /// installer did not put there is refused, not replaced. The caller closes it.
    private func openRetainedToken(_ parent: Int32, _ name: String) throws -> Int32? {
        guard let descriptor = try openTokenAndLock(parent, name, beforeLock: { _ in try beforeTokenLock() }) else { return nil }
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFREG,
              status.st_uid == targetOwner,
              status.st_gid == targetGroup,
              (status.st_mode & 0o7777) == DarwinBrewMDMPreauthorisationCustodyContract.fileMode,
              status.st_nlink == 1
        else {
            closeLockedToken(descriptor)
            throw BrewMDMPreauthorisationCustodyError.unsafeRecord
        }
        return descriptor
    }

    private func retireStagedFile(_ parent: Int32, _ name: String, _ opened: stat) throws {
        var named = stat()
        guard fstatat(parent, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
              named.st_dev == opened.st_dev, named.st_ino == opened.st_ino, named.st_nlink == 1,
              unlinkat(parent, name, 0) == 0, fsync(parent) == 0 else {
            throw BrewMDMPreauthorisationCustodyError.unsafeRecord
        }
    }
}

/// Another process has the lock on the token's file.
private struct TokenLockHeld: Error {}

/// Opens the token's file and locks it, or returns nil when there is none. The caller closes it.
/// The file can be replaced between the open and the lock, and the lock is then on a file that
/// nobody else finds. So the open file is compared with what the name refers to now, and a
/// difference starts again. Whoever replaces or removes the file holds its lock, so the name
/// stays with this file from here on.
private func openTokenAndLock(
    _ parent: Int32, _ name: String, beforeLock: (Int32) throws -> Void
) throws -> Int32? {
    for _ in 0 ..< DarwinBrewMDMPreauthorisationCustodyContract.tokenLockAttempts {
        let descriptor = openat(
            parent, name, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
        )
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil }
            throw BrewMDMPreauthorisationCustodyError.unsafeRecord
        }
        do {
            try beforeLock(descriptor)
            if try lockNamedFile(descriptor, parent, name) { return descriptor }
        } catch {
            _ = close(descriptor)
            throw error
        }
        _ = close(descriptor)
    }
    throw BrewMDMPreauthorisationCustodyError.busy
}

/// Whether the locked file is still the one that `name` refers to.
private func lockNamedFile(_ descriptor: Int32, _ parent: Int32, _ name: String) throws -> Bool {
    guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
        if errno == EWOULDBLOCK { throw TokenLockHeld() }
        throw BrewMDMPreauthorisationCustodyError.unsafeRecord
    }
    var matches = false
    defer { if !matches { _ = flock(descriptor, LOCK_UN) } }
    var opened = stat()
    var named = stat()
    guard fstat(descriptor, &opened) == 0 else { throw BrewMDMPreauthorisationCustodyError.unsafeRecord }
    guard fstatat(parent, name, &named, AT_SYMLINK_NOFOLLOW) == 0 else {
        if errno == ENOENT { return false }
        throw BrewMDMPreauthorisationCustodyError.unsafeRecord
    }
    matches = named.st_dev == opened.st_dev && named.st_ino == opened.st_ino
    return matches
}

private func splitCustodyPath(_ path: String) -> (String, String) {
    let url = URL(filePath: path)
    return (url.deletingLastPathComponent().path, url.lastPathComponent)
}

private func openCustodyDirectory(_ path: String) throws -> Int32 {
    guard path.utf8.first == 0x2F, !path.utf8.contains([0x2F, 0x2F]) else {
        throw BrewMDMPreauthorisationCustodyError.unsafeRecord
    }
    var descriptor = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard descriptor >= 0 else {
        throw BrewMDMPreauthorisationCustodyError.unsafeRecord
    }
    for component in path.unicodeScalars.split(separator: "/").map(String.init) {
        guard component != ".", component != ".." else {
            _ = close(descriptor)
            throw BrewMDMPreauthorisationCustodyError.unsafeRecord
        }
        let next = openCustodyDirectoryEntry(descriptor, component)
        let savedErrno = errno
        _ = close(descriptor)
        guard next >= 0 else {
            if savedErrno == ENOENT {
                throw BrewMDMPreauthorisationCustodyError.absent
            }
            throw BrewMDMPreauthorisationCustodyError.unsafeRecord
        }
        descriptor = next
    }
    return descriptor
}

private func openCustodyDirectoryEntry(_ parent: Int32, _ name: String) -> Int32 {
    openat(parent, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH)
}

private func validateDirectory(
    _ descriptor: Int32,
    owner: uid_t,
    group: gid_t,
    mode: mode_t
) throws {
    var status = stat()
    guard fstat(descriptor, &status) == 0,
          (status.st_mode & S_IFMT) == S_IFDIR,
          status.st_uid == owner,
          status.st_gid == group,
          (status.st_mode & 0o7777) == mode
    else {
        throw BrewMDMPreauthorisationCustodyError.unsafeRecord
    }
}

package func readExactly43(from descriptor: Int32) throws -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: 43)
    var offset = 0
    while offset < bytes.count {
        let remaining = bytes.count - offset
        let count = bytes.withUnsafeMutableBytes { pointer in
            Darwin.read(
                descriptor,
                pointer.baseAddress!.advanced(by: offset),
                remaining
            )
        }
        if count > 0 {
            offset += count
            continue
        }
        if count < 0, errno == EINTR { continue }
        throw BrewMDMPreauthorisationCustodyError.unsafeRecord
    }
    var trailing: UInt8 = 0
    while true {
        let count = Darwin.read(descriptor, &trailing, 1)
        if count == 0 { break }
        if count < 0, errno == EINTR { continue }
        throw BrewMDMPreauthorisationCustodyError.unsafeRecord
    }
    return bytes
}

private func writeAll(_ bytes: [UInt8], to descriptor: Int32) -> Bool {
    bytes.withUnsafeBytes { pointer in
        var written = 0
        while written < bytes.count {
            let count = Darwin.write(
                descriptor,
                pointer.baseAddress!.advanced(by: written),
                bytes.count - written
            )
            if count > 0 {
                written += count
                continue
            }
            if count < 0, errno == EINTR { continue }
            return false
        }
        return true
    }
}
