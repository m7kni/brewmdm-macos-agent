import Darwin
import Foundation

struct ScriptRunnerOwner: Equatable, Sendable {
    let userID: uid_t
    let groupID: gid_t
}

enum ScriptRunnerFileError: Error, Equatable, Sendable {
    /// Something that this job must not trust stands at the path.
    case unsafe
    case unavailable
}

/// A file that is replaced whole. Its temporary name is fixed, so a crash leaves
/// at most one, and the next write and the uninstaller both know it.
struct ScriptRunnerFileName: Equatable, Sendable {
    let name: String
    let temporaryName: String
}

enum ScriptRunnerFile {
    /// Reads one regular file, once, into memory. Nil when it does not exist.
    /// No symbolic link is followed anywhere in the path, and opening never blocks.
    ///
    /// `hasOneName` refuses a file with a second hard link. It is only for a file that another
    /// account writes. For root's own files the owner and the mode decide.
    static func read(
        path: String, maximumBytes: Int, owner: uid_t, group: gid_t? = nil, mode: mode_t? = nil,
        hasOneName: Bool = false
    ) throws -> Data? {
        let descriptor = Darwin.open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY)
        let failure = errno
        guard descriptor >= 0 else {
            if failure == ENOENT { return nil }
            throw ScriptRunnerFileError.unsafe
        }
        defer { _ = Darwin.close(descriptor) }
        return try contents(
            of: descriptor, maximumBytes: maximumBytes, owner: owner, group: group, mode: mode, hasOneName: hasOneName
        )
    }

    /// The checks are made on the open file, so a name that changes afterwards has no effect.
    static func contents(
        of descriptor: Int32, maximumBytes: Int, owner: uid_t, group: gid_t?, mode: mode_t?, hasOneName: Bool = false
    ) throws -> Data {
        var status = stat()
        guard Darwin.fstat(descriptor, &status) == 0 else { throw ScriptRunnerFileError.unavailable }
        guard (status.st_mode & S_IFMT) == S_IFREG,
              !hasOneName || status.st_nlink == 1,
              status.st_uid == owner,
              group.map({ status.st_gid == $0 }) ?? true,
              mode.map({ (status.st_mode & 0o7777) == $0 }) ?? true,
              status.st_size > 0,
              status.st_size <= maximumBytes
        else { throw ScriptRunnerFileError.unsafe }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw ScriptRunnerFileError.unavailable }
            if count == 0 { break }
            // The file can grow while it is read.
            guard data.count <= maximumBytes - count else { throw ScriptRunnerFileError.unsafe }
            data.append(buffer, count: count)
        }
        guard !data.isEmpty else { throw ScriptRunnerFileError.unsafe }
        return data
    }

    static func write(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(descriptor, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw ScriptRunnerFileError.unavailable }
                offset += count
            }
        }
    }

    /// Asks the drive itself to write, because a start must be on disk before the script runs.
    static func flush(_ descriptor: Int32) -> Bool {
        fcntl(descriptor, F_FULLFSYNC) == 0 || fsync(descriptor) == 0
    }
}

/// One of the runner's own directories, held open. Everything in it is reached
/// through the descriptor, so no later path lookup can lead elsewhere.
final class ScriptRunnerDirectory: Sendable {
    let descriptor: Int32

    private init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    deinit {
        _ = Darwin.close(descriptor)
    }

