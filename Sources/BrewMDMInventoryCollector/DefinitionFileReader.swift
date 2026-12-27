import CryptoKit
import Darwin
import Foundation

/// The reviewed definition files this agent may read. A server scope cannot widen this list.
public enum DefinitionFileLocations {
    public static let root = "/Library/Application Support/AppAutoPatch/Installomator/"
    public static let paths: Set<String> = [
        "Installomator.sh",
        "LabelVersionHelper.zsh",
        "fragments/functions.sh",
        "fragments/labels/audacity3.sh",
        "fragments/labels/firefoxpkg.sh",
        "fragments/labels/googlechromepkg.sh",
        "fragments/labels/microsoftedge.sh",
        "fragments/labels/nextcloud.sh",
    ]
}

public struct ObservedDefinitionFile: Equatable, Sendable {
    public let path: String
    public let size: UInt64
    public let sha256: String

    public init(path: String, size: UInt64, sha256: String) {
        self.path = path
        self.size = size
        self.sha256 = sha256
    }
}

public protocol DefinitionFileReading: Sendable {
    /// The regular files present at `paths`, in the order asked. A location with no regular file
    /// within the size bound is left out. Returns nil when the reading failed, because a shorter
    /// list would then say that files are missing.
    func read(paths: [String], maximumBytes: UInt64) -> [ObservedDefinitionFile]?
}

/// Reads size and SHA-256 digest below one fixed directory, never through a link.
public struct DarwinDefinitionFileReader: DefinitionFileReading {
    private let rootDirectory: String

    public init() {
        rootDirectory = DefinitionFileLocations.root
    }

    package init(rootDirectory: String) {
        self.rootDirectory = rootDirectory
    }

    public func read(paths: [String], maximumBytes: UInt64) -> [ObservedDefinitionFile]? {
        let root = open(rootDirectory, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard root >= 0 else { return Self.holdsNoFile(errno) ? [] : nil }
        defer { close(root) }
        var files: [ObservedDefinitionFile] = []
        for path in paths {
            switch Self.observe(path, below: root, maximumBytes: maximumBytes) {
            case .file(let file): files.append(file)
            case .noFile: continue
            case .failed: return nil
            }
        }
        return files
    }

    private enum Observation {
        case file(ObservedDefinitionFile)
        case noFile
        case failed
    }

    /// Absent, below something that is not a directory, a link, or a socket.
    private static func holdsNoFile(_ code: Int32) -> Bool {
        code == ENOENT || code == ENOTDIR || code == ELOOP || code == EOPNOTSUPP
    }

    private static func observe(_ path: String, below root: Int32, maximumBytes: UInt64) -> Observation {
        let descriptor = openat(root, path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH)
        guard descriptor >= 0 else { return holdsNoFile(errno) ? .noFile : .failed }
        defer { close(descriptor) }
        var before = stat()
        guard fstat(descriptor, &before) == 0 else { return .failed }
        guard before.st_mode & S_IFMT == S_IFREG, before.st_size >= 0, UInt64(before.st_size) <= maximumBytes
        else { return .noFile }

        var hasher = SHA256()
        var total: UInt64 = 0
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                return .failed
            }
            total += UInt64(count)
            guard total <= UInt64(before.st_size) else { return .failed }
            buffer.withUnsafeBytes { hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[..<count])) }
        }

        // The digest counts only if the same, unchanged file is still at the location.
        var after = stat()
        guard total == UInt64(before.st_size),
              fstatat(root, path, &after, AT_SYMLINK_NOFOLLOW) == 0,
              after.st_dev == before.st_dev, after.st_ino == before.st_ino, after.st_size == before.st_size,
              after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec,
              after.st_ctimespec.tv_sec == before.st_ctimespec.tv_sec,
              after.st_ctimespec.tv_nsec == before.st_ctimespec.tv_nsec
        else { return .failed }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return .file(ObservedDefinitionFile(path: path, size: total, sha256: digest))
    }
}
