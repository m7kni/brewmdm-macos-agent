import Darwin
import Foundation

/// Fixed P-I topology observation only. No execution, inventory, or enrollment authority.
/// The descriptor overload relocates the filesystem root for component fixtures; paths are fixed.
struct HomebrewPrefixTopologyProbe {
    enum State: Equatable { case present, absent, undetermined }

    struct Observation: Equatable {
        var optHomebrew: State
        var usrLocal: State
    }

    static func collect() -> Observation {
        let root = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard root >= 0 else {
            return Observation(optHomebrew: .undetermined, usrLocal: .undetermined)
        }
        defer { close(root) }
        return collect(rootDescriptor: root)
    }

    static func collect(rootDescriptor: Int32) -> Observation {
        collect(rootDescriptor: rootDescriptor, beforeRecheck: {})
    }

    static func collect(
        rootDescriptor: Int32,
        beforeRecheck: () throws -> Void
    ) rethrows -> Observation {
        let native = Inspection(root: rootDescriptor)
        let intel = Inspection(root: rootDescriptor)
        var result = Observation(
            optHomebrew: native.observeNative(),
            usrLocal: intel.observeIntel()
        )
        try beforeRecheck()
        if !native.recheck() { result.optHomebrew = .undetermined }
        if !intel.recheck() { result.usrLocal = .undetermined }
        if result.optHomebrew == .present, result.usrLocal == .present,
           let left = native.executable, let right = intel.executable,
           left.device == right.device, left.inode == right.inode {
            result.optHomebrew = .undetermined
            result.usrLocal = .undetermined
        }
        return result
    }

    private struct Identity: Equatable {
        let device: dev_t
        let inode: ino_t
        let mode: mode_t
        let links: nlink_t
        let size: off_t
        let changedSeconds: Int
        let changedNanoseconds: Int

        init(_ value: stat) {
            device = value.st_dev
            inode = value.st_ino
            mode = value.st_mode
            links = value.st_nlink
            size = value.st_size
            changedSeconds = value.st_ctimespec.tv_sec
            changedNanoseconds = value.st_ctimespec.tv_nsec
        }
    }

    private enum Failure: Error { case missing, absent, undetermined }

    private struct PathCheck {
        let parent: Int32
        let name: String
        let identity: Identity?
    }

    /// Holds every opened directory/file until the pair's final recheck, preventing inode reuse.
    private final class Inspection {
        let root: Int32
        var descriptors: [Int32] = []
        var checks: [PathCheck] = []
        var executable: Identity?

        init(root: Int32) { self.root = root }
        deinit { for descriptor in descriptors { close(descriptor) } }

        func observeNative() -> State {
            observe {
                let prefix = try directory(try directory(root, "opt"), "homebrew")
                try brew(try directory(prefix, "bin"))
                _ = try directory(try directory(prefix, "Library"), "Homebrew")
            }
        }

        func observeIntel() -> State {
            observe {
                let prefix = try directory(try directory(root, "usr"), "local")
                let bin = try directory(prefix, "bin")
                let entry = try status(bin, "brew")
                guard entry.st_mode & S_IFMT == S_IFLNK else { throw Failure.absent }
                var bytes = [CChar](repeating: 0, count: 256)
                let count = readlinkat(bin, "brew", &bytes, bytes.count)
                guard count > 0, count < bytes.count else { throw Failure.undetermined }
                guard let target = String(bytes: bytes.prefix(count).map { UInt8(bitPattern: $0) }, encoding: .utf8),
                      target == "../Homebrew/bin/brew" || target == "/usr/local/Homebrew/bin/brew" else {
                    throw Failure.undetermined
                }
                // Never follow the entry link, even for the approved absolute spelling.
                // An approved but dangling entry is ambiguous, not a conclusive absence.
                let homebrew: Int32
                do {
                    homebrew = try directory(prefix, "Homebrew")
                    try brew(try directory(homebrew, "bin"))
                } catch Failure.missing { throw Failure.undetermined }
                _ = try directory(try directory(homebrew, "Library"), "Homebrew")
            }
        }

        func observe(_ operation: () throws -> Void) -> State {
            do {
                try operation()
                return .present
            } catch Failure.missing {
                return .absent
            } catch Failure.absent {
                return .absent
            } catch {
                return .undetermined
            }
        }

        func status(_ parent: Int32, _ name: String) throws -> stat {
            var value = stat()
            guard fstatat(parent, name, &value, AT_SYMLINK_NOFOLLOW) == 0 else {
                let missing = errno == ENOENT
                if missing { checks.append(PathCheck(parent: parent, name: name, identity: nil)) }
                throw missing ? Failure.missing : Failure.undetermined
            }
            checks.append(PathCheck(parent: parent, name: name, identity: Identity(value)))
            return value
        }

        func directory(_ parent: Int32, _ name: String) throws -> Int32 {
            let value = try status(parent, name)
            try requireType(value, S_IFDIR)
            let descriptor = openat(parent, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH)
            try retain(descriptor, matching: value)
            return descriptor
        }

        func brew(_ parent: Int32) throws {
            let value = try status(parent, "brew")
            try requireType(value, S_IFREG)
            // O_EVTONLY inspects identity without requiring read access or opening a device.
            let descriptor = openat(parent, "brew", O_EVTONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH)
            try retain(descriptor, matching: value)
            guard value.st_mode & 0o111 != 0 else { throw Failure.absent }
            guard faccessat(parent, "brew", X_OK, AT_EACCESS | AT_SYMLINK_NOFOLLOW) == 0 else {
                throw Failure.undetermined
            }
            // A partly installed prefix can retain the executable bit on an empty file.
            guard value.st_size > 0 else { throw Failure.undetermined }
            executable = Identity(value)
        }

        func requireType(_ value: stat, _ type: mode_t) throws {
            if value.st_mode & S_IFMT == S_IFLNK { throw Failure.undetermined }
            guard value.st_mode & S_IFMT == type else { throw Failure.absent }
        }

        func retain(_ descriptor: Int32, matching expected: stat) throws {
            guard descriptor >= 0 else { throw Failure.undetermined }
            descriptors.append(descriptor)
            var actual = stat()
            guard fstat(descriptor, &actual) == 0, Identity(actual) == Identity(expected) else {
                throw Failure.undetermined
            }
        }

        func recheck() -> Bool {
            for check in checks {
                var actual = stat()
                let result = fstatat(check.parent, check.name, &actual, AT_SYMLINK_NOFOLLOW)
                if let expected = check.identity {
                    guard result == 0, Identity(actual) == expected else { return false }
                } else {
                    guard result != 0, errno == ENOENT else { return false }
                }
            }
            return true
        }
    }
}
