import Darwin
import Foundation

// Package execution never inherits the service account's persistent HOME.
// The descriptors remain open through spawn so a pathname replacement cannot
// redirect Homebrew to ambient configuration.
package final class HomebrewPackageExecutionHome: @unchecked Sendable {
    private let parentFD: Int32
    private let childFD: Int32
    private let childName: String
    private let parentPath: String
    private let parentDevice: dev_t
    private let parentInode: ino_t
    private let childDevice: dev_t
    private let childInode: ino_t
    package let path: String

    package init(
        parentPath: String = "/private/var/db/brewmdm/package-homes",
        ownerUID: uid_t = geteuid()
    ) throws {
        var openedParent = open(parentPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        if openedParent < 0, errno == ENOENT {
            guard mkdir(parentPath, S_IRWXU) == 0 || errno == EEXIST else {
                throw MacOSHomebrewProcessError.launchFailed
            }
            openedParent = open(parentPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        }
        parentFD = openedParent
        guard parentFD >= 0 else { throw MacOSHomebrewProcessError.launchFailed }
        var parent = stat()
        guard fstat(parentFD, &parent) == 0, (parent.st_mode & S_IFMT) == S_IFDIR,
              parent.st_uid == ownerUID, (parent.st_mode & 0o7777) == S_IRWXU
        else { close(parentFD); throw MacOSHomebrewProcessError.launchFailed }
        self.parentPath = parentPath
        parentDevice = parent.st_dev
        parentInode = parent.st_ino
        childName = UUID().uuidString.lowercased()
        guard mkdirat(parentFD, childName, S_IRWXU) == 0 else {
            close(parentFD); throw MacOSHomebrewProcessError.launchFailed
        }
        childFD = openat(parentFD, childName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard childFD >= 0 else {
            _ = unlinkat(parentFD, childName, AT_REMOVEDIR); close(parentFD)
            throw MacOSHomebrewProcessError.launchFailed
        }
        var child = stat()
        guard fstat(childFD, &child) == 0, (child.st_mode & S_IFMT) == S_IFDIR,
              child.st_uid == ownerUID, (child.st_mode & 0o7777) == S_IRWXU,
              try Self.isEmpty(childFD)
        else {
            close(childFD); _ = unlinkat(parentFD, childName, AT_REMOVEDIR); close(parentFD)
            throw MacOSHomebrewProcessError.launchFailed
        }
        childDevice = child.st_dev
        childInode = child.st_ino
        path = parentPath + "/" + childName
    }

    package func validateImmediatelyBeforeSpawn(ownerUID: uid_t = geteuid()) throws {
        var currentParent = stat()
        guard lstat(parentPath, &currentParent) == 0,
              (currentParent.st_mode & S_IFMT) == S_IFDIR,
              currentParent.st_dev == parentDevice,
              currentParent.st_ino == parentInode,
              currentParent.st_uid == ownerUID,
              (currentParent.st_mode & 0o7777) == S_IRWXU
        else { throw MacOSHomebrewProcessError.launchFailed }
        var current = stat()
        guard fstat(childFD, &current) == 0, current.st_dev == childDevice,
              current.st_ino == childInode, current.st_uid == ownerUID,
              (current.st_mode & 0o7777) == S_IRWXU,
              fstatat(parentFD, childName, &current, AT_SYMLINK_NOFOLLOW) == 0,
              current.st_dev == childDevice, current.st_ino == childInode,
              try Self.isEmpty(childFD)
        else { throw MacOSHomebrewProcessError.launchFailed }
    }

    deinit {
        _ = unlinkat(parentFD, childName, AT_REMOVEDIR)
        _ = close(childFD)
        _ = close(parentFD)
    }

    private static func isEmpty(_ fd: Int32) throws -> Bool {
        let duplicate = dup(fd)
        guard duplicate >= 0, let directory = fdopendir(duplicate) else {
            if duplicate >= 0 { _ = close(duplicate) }
            throw MacOSHomebrewProcessError.launchFailed
        }
        defer { _ = closedir(directory) }
        while let entry = readdir(directory) {
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN)) { String(cString: $0) }
            }
            if name != "." && name != ".." { return false }
        }
        return true
    }
}
