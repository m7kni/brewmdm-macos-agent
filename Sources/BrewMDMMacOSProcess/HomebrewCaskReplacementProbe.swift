import Darwin
import Foundation

/// An installed app that Homebrew would fail to replace as the current account.
package struct HomebrewCaskReplacementRefusal: Equatable, Sendable {
    /// The app bundle's file name. Its folder is left out: it can name a person.
    package let appName: String
    /// The directory that blocks the replacement, relative to the bundle. "." is the bundle itself.
    package let blockedItem: String
    package let ownerUID: uid_t
}

/// Finds the installed app bundles of a cask that Homebrew cannot replace.
///
/// Homebrew upgrades an app by emptying its bundle and filling the same directory again. It can
/// change the mode of what the account owns, but the agent runs it with `HOMEBREW_NO_SUDO`, so it can
/// never take ownership (`Cask::Artifact::Moved` and `Cask::Utils.gain_permissions`).
///
/// The probe only reads. It reports a refusal only for a directory that the kernel says this account
/// cannot change. A missing app, an unreadable receipt or an exhausted bound gives no refusal, so
/// Homebrew decides, as it did before the probe existed.
package struct HomebrewCaskReplacementProbe: Sendable {
    private static let maximumMetadataBytes = 1 * 1_024 * 1_024
    private static let maximumDepth = 64
    private static let maximumLoggedPathCharacters = 256
    private static let defaultAppDirectory = "/Applications"

    private let prefix: URL
    private let accountUID: uid_t
    private let maximumEntries: Int
    private let maximumDuration: TimeInterval

    package init(
        prefix: URL,
        accountUID: uid_t = geteuid(),
        maximumEntries: Int = 200_000,
        maximumDuration: TimeInterval = 10
    ) {
        self.prefix = prefix
        self.accountUID = accountUID
        self.maximumEntries = maximumEntries
        self.maximumDuration = maximumDuration
    }

    package func refusal(caskIdentity: String) -> HomebrewCaskReplacementRefusal? {
        guard let token = caskIdentity.split(separator: "/").last.map(String.init), token != ".", token != ".." else {
            return nil
        }
        let metadata = prefix.appendingPathComponent("Caskroom/\(token)/.metadata", isDirectory: true)
        guard case let .object(receipt) = Self.readJSON(metadata.appendingPathComponent("INSTALL_RECEIPT.json")),
              let artifacts = receipt["uninstall_artifacts"] as? [[String: Any]]
        else { return nil }
        let appDirectory: String?
        switch Self.readJSON(metadata.appendingPathComponent("config.json")) {
        case let .object(config): appDirectory = Self.appDirectory(from: config)
        case .missing: appDirectory = Self.defaultAppDirectory
        case .unreadable: appDirectory = nil
        }
        var budget = Budget(entries: maximumEntries, deadline: Date().addingTimeInterval(maximumDuration))
        for artifact in artifacts {
            guard let arguments = artifact["app"] as? [Any],
                  let path = Self.installedPath(arguments, appDirectory: appDirectory),
                  let blocked = blockedDirectory(inBundleAt: path, budget: &budget)
            else { continue }
            return HomebrewCaskReplacementRefusal(
                appName: (path as NSString).lastPathComponent,
                blockedItem: String(blocked.path.prefix(Self.maximumLoggedPathCharacters)),
                ownerUID: blocked.ownerUID
            )
        }
        return nil
    }

    // MARK: Receipt

    private enum Metadata {
        case object([String: Any])
        case missing
        case unreadable
    }

    private static func readJSON(_ url: URL) -> Metadata {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return errno == ENOENT ? .missing : .unreadable }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              let data = try? handle.read(upToCount: maximumMetadataBytes + 1), data.count <= maximumMetadataBytes,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return .unreadable }
        return .object(object)
    }

    /// Homebrew's own order: explicit, then environment, then default.
    private static func appDirectory(from config: [String: Any]) -> String? {
        for source in ["explicit", "env", "default"] {
            if let value = (config[source] as? [String: Any])?["appdir"] {
                return value as? String
            }
        }
        return defaultAppDirectory
    }

    /// Where `app "Source.app", target: "Name.app"` was installed. Nil when the receipt does not say.
    private static func installedPath(_ arguments: [Any], appDirectory: String?) -> String? {
        guard let source = arguments.first as? String, !source.isEmpty else { return nil }
        var target = (source as NSString).lastPathComponent
        if arguments.count > 1 {
            guard let explicit = (arguments[1] as? [String: Any])?["target"] as? String, !explicit.isEmpty else {
                return nil
            }
            target = explicit
        }
        if target.hasPrefix("/") { return target }
        // Homebrew expands "~" with the home it is given at launch.
        guard !target.hasPrefix("~"), let appDirectory, appDirectory.hasPrefix("/") else { return nil }
        return (appDirectory as NSString).appendingPathComponent(target)
    }

    // MARK: Bundle

    private struct Budget {
        var entries: Int
        let deadline: Date

        mutating func spend() -> Bool {
            entries -= 1
            return entries >= 0 && Date() <= deadline
        }
    }

    private struct Blocked {
        let path: String
        let ownerUID: uid_t
    }

    private func blockedDirectory(inBundleAt path: String, budget: inout Budget) -> Blocked? {
        let name = Array(path.utf8CString)
        var info = stat()
        guard fstatat(AT_FDCWD, name, &info, AT_SYMLINK_NOFOLLOW) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
            return nil
        }
        // Homebrew never changes the mode of the bundle directory before it empties it, so an owned
        // bundle has to be writable as well.
        if Self.isDenied(W_OK | X_OK, AT_FDCWD, name) {
            return Blocked(path: ".", ownerUID: info.st_uid)
        }
        return blockedDescendant(of: AT_FDCWD, name, path: "", depth: 0, budget: &budget)
    }

    /// Descends without following links. A directory that cannot be examined is passed over.
    private func blockedDescendant(
        of parent: Int32, _ name: [CChar], path: String, depth: Int, budget: inout Budget
    ) -> Blocked? {
        let descriptor = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        guard let stream = fdopendir(descriptor) else {
            _ = close(descriptor)
            return nil
        }
        defer { closedir(stream) }
        while let entry = readdir(stream) {
            let child = Self.name(of: entry)
            let childName = Self.text(child)
            guard childName != ".", childName != ".." else { continue }
            guard budget.spend() else { return nil }
            var info = stat()
            guard fstatat(descriptor, child, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  (info.st_mode & S_IFMT) == S_IFDIR
            else { continue }
            let childPath = path.isEmpty ? childName : path + "/" + childName
            // Homebrew makes an owned directory writable itself. It can still remove an empty
            // one of another owner, because that needs write access to the parent only.
            if info.st_uid != accountUID,
               Self.isDenied(R_OK | X_OK, descriptor, child)
               || (Self.isDenied(W_OK, descriptor, child) && Self.hasEntries(descriptor, child)) {
                return Blocked(path: childPath, ownerUID: info.st_uid)
            }
            if depth + 1 < Self.maximumDepth,
               let blocked = blockedDescendant(of: descriptor, child, path: childPath, depth: depth + 1, budget: &budget) {
                return blocked
            }
        }
        return nil
    }

    /// Only a permission answer counts. EPERM is a file flag or a privacy decision, not ownership.
    private static func isDenied(_ mode: Int32, _ parent: Int32, _ name: [CChar]) -> Bool {
        faccessat(parent, name, mode, AT_EACCESS) != 0 && errno == EACCES
    }

    private static func hasEntries(_ parent: Int32, _ name: [CChar]) -> Bool {
        let descriptor = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        guard let stream = fdopendir(descriptor) else {
            _ = close(descriptor)
            return false
        }
        defer { closedir(stream) }
        while let entry = readdir(stream) {
            let name = Self.text(Self.name(of: entry))
            if name != ".", name != ".." { return true }
        }
        return false
    }

    private static func text(_ name: [CChar]) -> String {
        String(bytes: name.dropLast().map(UInt8.init(bitPattern:)), encoding: .utf8) ?? "?"
    }

    /// The raw, NUL-terminated name, so that one that is not UTF-8 still opens.
    private static func name(of entry: UnsafeMutablePointer<dirent>) -> [CChar] {
        let capacity = MemoryLayout.size(ofValue: entry.pointee.d_name)
        return withUnsafePointer(to: &entry.pointee.d_name) {
            $0.withMemoryRebound(to: CChar.self, capacity: capacity) {
                Array(UnsafeBufferPointer(start: $0, count: strnlen($0, capacity - 1) + 1))
            }
        }
    }
}
