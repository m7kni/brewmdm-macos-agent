import BrewMDMServiceLifecycle
import Darwin
import Foundation

package enum BrewMDMHomebrewPreparationError: Error, Equatable {
    case unsupportedPlatform
    case existingAgentInstall
    case prefixNotAbsent
    case unsafePreference
    case preferencePublicationFailed
}

/// Only stages the fixed account and vendor owner preference. Package delivery
/// and execution of the official installer remain outside the agent.
package struct BrewMDMHomebrewPreparation {
    let serviceSystem: any BrewMDMServiceAccountSystem
    let stateStore: any BrewMDMInstallStateStoring
    let requireAbsentPrefix: () throws -> Void
    let preference: BrewMDMHomebrewOwnerPreference

    package init(serviceSystem: any BrewMDMServiceAccountSystem, stateStore: any BrewMDMInstallStateStoring) {
        self.init(
            serviceSystem: serviceSystem,
            stateStore: stateStore,
            requireAbsentPrefix: { try Self.checkPrefix(parentDirectory: "/opt", owner: 0) },
            preference: .init(directory: "/private/var/tmp", owner: 0, group: 0)
        )
    }

    init(
        serviceSystem: any BrewMDMServiceAccountSystem,
        stateStore: any BrewMDMInstallStateStoring,
        requireAbsentPrefix: @escaping () throws -> Void,
        preference: BrewMDMHomebrewOwnerPreference
    ) {
        self.serviceSystem = serviceSystem
        self.stateStore = stateStore
        self.requireAbsentPrefix = requireAbsentPrefix
        self.preference = preference
    }

    package func prepare() throws {
        #if arch(arm64)
        guard ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 else {
            throw BrewMDMHomebrewPreparationError.unsupportedPlatform
        }
        try prepareAccount()
        #else
        throw BrewMDMHomebrewPreparationError.unsupportedPlatform
        #endif
    }

    func prepareAccount() throws {
        try stateStore.withExclusiveOperation {
            do {
                _ = try stateStore.read()
                throw BrewMDMHomebrewPreparationError.existingAgentInstall
            } catch BrewMDMInstallStateError.absent {
                // This is pre-agent provisioning, not an install or upgrade.
            }
            try requireAbsentPrefix()
            try preference.inspect()
            _ = try BrewMDMServiceAccountLifecycle(system: serviceSystem).ensure()
            try requireAbsentPrefix()
            // If publishing fails, leave the exact account for a retry. The
            // next ordinary install must not claim it owns account deletion.
            try preference.publish()
        }
    }

    static func checkPrefix(parentDirectory: String, owner: uid_t) throws {
        let parent = open(parentDirectory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard parent >= 0 else {
            if errno == ENOENT { return }
            throw BrewMDMHomebrewPreparationError.prefixNotAbsent
        }
        defer { _ = close(parent) }
        var metadata = stat()
        guard fstat(parent, &metadata) == 0, metadata.st_uid == owner, metadata.st_mode & 0o022 == 0,
              fstatat(parent, "homebrew", &metadata, AT_SYMLINK_NOFOLLOW) == -1, errno == ENOENT
        else { throw BrewMDMHomebrewPreparationError.prefixNotAbsent }
    }
}

struct BrewMDMHomebrewOwnerPreference {
    private static let name = ".homebrew_pkg_user.plist"
    private static let bytes = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict><key>HOMEBREW_PKG_USER</key><string>brewmdm</string></dict></plist>
        """.utf8)

    let directory: String
    let owner: uid_t
    let group: gid_t

    func inspect() throws {
        try withDirectory { _ = try existsWithExpectedContents($0) }
    }

    func publish() throws {
        try withDirectory { parent in
            if try existsWithExpectedContents(parent) { return }
            let temporary = ".brewmdm-homebrew-owner-\(UUID().uuidString)"
            let file = openat(parent, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard file >= 0 else { throw BrewMDMHomebrewPreparationError.preferencePublicationFailed }
            defer {
                _ = close(file)
                _ = unlinkat(parent, temporary, 0)
            }
            // Publish only after the whole file and vendor-required metadata
            // are in place. Never replace another owner's file or a symlink.
            guard fchown(file, owner, group) == 0, fchmod(file, 0o600) == 0, Self.hasNoACL(file),
                  Self.bytes.withUnsafeBytes({ Darwin.write(file, $0.baseAddress, $0.count) }) == Self.bytes.count,
                  fsync(file) == 0,
                  renameatx_np(parent, temporary, parent, Self.name, UInt32(RENAME_EXCL)) == 0
            else { throw BrewMDMHomebrewPreparationError.preferencePublicationFailed }
        }
    }

    private func withDirectory<Result>(_ body: (Int32) throws -> Result) throws -> Result {
        let parent = open(directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard parent >= 0 else { throw BrewMDMHomebrewPreparationError.unsafePreference }
        defer { _ = close(parent) }
        var metadata = stat()
        guard fstat(parent, &metadata) == 0, metadata.st_uid == owner,
              metadata.st_mode & 0o022 == 0 || metadata.st_mode & 0o1000 != 0,
              Self.hasNoACL(parent)
        else { throw BrewMDMHomebrewPreparationError.unsafePreference }
        return try body(parent)
    }

    private func existsWithExpectedContents(_ parent: Int32) throws -> Bool {
        var metadata = stat()
        if fstatat(parent, Self.name, &metadata, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT { return false }
        guard (metadata.st_mode & S_IFMT) == S_IFREG, metadata.st_uid == owner else {
            throw BrewMDMHomebrewPreparationError.unsafePreference
        }
        let file = openat(parent, Self.name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard file >= 0 else { throw BrewMDMHomebrewPreparationError.unsafePreference }
        defer { _ = close(file) }
        guard fstat(file, &metadata) == 0, (metadata.st_mode & S_IFMT) == S_IFREG,
              metadata.st_uid == owner, metadata.st_gid == group, metadata.st_mode & 0o7777 == 0o600,
              metadata.st_nlink == 1, metadata.st_size == off_t(Self.bytes.count), Self.hasNoACL(file)
        else { throw BrewMDMHomebrewPreparationError.unsafePreference }
        var data = Data(count: Self.bytes.count)
        guard data.withUnsafeMutableBytes({ Darwin.read(file, $0.baseAddress, $0.count) }) == Self.bytes.count,
              data == Self.bytes else { throw BrewMDMHomebrewPreparationError.unsafePreference }
        return true
    }

    private static func hasNoACL(_ file: Int32) -> Bool {
        errno = 0
        guard let acl = acl_get_fd(file) else { return errno == ENOENT }
        defer { _ = acl_free(UnsafeMutableRawPointer(acl)) }
        var entry: acl_entry_t?
        return acl_get_entry(acl, Int32(ACL_FIRST_ENTRY.rawValue), &entry) == -1 && errno == EINVAL
    }
}
