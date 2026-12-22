import Darwin
import Foundation

package enum DarwinAtomicStateFileError: Error, Equatable, Sendable {
    case unreadable
    case persistenceFailure
}

/// One small owner-only file, replaced as a whole: a reader sees the previous
/// complete bytes or the new ones. Use it for state a crash must not tear. It
/// does not serialise writers, so each file needs one writer at a time. The
/// caller names the temporary file in full, because the uninstall check reads
/// the name of every file from the source.
package struct DarwinAtomicStateFile: Sendable {
    private let directory: String
    private let name: String
    private let temporaryName: String
    private let maximumBytes: Int

    package init(directory: String, name: String, temporaryName: String, maximumBytes: Int) {
        self.directory = directory
        self.name = name
        self.temporaryName = temporaryName
        self.maximumBytes = maximumBytes
    }

    package func read() throws -> Data? {
        try Self.read(directory: directory, name: name, maximumBytes: maximumBytes)
    }

    /// Nil only when the file or its directory does not exist. Anything present
    /// but not a plain file of this account within the limit throws.
    package static func read(directory: String, name: String, maximumBytes: Int) throws -> Data? {
        let directoryFD = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directoryFD >= 0 else {
            if errno == ENOENT { return nil }
            throw DarwinAtomicStateFileError.unreadable
        }
        defer { _ = close(directoryFD) }
        let fileFD = openat(directoryFD, name, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW | O_RESOLVE_BENEATH)
        guard fileFD >= 0 else {
            if errno == ENOENT { return nil }
            throw DarwinAtomicStateFileError.unreadable
        }
        defer { _ = close(fileFD) }
        var status = stat()
        guard fstat(fileFD, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG,
              status.st_uid == geteuid(), (status.st_mode & (S_IWGRP | S_IWOTH)) == 0,
              status.st_size <= maximumBytes
        else { throw DarwinAtomicStateFileError.unreadable }
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = Darwin.read(fileFD, &buffer, buffer.count)
            guard count >= 0, bytes.count + count <= maximumBytes else {
                throw DarwinAtomicStateFileError.unreadable
            }
            if count == 0 { return bytes }
            bytes.append(buffer, count: count)
        }
    }

    package func replace(_ bytes: Data) throws {
        guard bytes.count <= maximumBytes else { throw DarwinAtomicStateFileError.persistenceFailure }
        let directoryFD = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directoryFD >= 0 else { throw DarwinAtomicStateFileError.persistenceFailure }
        defer { _ = close(directoryFD) }
        _ = unlinkat(directoryFD, temporaryName, 0)
        let fileFD = openat(
            directoryFD, temporaryName,
            O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW | O_RESOLVE_BENEATH,
            S_IRUSR | S_IWUSR
        )
        guard fileFD >= 0 else { throw DarwinAtomicStateFileError.persistenceFailure }
        var published = false
        defer {
            _ = close(fileFD)
            if !published { _ = unlinkat(directoryFD, temporaryName, 0) }
        }
        guard fchmod(fileFD, S_IRUSR | S_IWUSR) == 0 else { throw DarwinAtomicStateFileError.persistenceFailure }
        try bytes.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(fileFD, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                guard written > 0 else { throw DarwinAtomicStateFileError.persistenceFailure }
                offset += written
            }
        }
        guard fsync(fileFD) == 0, renameat(directoryFD, temporaryName, directoryFD, name) == 0 else {
            throw DarwinAtomicStateFileError.persistenceFailure
        }
        published = true
        _ = fsync(directoryFD)
    }

    package func remove() throws {
        let directoryFD = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directoryFD >= 0 else {
            if errno == ENOENT { return }
            throw DarwinAtomicStateFileError.persistenceFailure
        }
        defer { _ = close(directoryFD) }
        guard unlinkat(directoryFD, name, 0) == 0 || errno == ENOENT else {
            throw DarwinAtomicStateFileError.persistenceFailure
        }
        _ = fsync(directoryFD)
    }
}
