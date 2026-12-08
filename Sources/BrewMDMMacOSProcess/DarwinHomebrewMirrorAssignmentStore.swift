import BrewMDMProtocol
import Darwin
import Foundation
import Synchronization

/// Durable mirror assignment state in the service-account home. The
/// replacement is fully synced before rename, so a crash leaves either the
/// prior complete state or the successor (the pattern of
/// DarwinHomebrewConfigurationStore).
package final class DarwinHomebrewMirrorAssignmentStore: HomebrewMirrorAssignmentPersisting, Sendable {
    private static let recordName = "homebrew-mirror-assignment.v1.json"
    private static let temporaryName = ".homebrew-mirror-assignment.v1.json.tmp"
    // The record holds one assignment body and three report bodies, each
    // base64-encoded inside JSON; this local file cap derives from the
    // protocol bounds and is not itself a protocol bound.
    private static let maximumRecordBytes = Int(
        HomebrewMirrorAssignmentLimitsV1.assignmentIngressBytes + 3 * HomebrewMirrorAssignmentLimitsV1.reportIngressBytes
    ) * 2
    private let directory: String
    private let lock = Mutex(())

    package init(directory: String = "/private/var/db/brewmdm") {
        self.directory = directory
    }

    package func load() throws -> HomebrewMirrorAssignmentRecord? {
        try lock.withLock { _ in
            guard let bytes = try readBytes() else { return nil }
            do {
                return try JSONDecoder().decode(HomebrewMirrorAssignmentRecord.self, from: bytes)
            } catch {
                throw DarwinHomebrewMirrorAssignmentStoreError.unreadable
            }
        }
    }

    package func save(_ record: HomebrewMirrorAssignmentRecord) throws {
        try lock.withLock { _ in
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let bytes = try encoder.encode(record)
            guard bytes.count <= Self.maximumRecordBytes else {
                throw DarwinHomebrewMirrorAssignmentStoreError.persistenceFailure
            }
            try persist(bytes)
        }
    }

    private func persist(_ bytes: Data) throws {
        let directoryFD = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directoryFD >= 0 else { throw DarwinHomebrewMirrorAssignmentStoreError.persistenceFailure }
        defer { _ = close(directoryFD) }
        _ = unlinkat(directoryFD, Self.temporaryName, 0)
        let fileFD = openat(
            directoryFD, Self.temporaryName,
            O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW | O_RESOLVE_BENEATH,
            S_IRUSR | S_IWUSR
        )
        guard fileFD >= 0 else { throw DarwinHomebrewMirrorAssignmentStoreError.persistenceFailure }
        var published = false
        defer {
            _ = close(fileFD)
            if !published { _ = unlinkat(directoryFD, Self.temporaryName, 0) }
        }
        guard fchmod(fileFD, S_IRUSR | S_IWUSR) == 0 else {
            throw DarwinHomebrewMirrorAssignmentStoreError.persistenceFailure
        }
        try bytes.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(fileFD, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                guard written > 0 else { throw DarwinHomebrewMirrorAssignmentStoreError.persistenceFailure }
                offset += written
            }
        }
        guard fsync(fileFD) == 0,
              renameat(directoryFD, Self.temporaryName, directoryFD, Self.recordName) == 0
        else { throw DarwinHomebrewMirrorAssignmentStoreError.persistenceFailure }
        published = true
        _ = fsync(directoryFD)
    }

    /// Nil only when no record exists. Anything present but unreadable
    /// throws, which mirror admission treats as fail-closed.
    private func readBytes() throws -> Data? {
        let directoryFD = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directoryFD >= 0 else { throw DarwinHomebrewMirrorAssignmentStoreError.unreadable }
        defer { _ = close(directoryFD) }
        let fileFD = openat(
            directoryFD, Self.recordName,
            O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW | O_RESOLVE_BENEATH
        )
        if fileFD < 0 {
            if errno == ENOENT { return nil }
            throw DarwinHomebrewMirrorAssignmentStoreError.unreadable
        }
        defer { _ = close(fileFD) }
        var status = stat()
        guard fstat(fileFD, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG,
              status.st_size > 0, status.st_size <= Self.maximumRecordBytes
        else { throw DarwinHomebrewMirrorAssignmentStoreError.unreadable }
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = Darwin.read(fileFD, &buffer, buffer.count)
            guard count >= 0 else { throw DarwinHomebrewMirrorAssignmentStoreError.unreadable }
            if count == 0 { break }
            guard bytes.count <= Self.maximumRecordBytes - count else {
                throw DarwinHomebrewMirrorAssignmentStoreError.unreadable
            }
            bytes.append(buffer, count: count)
        }
        return bytes
    }
}

package enum DarwinHomebrewMirrorAssignmentStoreError: Error, Equatable, Sendable {
    case unreadable
    case persistenceFailure
}
