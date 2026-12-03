import BrewMDMEnrollmentTransport
import BrewMDMProtocol
import BrewMDMXPC
import Darwin
import Foundation

package enum BrewMDMPreauthorisationCustodyError: Error, Equatable, Sendable {
    case absent
    case unsafeRecord
}

package enum DarwinBrewMDMPreauthorisationCustodyContract {
    package static let fileMode: mode_t = 0o600
    package static let stagingParentMode: mode_t = 0o700
    package static let daemonParentMode = BrewMDMPreauthorisedCustodyLayout.mode
}

package protocol BrewMDMPreauthorisationConsuming: Sendable {
    func consume() throws -> Data?
    func remove(_ expected: Data) throws
}

extension BrewMDMPreauthorisationConsuming {
    package func remove(_: Data) throws {}
}

package protocol BrewMDMReusableTokenTaking: Sendable {
    func take() throws -> Data?
}

package struct BrewMDMAbsentPreauthorisationConsumer: BrewMDMPreauthorisationConsuming,
    BrewMDMReusableTokenTaking
{
    package init() {}
    package func consume() throws -> Data? { nil }
    package func take() throws -> Data? { nil }
}

package struct DarwinBrewMDMPreauthorisationConsumer: BrewMDMPreauthorisationConsuming,
    BrewMDMReusableTokenTaking
{
    package static let daemonPath =
        "\(BrewMDMPreauthorisedCustodyLayout.directory)/\(BrewMDMPreauthorisedCustodyLayout.capabilityName)"

    package static let reusableTokenPath =
        "\(DarwinBrewMDMEnrollmentBindingStore.productionDirectory)/reusable-enrollment-token.v1"

    /// A helper coordinate may survive even when no daemon-side transition
    /// remains. Check its presence without reading or changing the record.
    static func requireNoLegacyPrepareBinding() throws {
        let parent: Int32
        do {
            parent = try openCustodyDirectory(BrewMDMPreauthorisedCustodyLayout.directory)
        } catch BrewMDMPreauthorisationCustodyError.absent {
            return
        }
        defer { _ = close(parent) }
        var status = stat()
        guard fstatat(parent, BrewMDMPreauthorisedCustodyLayout.prepareBindingName,
                      &status, AT_SYMLINK_NOFOLLOW) == -1, errno == ENOENT
        else { throw BrewMDMEnrollmentCustodyError.bindingConflict }
    }

    package static func reusableTokenConsumer() -> Self {
        let account = getpwnam("brewmdm")?.pointee
        let owner = account?.pw_uid ?? uid_t.max
        let group = account?.pw_gid ?? gid_t.max
        return Self(
            testPath: reusableTokenPath,
            parentOwner: owner, parentGroup: group, parentMode: 0o700,
            fileOwner: owner, fileGroup: group
        )
    }

    package let testPath: String
    private let parentOwner: uid_t
    private let parentGroup: gid_t
    private let parentMode: mode_t
    private let fileOwner: uid_t
    private let fileGroup: gid_t
    private let beforeCapabilityUnlink: @Sendable () throws -> Void

    package init() {
        let account = getpwnam("brewmdm")?.pointee
        testPath = Self.daemonPath
        parentOwner = 0
        parentGroup = account?.pw_gid ?? gid_t.max
        parentMode = DarwinBrewMDMPreauthorisationCustodyContract.daemonParentMode
        fileOwner = account?.pw_uid ?? uid_t.max
        fileGroup = account?.pw_gid ?? gid_t.max
        beforeCapabilityUnlink = {}
    }

    package init(
        testPath: String,
        parentOwner: uid_t,
        parentGroup: gid_t,
        parentMode: mode_t,
        fileOwner: uid_t,
        fileGroup: gid_t,
        beforeCapabilityUnlink: @escaping @Sendable () throws -> Void = {}
    ) {
        self.testPath = testPath
        self.parentOwner = parentOwner
        self.parentGroup = parentGroup
        self.parentMode = parentMode
        self.fileOwner = fileOwner
        self.fileGroup = fileGroup
        self.beforeCapabilityUnlink = beforeCapabilityUnlink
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

        let descriptor = openat(
            parent,
            name,
            O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
        )
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil }
            throw BrewMDMPreauthorisationCustodyError.unsafeRecord
        }
        defer { _ = close(descriptor) }

        try validateDirectory(
            parent,
            owner: parentOwner,
            group: parentGroup,
            mode: parentMode
        )
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              flock(descriptor, LOCK_EX | LOCK_NB) == 0,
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

    package func take() throws -> Data? {
        guard let input = try consume() else { return nil }
        try remove(input, requirePresent: true)
        return input
    }

    package func remove(_ expected: Data) throws {
        try remove(expected, requirePresent: false)
    }

    private func remove(_ expected: Data, requirePresent: Bool) throws {
        let (parentPath, name) = splitCustodyPath(testPath)
        let parent = try openCustodyDirectory(parentPath)
        defer { _ = close(parent) }
        try validateDirectory(parent, owner: parentOwner, group: parentGroup, mode: parentMode)

        let descriptor = openat(
            parent,
            name,
            O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
        )
        guard descriptor >= 0 else {
            if errno == ENOENT && !requirePresent { return }
            throw BrewMDMPreauthorisationCustodyError.unsafeRecord
        }
        defer { _ = close(descriptor) }

        var opened = stat()
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0,
              fstat(descriptor, &opened) == 0,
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

package enum BrewMDMPreauthorisedTransitionJournalFaultPoint: String, CaseIterable, Sendable {
    case beforeRecordFsync
    case afterRecordFsync
    case afterRenameBeforeDirectoryFsync
}

package struct DarwinBrewMDMPreauthorisedTransitionJournalSystemCalls: @unchecked Sendable {
    let shouldInterrupt: @Sendable (BrewMDMPreauthorisedTransitionJournalFaultPoint) -> Bool

    package static let live = Self(shouldInterrupt: { _ in false })

    package init(
        shouldInterrupt: @escaping @Sendable (
            BrewMDMPreauthorisedTransitionJournalFaultPoint
        ) -> Bool
    ) {
        self.shouldInterrupt = shouldInterrupt
    }
}

package final class DarwinBrewMDMPreauthorisedTransitionJournal:
    PreauthorisedEnrollmentTransitionRecording, @unchecked Sendable
{
    package static let productionPath =
        "\(BrewMDMPreauthorisedCustodyLayout.directory)/\(BrewMDMPreauthorisedCustodyLayout.transitionName)"
    private let path: String
    private let parentOwner: uid_t
    private let parentGroup: gid_t
    private let parentMode: mode_t
    private let fileOwner: uid_t
    private let fileGroup: gid_t
    private let calls: DarwinBrewMDMPreauthorisedTransitionJournalSystemCalls
    private let lock = NSLock()

    package init() {
        let account = getpwnam("brewmdm")?.pointee
        path = Self.productionPath
        parentOwner = 0
        parentGroup = account?.pw_gid ?? gid_t.max
        parentMode = DarwinBrewMDMPreauthorisationCustodyContract.daemonParentMode
        fileOwner = account?.pw_uid ?? uid_t.max
        fileGroup = account?.pw_gid ?? gid_t.max
        calls = .live
    }

    package init(
        testPath: String,
        parentOwner: uid_t,
        parentGroup: gid_t,
        parentMode: mode_t,
        fileOwner: uid_t,
        fileGroup: gid_t,
        calls: DarwinBrewMDMPreauthorisedTransitionJournalSystemCalls = .live
    ) {
        path = testPath
        self.parentOwner = parentOwner
        self.parentGroup = parentGroup
        self.parentMode = parentMode
        self.fileOwner = fileOwner
        self.fileGroup = fileGroup
        self.calls = calls
    }

    package func commit(_ record: PreauthorisedEnrollmentTransitionRecord) throws {
        try lock.withLock {
            guard !record.canonicalPayload.contains(Data("\"preAuthorization\"".utf8)) else {
                throw BrewMDMPreauthorisationCustodyError.unsafeRecord
            }
            let data = try JSONSerialization.data(withJSONObject: [
                "payload": record.canonicalPayload.base64EncodedString(),
                "phase": record.phase.rawValue,
                "version": 1,
            ], options: [.sortedKeys, .withoutEscapingSlashes])
            guard data.count <= 65_536 else {
                throw BrewMDMPreauthorisationCustodyError.unsafeRecord
            }
            let (parentPath, name) = splitCustodyPath(path)
            let parent = try openCustodyDirectory(parentPath)
            defer { _ = close(parent) }
            try validateDirectory(parent, owner: parentOwner, group: parentGroup, mode: parentMode)
            let temporary = ".\(name).tmp.\(UUID().uuidString)"
            let descriptor = openat(
                parent,
                temporary,
                O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH,
                0o600
            )
            guard descriptor >= 0 else {
                throw BrewMDMPreauthorisationCustodyError.unsafeRecord
            }
            var renamed = false
            defer {
                _ = close(descriptor)
                if !renamed { _ = unlinkat(parent, temporary, 0) }
            }
            guard fchown(descriptor, fileOwner, fileGroup) == 0,
                  fchmod(descriptor, 0o600) == 0,
                  writeAll(Array(data), to: descriptor),
                  !calls.shouldInterrupt(.beforeRecordFsync),
                  fsync(descriptor) == 0,
                  !calls.shouldInterrupt(.afterRecordFsync),
                  renameat(parent, temporary, parent, name) == 0
            else { throw BrewMDMPreauthorisationCustodyError.unsafeRecord }
            renamed = true
            guard !calls.shouldInterrupt(.afterRenameBeforeDirectoryFsync), fsync(parent) == 0 else {
                throw BrewMDMPreauthorisationCustodyError.unsafeRecord
            }
        }
    }

    package func read() throws -> PreauthorisedEnrollmentTransitionRecord? {
        try lock.withLock {
            let (parentPath, name) = splitCustodyPath(path)
            let parent: Int32
            do {
                parent = try openCustodyDirectory(parentPath)
            } catch BrewMDMPreauthorisationCustodyError.absent {
                return nil
            }
            defer { _ = close(parent) }
            let descriptor = openat(
                parent,
                name,
                O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
            )
            guard descriptor >= 0 else {
                if errno == ENOENT { return nil }
                throw BrewMDMPreauthorisationCustodyError.unsafeRecord
            }
            defer { _ = close(descriptor) }
            // An absent record reads as absent on any home layout; the parent is
            // validated only once a record exists to be trusted.
            try validateDirectory(parent, owner: parentOwner, group: parentGroup, mode: parentMode)
            var status = stat()
            guard fstat(descriptor, &status) == 0,
                  (status.st_mode & S_IFMT) == S_IFREG,
                  status.st_uid == fileOwner,
                  status.st_gid == fileGroup,
                  (status.st_mode & 0o7777) == 0o600,
                  status.st_nlink == 1,
                  status.st_size > 0,
                  status.st_size <= 65_536
            else { throw BrewMDMPreauthorisationCustodyError.unsafeRecord }
            var bytes = [UInt8](repeating: 0, count: Int(status.st_size))
            var offset = 0
            while offset < bytes.count {
                let remaining = bytes.count - offset
                let count = bytes.withUnsafeMutableBytes {
                    Darwin.read(descriptor, $0.baseAddress!.advanced(by: offset), remaining)
                }
                if count > 0 { offset += count; continue }
                if count < 0, errno == EINTR { continue }
                throw BrewMDMPreauthorisationCustodyError.unsafeRecord
            }
            guard let value = try JSONSerialization.jsonObject(with: Data(bytes)) as? [String: Any],
                  value.count == 3,
                  (value["version"] as? NSNumber)?.intValue == 1,
                  let phaseRaw = value["phase"] as? String,
                  let phase = PreauthorisedEnrollmentTransitionPhase(rawValue: phaseRaw),
                  let payloadText = value["payload"] as? String,
                  let payload = Data(base64Encoded: payloadText)
            else { throw BrewMDMPreauthorisationCustodyError.unsafeRecord }
            return try PreauthorisedEnrollmentTransitionRecord(
                phase: phase,
                canonicalPayload: payload
            )
        }
    }

    package func removeAfterTerminal() throws {
        try lock.withLock {
            let (parentPath, name) = splitCustodyPath(path)
            let parent = try openCustodyDirectory(parentPath)
            defer { _ = close(parent) }
            try validateDirectory(parent, owner: parentOwner, group: parentGroup, mode: parentMode)
            guard unlinkat(parent, name, 0) == 0 || errno == ENOENT,
                  fsync(parent) == 0
            else {
                throw BrewMDMPreauthorisationCustodyError.unsafeRecord
            }
        }
    }
}

package struct DarwinBrewMDMPreauthorisationHandoff {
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
        targetGroup: gid_t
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
    }

    /// Prepare custody on every install, whether or not the deployment tool staged a file.
    /// Staging is optional and must not make an otherwise valid package fail.
    package func install() throws {
        guard targetParentGroup != gid_t.max, targetOwner != uid_t.max else {
            throw BrewMDMPreauthorisationCustodyError.unsafeRecord
        }
        try ensureTargetDirectory()
        do {
            try transferIfPresent()
        } catch BrewMDMPreauthorisationCustodyError.unsafeRecord {
            // Do not print the path, the bytes or the underlying read error.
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

    private func removeCustodyRecords(_ descriptor: Int32) throws {
        typealias Layout = BrewMDMPreauthorisedCustodyLayout
        let records: Set<String> = [
            Layout.capabilityName, Layout.transitionName, Layout.prepareBindingName,
            Layout.prepareLockName, Layout.zeroUseTerminalName, Layout.responseTrustName, Layout.responseTrustLockName,
        ]
        let temporaryPrefixes = records.map { ".\($0).tmp." }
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
            guard let name, records.contains(name) || temporaryPrefixes.contains(where: {
                name.hasPrefix($0) && UUID(uuidString: String(name.dropFirst($0.count))) != nil
            }) else { throw BrewMDMPreauthorisationCustodyError.unsafeRecord }
            names.append(name)
        }
        for name in names {
            guard unlinkat(descriptor, name, 0) == 0 || errno == ENOENT else {
                throw BrewMDMPreauthorisationCustodyError.unsafeRecord
            }
        }
        guard fsync(descriptor) == 0 else { throw BrewMDMPreauthorisationCustodyError.unsafeRecord }
    }

    private func ensureTargetDirectory() throws {
        let (directory, _) = splitCustodyPath(targetPath)
        let (base, name) = splitCustodyPath(directory)
        let parent = try openInstallBase(base)
        defer { _ = close(parent) }
        let existing = openCustodyDirectoryEntry(parent, name)
        if existing >= 0 {
            defer { _ = close(existing) }
            try validateDirectory(existing, owner: targetParentOwner, group: targetParentGroup, mode: targetParentMode)
            return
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
        defer { _ = close(created) }
        guard fchown(created, targetParentOwner, targetParentGroup) == 0,
              fchmod(created, targetParentMode) == 0, fsync(created) == 0 else {
            throw BrewMDMPreauthorisationCustodyError.unsafeRecord
        }
        try validateDirectory(created, owner: targetParentOwner, group: targetParentGroup, mode: targetParentMode)
        guard renameatx_np(parent, temporary, parent, name, UInt32(RENAME_EXCL)) == 0,
              fsync(parent) == 0 else {
            throw BrewMDMPreauthorisationCustodyError.unsafeRecord
        }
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

    package func transferIfPresent() throws {
        let (sourceParentPath, sourceName) = splitCustodyPath(sourcePath)
        let sourceParent: Int32
        do {
            sourceParent = try openCustodyDirectory(sourceParentPath)
        } catch BrewMDMPreauthorisationCustodyError.absent {
            return
        }
        defer { _ = close(sourceParent) }
        try validateDirectory(sourceParent, owner: sourceParentOwner, group: sourceParentGroup, mode: sourceParentMode)

        let source = openat(
            sourceParent,
            sourceName,
            O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
        )
        guard source >= 0 else {
            if errno == ENOENT { return }
            throw BrewMDMPreauthorisationCustodyError.unsafeRecord
        }
        defer { _ = close(source) }
        var sourceStatus = stat()
        guard flock(source, LOCK_EX | LOCK_NB) == 0,
              fstat(source, &sourceStatus) == 0,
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
        var existing = stat()
        guard fstatat(targetParent, targetName, &existing, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else {
            throw BrewMDMPreauthorisationCustodyError.unsafeRecord
        }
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
              renameatx_np(targetParent, temporary, targetParent, targetName, UInt32(RENAME_EXCL)) == 0 else {
            throw BrewMDMPreauthorisationCustodyError.unsafeRecord
        }
        published = true
        guard fsync(targetParent) == 0 else { throw BrewMDMPreauthorisationCustodyError.unsafeRecord }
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

private func splitCustodyPath(_ path: String) -> (String, String) {
    let url = URL(filePath: path)
    return (url.deletingLastPathComponent().path, url.lastPathComponent)
}

private func openCustodyDirectory(_ path: String) throws -> Int32 {
    guard path.first == "/", !path.contains("//") else {
        throw BrewMDMPreauthorisationCustodyError.unsafeRecord
    }
    var descriptor = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard descriptor >= 0 else {
        throw BrewMDMPreauthorisationCustodyError.unsafeRecord
    }
    for component in path.split(separator: "/") {
        guard component != ".", component != ".." else {
            _ = close(descriptor)
            throw BrewMDMPreauthorisationCustodyError.unsafeRecord
        }
        let next = openCustodyDirectoryEntry(descriptor, String(component))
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
