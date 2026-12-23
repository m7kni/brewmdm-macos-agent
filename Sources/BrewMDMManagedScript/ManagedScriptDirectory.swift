import Darwin
import Foundation

/// Removal relative to a directory descriptor. No path is resolved, no symbolic
/// link is followed and no other volume is entered, so nothing outside the
/// directory is reached.
package enum ManagedScriptDirectory {
    /// Each level holds a descriptor. A local guard, not a protocol bound.
    private static let maximumDepth = 64

    package static func entries(of directory: Int32) -> [String]? {
        // A descriptor of its own, so reading does not move a shared offset.
        let reading = openat(directory, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard reading >= 0, let stream = fdopendir(reading) else {
            if reading >= 0 { _ = close(reading) }
            return nil
        }
        defer { _ = closedir(stream) }
        var names: [String] = []
        while let entry = readdir(stream) {
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN)) { String(cString: $0) }
            }
            if name != ".", name != ".." { names.append(name) }
        }
        return names
    }

    /// True when nothing of that name remains.
    ///
    /// A script can leave a directory its own account cannot read, so permissions are repaired
    /// by default. Root can read every directory and must change nothing it finds.
    package static func remove(
        _ name: String, from parent: Int32, repairsPermissions: Bool = true, depth: Int = 0
    ) -> Bool {
        var status = stat()
        guard fstatat(parent, name, &status, AT_SYMLINK_NOFOLLOW) == 0 else { return errno == ENOENT }
        guard (status.st_mode & S_IFMT) == S_IFDIR else { return unlinkat(parent, name, 0) == 0 }
        guard depth < maximumDepth else { return false }
        if repairsPermissions { _ = fchmodat(parent, name, S_IRWXU, AT_SYMLINK_NOFOLLOW) }
        let directory = openat(parent, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directory >= 0 else { return false }
        defer { _ = close(directory) }
        // An account can mount a volume on a directory it owns. What is on it is not the script's.
        var above = stat()
        var opened = stat()
        guard fstat(parent, &above) == 0, fstat(directory, &opened) == 0, above.st_dev == opened.st_dev else {
            return false
        }
        guard let children = entries(of: directory) else { return false }
        var emptied = true
        for child in children where !remove(
            child, from: directory, repairsPermissions: repairsPermissions, depth: depth + 1
        ) { emptied = false }
        return emptied && unlinkat(parent, name, AT_REMOVEDIR) == 0
    }
}