    static func opened(path: String, owner: ScriptRunnerOwner, mode: mode_t) throws -> ScriptRunnerDirectory {
        if Darwin.mkdir(path, mode) != 0, errno != EEXIST { throw ScriptRunnerFileError.unavailable }
        return try adopt(
            Darwin.open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY), owner: owner, mode: mode
        )
    }

    func child(_ name: String, owner: ScriptRunnerOwner, mode: mode_t) throws -> ScriptRunnerDirectory {
        if Darwin.mkdirat(descriptor, name, mode) != 0, errno != EEXIST { throw ScriptRunnerFileError.unavailable }
        return try Self.adopt(
            Darwin.openat(descriptor, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW),
            owner: owner, mode: mode
        )
    }

    /// Fails when the name is already there.
    func newChild(_ name: String, owner: ScriptRunnerOwner, mode: mode_t) throws -> ScriptRunnerDirectory {
        guard Darwin.mkdirat(descriptor, name, S_IRWXU) == 0 else { throw ScriptRunnerFileError.unavailable }
        return try child(name, owner: owner, mode: mode)
    }

    /// Changes the open directory itself, so no name can be swapped underneath.
    func give(to owner: ScriptRunnerOwner) throws {
        guard fchown(descriptor, owner.userID, owner.groupID) == 0 else { throw ScriptRunnerFileError.unavailable }
    }

    /// A directory of the right owner that nobody else could write to is safe to keep. Its group
    /// and mode are set again, because a crash can come between creating it and setting them.
    private static func adopt(
        _ descriptor: Int32, owner: ScriptRunnerOwner, mode: mode_t
    ) throws -> ScriptRunnerDirectory {
        guard descriptor >= 0 else { throw ScriptRunnerFileError.unsafe }
        let directory = ScriptRunnerDirectory(descriptor: descriptor)
        var status = stat()
        guard Darwin.fstat(descriptor, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFDIR,
              status.st_uid == owner.userID,
              (status.st_mode & (S_IWGRP | S_IWOTH)) == 0
        else { throw ScriptRunnerFileError.unsafe }
        if status.st_gid != owner.groupID || (status.st_mode & 0o7777) != mode {
            guard fchown(descriptor, owner.userID, owner.groupID) == 0, fchmod(descriptor, mode) == 0 else {
                throw ScriptRunnerFileError.unavailable
            }
        }
        return directory
    }

    /// Nil when the file does not exist.
    func read(_ name: String, maximumBytes: Int, owner: uid_t) throws -> Data? {
        let file = Darwin.openat(descriptor, name, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        let failure = errno
        guard file >= 0 else {
            if failure == ENOENT { return nil }
            // A link here is damage. Anything else may pass.
            throw failure == ELOOP ? ScriptRunnerFileError.unsafe : ScriptRunnerFileError.unavailable
        }
        defer { _ = Darwin.close(file) }
        return try ScriptRunnerFile.contents(
            of: file, maximumBytes: maximumBytes, owner: owner, group: nil, mode: nil
        )
    }

    /// Writes a new file and renames it into place. When this returns, both are on disk.
    func replace(_ file: ScriptRunnerFileName, with data: Data, owner: ScriptRunnerOwner, mode: mode_t) throws {
        try remove(file.temporaryName)
        do {
            try create(file.temporaryName, with: data, owner: owner, mode: mode)
            guard Darwin.renameat(descriptor, file.temporaryName, descriptor, file.name) == 0 else {
                throw ScriptRunnerFileError.unavailable
            }
        } catch {
            // A partial write can hold the last free blocks until the next pass.
            try? remove(file.temporaryName)
            throw error
        }
        guard ScriptRunnerFile.flush(descriptor) else { throw ScriptRunnerFileError.unavailable }
    }

    /// Fails when the name is already there, whatever it is. `reader` is one more account that may
    /// read the file and not change it.
    func create(
        _ name: String, with data: Data, owner: ScriptRunnerOwner, mode: mode_t, reader: uid_t? = nil
    ) throws {
        let output = Darwin.openat(
            descriptor, name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, S_IRUSR | S_IWUSR
        )
        guard output >= 0 else { throw ScriptRunnerFileError.unavailable }
        defer { _ = Darwin.close(output) }
        try ScriptRunnerFile.write(data, to: output)
        guard fchown(output, owner.userID, owner.groupID) == 0,
              fchmod(output, mode) == 0,
              reader.map({ Self.allowReading(output, by: $0) }) ?? true,
              ScriptRunnerFile.flush(output)
        else { throw ScriptRunnerFileError.unavailable }
    }

    /// An access control list, because a group would let in more than one person.
    private static func allowReading(_ descriptor: Int32, by reader: uid_t) -> Bool {
        guard let list = acl_from_text("!#acl 1\nuser:::\(reader):allow:read\n") else { return false }
        defer { _ = acl_free(UnsafeMutableRawPointer(list)) }
        return acl_set_fd(descriptor, list) == 0
    }

    /// Makes an empty file whose presence is all it says. It need not outlive a loss of power.
    func mark(_ name: String) throws {
        let file = Darwin.openat(descriptor, name, O_WRONLY | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o640)
        guard file >= 0 else { throw ScriptRunnerFileError.unavailable }
        _ = Darwin.close(file)
    }

    /// Succeeds when nothing of that name is left.
    func remove(_ name: String) throws {
        guard Darwin.unlinkat(descriptor, name, 0) == 0 || errno == ENOENT else {
            throw ScriptRunnerFileError.unavailable
        }
    }
}

/// Held by a pass for as long as it lasts, a running script included.
final class ScriptRunnerLock: Sendable {
    private let descriptor: Int32

    private init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    deinit {
        _ = Darwin.close(descriptor)
    }

    /// Nil when another process still holds the lock after the wait. A nil wait has no end.
    static func acquire(in directory: ScriptRunnerDirectory, waitingAtMost seconds: Double?) -> ScriptRunnerLock? {
        let descriptor = Darwin.openat(
            directory.descriptor, ScriptRunnerPaths.lockFileName,
            O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, S_IRUSR | S_IWUSR
        )
        guard descriptor >= 0 else { return nil }
        let lock = ScriptRunnerLock(descriptor: descriptor)
        let started = DispatchTime.now().uptimeNanoseconds
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else { return nil }
            let waited = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000_000
            if let seconds, waited >= seconds { return nil }
            usleep(100_000)
        }
        return lock
    }
}
