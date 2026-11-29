#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

// The brew.env files Homebrew loads after the agent's environment. bin/brew
// (Homebrew 7.0.17, export_homebrew_env_file) reads /etc/homebrew/brew.env,
// then ${HOMEBREW_PREFIX}/etc/homebrew/brew.env, then
// ${HOMEBREW_USER_CONFIG_HOME}/brew.env, and `export`s every line that starts
// with HOMEBREW_ (also SUDO_ASKPASS=, and the all/no/ftp/http/https _proxy=
// names). The exports happen after the agent set the child's environment, so a
// HOMEBREW_ line in one of them replaces what the mirror boundary set
// (HOMEBREW_CURLRC included) or a protected baseline value
// (HOMEBREW_NO_AUTO_UPDATE= with an empty value re-enables Git auto-update).
// Only the variables bin/brew itself exports (HOMEBREW_PREFIX, ...) are
// protected from the files, which is no help here. Under a mirror boundary
// the agent therefore reads those files before it launches brew and refuses
// to launch unless every HOMEBREW_ line in them is harmless.
//
// The user file is ${XDG_CONFIG_HOME}/homebrew/brew.env when the child's
// XDG_CONFIG_HOME is non-empty (the package runs: the isolated execution
// home), else ${HOMEBREW_XDG_CONFIG_HOME}/homebrew/brew.env, else
// ${HOME}/.homebrew/brew.env (the read-only runs: the service-account home).
// The prefix is /opt/homebrew, the only prefix the agent runs.
package enum HomebrewMirrorBrewEnvironment {
    package static let systemFilePath = "/etc/homebrew/brew.env"
    package static let prefixFilePath = "/opt/homebrew/etc/homebrew/brew.env"
    /// A real brew.env is a few lines; anything larger is refused unread.
    package static let maximumFileBytes = 65_536

    package enum Refusal: Equatable, Sendable {
        /// The file exists but cannot be read safely as a bounded regular file.
        case unreadable
        case oversized
        /// A HOMEBREW_ line that is not NAME=value with a permitted name, or
        /// that names a variable the agent sets.
        case unpermittedLine
    }

    /// The files Homebrew would load for this child environment, in load
    /// order. Nil when the user file cannot be located (no home to read).
    package static func filePaths(
        childEnvironment environment: [String: String],
        systemPaths: [String] = [systemFilePath, prefixFilePath]
    ) -> [String]? {
        let userConfigHome: String
        if let xdg = environment["XDG_CONFIG_HOME"], !xdg.isEmpty {
            userConfigHome = xdg + "/homebrew"
        } else if let xdg = environment["HOMEBREW_XDG_CONFIG_HOME"], !xdg.isEmpty {
            userConfigHome = xdg + "/homebrew"
        } else if let home = environment["HOME"], !home.isEmpty {
            userConfigHome = home + "/.homebrew"
        } else {
            return nil
        }
        return systemPaths + [userConfigHome + "/brew.env"]
    }

    /// Every HOMEBREW_ name the agent sets for a brew child: its environment
    /// and the boundary overlay.
    package static func agentNames(childEnvironment environment: [String: String]) -> Set<String> {
        Set(environment.keys).union([
            HomebrewMirrorNetworkBoundary.apiDomainName,
            HomebrewMirrorNetworkBoundary.artifactDomainName,
            HomebrewMirrorNetworkBoundary.artifactDomainNoFallbackName,
            HomebrewMirrorNetworkBoundary.cacheName,
            HomebrewMirrorNetworkBoundary.curlConfigurationName,
        ])
    }

    /// Nil when every file Homebrew would load for this child environment is
    /// absent or harmless.
    package static func refusal(
        childEnvironment environment: [String: String],
        systemPaths: [String] = [systemFilePath, prefixFilePath]
    ) -> Refusal? {
        guard let paths = filePaths(childEnvironment: environment, systemPaths: systemPaths) else {
            return .unreadable
        }
        let names = agentNames(childEnvironment: environment)
        for path in paths {
            if let refusal = refusal(filePath: path, agentNames: names) { return refusal }
        }
        return nil
    }

    /// Nil when the file is absent or harmless. Symbolic links are followed,
    /// as bash's `done < file` does. A file that is not a regular file (a
    /// FIFO would block the agent) or that cannot be opened and read in full
    /// within the size limit is refused; an absent file (or a dangling link)
    /// is not.
    package static func refusal(filePath path: String, agentNames: Set<String>) -> Refusal? {
        var status = stat()
        if stat(path, &status) != 0 {
            return errno == ENOENT || errno == ENOTDIR ? nil : .unreadable
        }
        guard (status.st_mode & S_IFMT) == S_IFREG else { return .unreadable }
        let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return .unreadable }
        defer { _ = close(descriptor) }
        var opened = stat()
        guard fstat(descriptor, &opened) == 0, (opened.st_mode & S_IFMT) == S_IFREG else { return .unreadable }
        guard opened.st_size <= off_t(maximumFileBytes) else { return .oversized }
        var contents = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = read(descriptor, &buffer, buffer.count)
            if count < 0 { return .unreadable }
            if count == 0 { break }
            contents.append(contentsOf: buffer[0..<count])
            // The file grew after fstat: still bounded.
            if contents.count > maximumFileBytes { return .oversized }
        }
        return refusal(contents: contents, agentNames: agentNames)
    }

    /// Nil when no line bin/brew would export names Homebrew configuration
    /// the boundary cannot hold: every HOMEBREW_ line is exactly NAME=value
    /// with a permitted managed-setting name the agent does not set.
    ///
    /// bash `read -r line` strips leading and trailing blanks and tabs, and
    /// the loop matches ^HOMEBREW_ on what is left. Homebrew skips a last line
    /// with no newline; this refuses on it all the same. A name is compared
    /// without regard to case so a near miss is refused rather than ignored.
    /// A NUL byte cannot be told apart from a bash read that drops it, so a
    /// file holding one is refused.
    package static func refusal(contents: Data, agentNames: Set<String>) -> Refusal? {
        if contents.count > maximumFileBytes { return .oversized }
        if contents.contains(0) { return .unpermittedLine }
        // Split on the byte, never on a Character: a CRLF is one Character,
        // and a split on "\n" would then miss every line of such a file.
        let prefix = Array("HOMEBREW_".utf8)
        for rawLine in contents.split(separator: 0x0A, omittingEmptySubsequences: false) {
            let line = rawLine.drop { $0 == 0x20 || $0 == 0x09 }
            guard line.count >= prefix.count,
                  zip(line, prefix).allSatisfy({ ($0 >= 0x61 && $0 <= 0x7A ? $0 - 0x20 : $0) == $1 })
            else { continue }
            guard let equals = line.firstIndex(of: 0x3D) else { return .unpermittedLine }
            // Trailing blanks belong to the value, never the name.
            let name = String(decoding: line[line.startIndex..<equals], as: UTF8.self)
            guard HomebrewMirrorNetworkBoundary.permittedManagedSettingNames.contains(name),
                  !agentNames.contains(name)
            else { return .unpermittedLine }
        }
        return nil
    }
}

/// The brew.env check as the coordinator reaches it, before any brew run of an
/// operation, so a refusal carries a named reason rather than failing inside
/// a run.
package protocol HomebrewBrewEnvironmentFileChecking: Sendable {
    /// Nil when the files Homebrew would load for a brew child with this
    /// managed configuration are absent or harmless.
    func refusal(managedEnvironment: [String: String]) -> HomebrewMirrorBrewEnvironment.Refusal?
}

/// No brew.env check (package-local test compositions).
package struct NoHomebrewBrewEnvironmentFiles: HomebrewBrewEnvironmentFileChecking {
    package init() {}
    package func refusal(managedEnvironment _: [String: String]) -> HomebrewMirrorBrewEnvironment.Refusal? { nil }
}
