import Darwin
import Foundation

/// Establishes a mirror boundary on disk for one brew child: a private
/// directory per retained assignment holding the mirror-scoped Homebrew cache
/// and the curl configuration Homebrew loads through HOMEBREW_CURLRC
/// (owner decision P6). Every failure throws, and the caller refuses to spawn.
struct HomebrewMirrorBoundaryDirectory {
    /// The directory under the service-account home that holds every scope.
    static let defaultName = "homebrew-mirror"

    let rootPath: String

    func establish(_ boundary: HomebrewMirrorNetworkBoundary) throws -> [String: String] {
        try Self.ensurePrivateDirectory(rootPath)
        let scopePath = rootPath + "/" + boundary.scope
        try Self.ensurePrivateDirectory(scopePath)
        guard let configuration = boundary.curlConfiguration(scopeDirectory: scopePath) else {
            throw MacOSHomebrewProcessError.launchFailed
        }
        // The denied proxy socket must not exist: anything listening there
        // would be an egress route out of the boundary.
        var status = stat()
        guard lstat(boundary.deniedEgressSocketPath(scopeDirectory: scopePath), &status) != 0,
              errno == ENOENT
        else { throw MacOSHomebrewProcessError.launchFailed }
        try Self.replace(
            configuration,
            directory: scopePath,
            name: HomebrewMirrorNetworkBoundary.curlConfigurationFileName
        )
        return boundary.environment(scopeDirectory: scopePath)
    }

    /// A real directory (not a link) owned by this account and closed to
    /// group and other, created when absent.
    private static func ensurePrivateDirectory(_ path: String) throws {
        if mkdir(path, S_IRWXU) != 0, errno != EEXIST {
            throw MacOSHomebrewProcessError.launchFailed
        }
        var status = stat()
        guard lstat(path, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFDIR,
              status.st_uid == geteuid(),
              (status.st_mode & (S_IRWXG | S_IRWXO)) == 0
        else { throw MacOSHomebrewProcessError.launchFailed }
    }

    /// Replaces the file atomically, so brew reads either the previous
    /// complete configuration or this one. The temporary name is unique to
    /// this write: the daemon and the containment executor may establish the
    /// same scope at once, and each must publish its own complete file.
    private static func replace(_ bytes: Data, directory: String, name: String) throws {
        let directoryFD = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directoryFD >= 0 else { throw MacOSHomebrewProcessError.launchFailed }
        defer { _ = close(directoryFD) }
        let temporaryName = "." + name + "." + UUID().uuidString.lowercased() + ".tmp"
        let fileFD = openat(
            directoryFD, temporaryName,
            O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,
            S_IRUSR | S_IWUSR
        )
        guard fileFD >= 0 else { throw MacOSHomebrewProcessError.launchFailed }
        var published = false
        defer {
            _ = close(fileFD)
            if !published { _ = unlinkat(directoryFD, temporaryName, 0) }
        }
        try bytes.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(fileFD, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                guard written > 0 else { throw MacOSHomebrewProcessError.launchFailed }
                offset += written
            }
        }
        guard fsync(fileFD) == 0,
              renameat(directoryFD, temporaryName, directoryFD, name) == 0
        else { throw MacOSHomebrewProcessError.launchFailed }
        published = true
    }
}
