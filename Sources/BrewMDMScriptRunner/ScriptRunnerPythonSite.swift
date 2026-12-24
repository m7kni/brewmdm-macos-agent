import Darwin
import Foundation

/// Where Python finds packages and start-up files, some of which it runs before the script's first
/// line. Packages that an administrator installed for everyone stay usable. But a file here that
/// another account can change could run as root, so then no Python script starts.
enum ScriptRunnerPythonSite {
    /// For the version that this program is. Nil when that cannot be told.
    static func directories(program: String) -> [String]? {
        guard let path = resolved(program) else { return nil }
        let parts = path.unicodeScalars.split(separator: "/").map(String.init)
        guard let versions = parts.firstIndex(of: "Versions"), parts.indices.contains(versions + 1) else { return nil }
        let version = parts[versions + 1]
        let prefix = "/" + parts[...(versions + 1)].joined(separator: "/")
        return ["/Library/Python/\(version)/site-packages", "\(prefix)/lib/python\(version)/site-packages"]
    }

    /// True when only root can change the directory, anything in it, or the way to it. That also
    /// holds for one that does not exist while only root could make it.
    static func isClosed(_ directory: String, owner: uid_t) -> Bool {
        isClosed(directory, owner: owner, readsPathFiles: true)
    }

    private static func isClosed(_ directory: String, owner: uid_t, readsPathFiles: Bool) -> Bool {
        var existing = directory
        var status = stat()
        while lstat(existing, &status) != 0 {
            guard errno == ENOENT, existing.count > 1 else { return false }
            existing = (existing as NSString).deletingLastPathComponent
        }
        guard ScriptRunnerInterpreter.belongsToRoot(existing, kind: S_IFDIR, owner: owner) else { return false }
        guard existing.utf8.elementsEqual(directory.utf8) else { return true }

        guard let root = resolved(directory), let names = FileManager.default.enumerator(atPath: root) else {
            return false
        }
        for case let name as String in names {
            let path = root + "/" + name
            let isPathFile = readsPathFiles && !name.utf8.contains(0x2F) && name.hasSuffix(".pth")
            guard lstat(path, &status) == 0, status.st_uid == 0 || status.st_uid == owner else { return false }
            if (status.st_mode & S_IFMT) == S_IFLNK {
                guard !isPathFile, let target = resolved(path), target.utf8.starts(with: (root + "/").utf8) else { return false }
                continue
            }
            guard (status.st_mode & (S_IWGRP | S_IWOTH)) == 0 else { return false }
            if isPathFile, !addsOnlyClosedDirectories(path, in: root, owner: owner) { return false }
        }
        return true
    }

    /// Each line of a path file names one more directory of packages, or is code that root wrote.
    private static func addsOnlyClosedDirectories(_ file: String, in root: String, owner: uid_t) -> Bool {
        guard let data = FileManager.default.contents(atPath: file), let text = String(bytes: data, encoding: .utf8) else {
            return false
        }
        return text.components(separatedBy: .newlines).allSatisfy { line in
            let name = line.trimmingCharacters(in: .whitespaces)
            if name.isEmpty || line.hasPrefix("#") || line.hasPrefix("import ") || line.hasPrefix("import\t") { return true }
            // Python reads no path files in a directory that it adds this way.
            return isClosed(name.utf8.first == 0x2F ? name : root + "/" + name, owner: owner, readsPathFiles: false)
        }
    }

    private static func resolved(_ path: String) -> String? {
        guard let real = realpath(path, nil) else { return nil }
        defer { free(real) }
        return String(cString: real)
    }
}
