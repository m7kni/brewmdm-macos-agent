import Darwin
import Foundation

/// A new owner-only directory inside a trusted parent, empty unless it is given
/// a Homebrew trust store. The descriptors stay open until release so a pathname
/// replacement is detected before spawn.
final class IsolatedExecutionHome: Sendable {
    private let parentFD: Int32
    private let childFD: Int32
    private let childName: String
    private let parentPath: String
    private let parentDevice: dev_t
    private let parentInode: ino_t
    private let childDevice: dev_t
    private let childInode: ino_t
    private let trustStore: SeededTrustStore?
    let path: String

    init(parentPath: String, ownerUID: uid_t, trustStore bytes: Data? = nil) throws {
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
              try Self.entries(childFD).isEmpty
        else {
            close(childFD); _ = unlinkat(parentFD, childName, AT_REMOVEDIR); close(parentFD)
            throw MacOSHomebrewProcessError.launchFailed
        }
        do {
            let home = childFD
            trustStore = try bytes.map { try SeededTrustStore(bytes: $0, home: home) }
        } catch {
            close(childFD); _ = unlinkat(parentFD, childName, AT_REMOVEDIR); close(parentFD)
            throw error
        }
        childDevice = child.st_dev
        childInode = child.st_ino
        path = parentPath + "/" + childName
    }

    func validateImmediatelyBeforeSpawn(ownerUID: uid_t) throws {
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
              try Self.entries(childFD) == (trustStore == nil ? [] : [SeededTrustStore.directoryName])
        else { throw MacOSHomebrewProcessError.launchFailed }
        try trustStore?.validate(home: childFD, ownerUID: ownerUID)
    }

    deinit {
        trustStore?.remove(home: childFD)
        _ = unlinkat(parentFD, childName, AT_REMOVEDIR)
        _ = close(childFD)
        _ = close(parentFD)
    }

    /// Opens the directory again: a duplicated descriptor would share one read
    /// position, and a second listing would then start at the end.
    fileprivate static func entries(_ fd: Int32) throws -> [String] {
        let listing = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard listing >= 0, let directory = fdopendir(listing) else {
            if listing >= 0 { _ = close(listing) }
            throw MacOSHomebrewProcessError.launchFailed
        }
        defer { _ = closedir(directory) }
        var names: [String] = []
        while let entry = readdir(directory) {
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN)) { String(cString: $0) }
            }
            if name != "." && name != ".." { names.append(name) }
        }
        return names
    }
}

/// `homebrew/trust.json` in an execution home. Homebrew refuses a store that
/// others can write, and the child must start with exactly the bytes written.
private struct SeededTrustStore: Sendable {
    static let directoryName = "homebrew"
    private static let fileName = "trust.json"
    private let bytes: Data

    init(bytes: Data, home: Int32) throws {
        self.bytes = bytes
        guard mkdirat(home, Self.directoryName, S_IRWXU) == 0 else { throw MacOSHomebrewProcessError.launchFailed }
        do {
            try write(home: home)
        } catch {
            remove(home: home)
            throw error
        }
    }

    private func write(home: Int32) throws {
        let directory = openat(home, Self.directoryName, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directory >= 0 else { throw MacOSHomebrewProcessError.launchFailed }
        defer { _ = close(directory) }
        let file = openat(
            directory, Self.fileName, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, S_IRUSR | S_IWUSR
        )
        guard file >= 0 else { throw MacOSHomebrewProcessError.launchFailed }
        defer { _ = close(file) }
        try bytes.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(file, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                guard written > 0 else { throw MacOSHomebrewProcessError.launchFailed }
                offset += written
            }
        }
    }

    func validate(home: Int32, ownerUID: uid_t) throws {
        let directory = openat(home, Self.directoryName, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directory >= 0 else { throw MacOSHomebrewProcessError.launchFailed }
        defer { _ = close(directory) }
        let file = openat(directory, Self.fileName, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard file >= 0 else { throw MacOSHomebrewProcessError.launchFailed }
        defer { _ = close(file) }
        var parent = stat()
        var status = stat()
        guard fstat(directory, &parent) == 0, parent.st_uid == ownerUID, (parent.st_mode & 0o7777) == S_IRWXU,
              try IsolatedExecutionHome.entries(directory) == [Self.fileName],
              fstat(file, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG, status.st_uid == ownerUID,
              (status.st_mode & 0o7777) == S_IRUSR | S_IWUSR, status.st_nlink == 1,
              status.st_size == bytes.count
        else { throw MacOSHomebrewProcessError.launchFailed }
        var current = [UInt8](repeating: 0, count: bytes.count)
        guard pread(file, &current, current.count, 0) == current.count, Data(current) == bytes else {
            throw MacOSHomebrewProcessError.launchFailed
        }
    }

    /// Homebrew leaves a lock file beside the store.
    func remove(home: Int32) {
        let directory = openat(home, Self.directoryName, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        if directory >= 0 {
            _ = unlinkat(directory, Self.fileName, 0)
            _ = unlinkat(directory, Self.fileName + ".lock", 0)
            _ = close(directory)
        }
        _ = unlinkat(home, Self.directoryName, AT_REMOVEDIR)
    }
}
