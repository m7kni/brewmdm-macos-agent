import BrewMDMProtocol
import Darwin
import Foundation

/// How Homebrew's trust store names a tap. This follows `Tap.normalize_remote`
/// and `Tap.remote_to_reference` in Homebrew 7.0: a GitHub `homebrew-` remote
/// becomes `user/repo`, any other remote is stored as its normalised URL.
enum HomebrewTapReference {
    private static let suffixInsensitiveHosts: Set<String> = ["codeberg.org", "github.com", "gitlab.com"]
    private static let githubPrefix = #"^(?:[a-z][a-z0-9+.-]*://(?:[^@/]+@)?github\.com/|(?:[^@/]+@)?github\.com:)"#
    private static let githubTap = "https://github.com/"

    static func normalise(_ remote: String) -> String {
        var value = remote.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let prefix = value.range(of: githubPrefix, options: .regularExpression) {
            value.replaceSubrange(prefix, with: githubTap)
        }
        guard suffixInsensitiveHosts.contains(host(of: value)) else { return value }
        while value.utf8.last == 0x2F { value.removeLast() }
        if value.hasSuffix(".git") { value.removeLast(4) }
        return value
    }

    static func reference(forRemote remote: String) -> String {
        let normalised = normalise(remote)
        guard normalised.utf8.starts(with: githubTap.utf8) else { return normalised }
        let parts = normalised.unicodeScalars.dropFirst(githubTap.unicodeScalars.count)
            .split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, !parts[0].isEmpty, parts[1].hasPrefix("homebrew-") else { return normalised }
        return "\(parts[0])/\(parts[1].dropFirst("homebrew-".count))"
    }

    static func isRemote(_ reference: String) -> Bool { reference.contains("://") }

    private static func host(of remote: String) -> String {
        var rest = remote[...]
        if let scheme = remote.range(of: "^[a-z][a-z0-9+.-]*://", options: .regularExpression) {
            rest = remote[scheme.upperBound...]
        }
        if let at = rest.firstIndex(of: "@"), at != rest.startIndex, !rest[..<at].utf8.contains(0x2F) {
            rest = rest[rest.index(after: at)...]
        }
        return String(rest.unicodeScalars.prefix { $0 != "/" && $0 != ":" })
    }
}

/// The remote of a tap as it is installed now.
enum HomebrewInstalledTapRemote: Equatable, Sendable {
    case notInstalled
    case remote(String)
    /// Installed, with no remote or one this reader cannot establish.
    case unknown
}

/// Reads the `origin` remote from an installed tap's own Git configuration. It
/// starts no process. Anything it does not fully understand is `unknown`, and
/// an unknown remote is never trusted.
struct HomebrewInstalledTapRemoteReader: Sendable {
    private static let maximumBytes = 64 * 1024
    var tapsDirectory = "/opt/homebrew/Library/Taps"

    func remote(ofTap identity: String) -> HomebrewInstalledTapRemote {
        guard HomebrewProcessSpecification.isCanonicalTapName(identity) else { return .unknown }
        let parts = identity.unicodeScalars.split(separator: "/").map(String.init)
        let tap = "\(tapsDirectory)/\(parts[0])/homebrew-\(parts[1])"
        var status = stat()
        guard lstat(tap, &status) == 0 else { return errno == ENOENT ? .notInstalled : .unknown }
        guard let bytes = Self.read(tap + "/.git/config"), let text = String(data: bytes, encoding: .utf8),
              let remote = Self.origin(in: text)
        else { return .unknown }
        return .remote(remote)
    }

    static func origin(in configuration: String) -> String? {
        var inOrigin = false
        var found: String?
        for line in configuration.components(separatedBy: .newlines) {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.isEmpty || text.hasPrefix("#") || text.hasPrefix(";") { continue }
            // A continued line can hide a second value.
            if text.hasSuffix("\\") { return nil }
            if text.hasPrefix("[") {
                guard text.hasSuffix("]"), text.firstIndex(of: "]") == text.index(before: text.endIndex) else { return nil }
                let section = text.dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
                let name = section.lowercased()
                // An include, a URL rewrite or the old dotted form of this
                // section can change the effective remote.
                if name.hasPrefix("include") || name.hasPrefix("url") || name.hasPrefix("remote.") { return nil }
                inOrigin = name.hasPrefix("remote") && section.dropFirst("remote".count)
                    .trimmingCharacters(in: .whitespaces) == "\"origin\""
                continue
            }
            guard inOrigin, let equals = text.firstIndex(of: "=") else { continue }
            guard text[..<equals].trimmingCharacters(in: .whitespaces).lowercased() == "url" else { continue }
            let value = text[text.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            guard found == nil, !value.isEmpty,
                  !value.contains(where: { "\"\\#; \t".contains($0) })
            else { return nil }
            found = value
        }
        return found
    }

    private static func read(_ path: String) -> Data? {
        let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { _ = close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG,
              status.st_size <= maximumBytes
        else { return nil }
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: 8 * 1024)
        while true {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            guard count >= 0, bytes.count + count <= maximumBytes else { return nil }
            if count == 0 { return bytes }
            bytes.append(buffer, count: count)
        }
    }
}

/// Decides which signed taps may be trusted on this Mac now.
package struct ManagedTapEligibility: Sendable {
    var installedRemote: @Sendable (String) -> HomebrewInstalledTapRemote

    package init() {
        installedRemote = { HomebrewInstalledTapRemoteReader().remote(ofTap: $0) }
    }

    init(installedRemote: @escaping @Sendable (String) -> HomebrewInstalledTapRemote) {
        self.installedRemote = installedRemote
    }

    /// The trust store reference for a signed tap, or nil to withhold trust.
    func reference(for entry: TapTrustEntryV1) -> String? {
        let reference = HomebrewTapReference.reference(forRemote: entry.remote)
        // A `user/repo` reference trusts that tap, so it must be the signed one.
        guard HomebrewTapReference.isRemote(reference) || reference == entry.identity else { return nil }
        switch installedRemote(entry.identity) {
        // Homebrew matches the reference to the remote, so trust given before
        // the tap is added cannot pass to a different remote later.
        case .notInstalled: return reference
        case .unknown: return nil
        case .remote(let installed):
            return HomebrewTapReference.normalise(installed) == HomebrewTapReference.normalise(entry.remote)
                ? reference : nil
        }
    }

    /// Homebrew always trusts its own taps and never stores them.
    static func isOfficial(_ reference: String) -> Bool { reference.hasPrefix("homebrew/") }
}
