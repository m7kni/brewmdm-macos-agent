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
//
// The agent only ever launches /opt/homebrew/bin/brew, but the prefix whose
// file bin/brew loads is the one it works out for itself. It takes the
// physical parent of the directory it was started from, and when
// /usr/local/bin/brew is a symbolic link into the same repository it switches
// the prefix to /usr/local and loads /usr/local/etc/homebrew/brew.env instead.
// Both are refused under a mirror rather than followed: the owner of
// /usr/local need not be root, so a file there could change after any check.
package enum HomebrewMirrorBrewEnvironment {
    package static let systemFilePath = "/etc/homebrew/brew.env"
    package static let prefixFilePath = Locations.homebrew.prefixFile
    /// A real brew.env is a few lines; anything larger is refused unread.
    package static let maximumFileBytes = 65_536

    /// Where bin/brew finds its files and its other prefix. Production is
    /// always `homebrew`; tests pass a synthetic tree.
    package struct Locations: Equatable, Sendable {
        package static let homebrew = Locations(
            systemFile: systemFilePath, prefix: "/opt/homebrew", usrLocalBrew: "/usr/local/bin/brew"
        )

        package let systemFile: String
        /// The prefix of the brew the agent launches (`<prefix>/bin/brew`).
        package let prefix: String
        /// The link that makes bin/brew switch to the /usr/local prefix.
        package let usrLocalBrew: String

        package init(systemFile: String, prefix: String, usrLocalBrew: String) {
            self.systemFile = systemFile
            self.prefix = prefix
            self.usrLocalBrew = usrLocalBrew
        }

        package var prefixFile: String { prefix + "/etc/homebrew/brew.env" }
        var prefixBinDirectory: String { prefix + "/bin" }
        var prefixBrew: String { prefix + "/bin/brew" }
    }

    package enum Reason: String, Equatable, Sendable {
        /// The file exists but cannot be read safely as a bounded regular file.
        case unreadable
        case oversized
        /// A HOMEBREW_ line that is not NAME=value with a permitted name, or
        /// that gives a variable the agent sets another value.
        case unpermittedLine
        /// bin/brew would load another prefix's file.
        case prefixSwitch
    }

    /// What a refusal is about, as a closed vocabulary.
    package enum File: String, Equatable, Sendable {
        /// /etc/homebrew/brew.env
        case system
        /// /opt/homebrew/etc/homebrew/brew.env
        case prefix
        /// $HOME/.homebrew/brew.env (the read-only runs)
        case userHome
        /// homebrew/brew.env under XDG_CONFIG_HOME (the package runs)
        case userXDG
        /// /opt/homebrew/bin, when bin/brew takes another prefix from it
        case prefixBin
        /// /usr/local/bin/brew
        case usrLocalBrew
    }

    /// Why no brew child may run, and which file says so. It never carries
    /// anything read from the file.
    package struct Refusal: Equatable, Sendable {
        package let file: File
        package let reason: Reason

        package init(file: File, reason: Reason) {
            self.file = file
            self.reason = reason
        }
    }

    /// What the agent sets for a brew child, as the file check needs it.
    package struct AgentEnvironment: Equatable, Sendable {
        /// Every name the agent sets: the child's environment and the
        /// boundary overlay.
        let names: Set<String>
        /// The values a line may repeat exactly: a permitted managed setting
        /// or a protected baseline value. Never a boundary name, whose value
        /// is the overlay's, and never a credential.
        let repeatableValues: [String: String]

        /// `childEnvironment` is the child's environment before the boundary
        /// overlay; `protectedNames` are the runner's baseline names in it.
        package init(childEnvironment environment: [String: String], protectedNames: Set<String>) {
            let boundaryNames: Set<String> = [
                HomebrewMirrorNetworkBoundary.apiDomainName,
                HomebrewMirrorNetworkBoundary.artifactDomainName,
                HomebrewMirrorNetworkBoundary.artifactDomainNoFallbackName,
                HomebrewMirrorNetworkBoundary.cacheName,
                HomebrewMirrorNetworkBoundary.curlConfigurationName,
            ]
            let repeatable = HomebrewMirrorNetworkBoundary.permittedManagedSettingNames
                .union(protectedNames).subtracting(boundaryNames)
            names = Set(environment.keys).union(boundaryNames)
            repeatableValues = environment.filter { repeatable.contains($0.key) }
        }
    }

    /// The files Homebrew would load for this child environment, in load
    /// order. Nil when the user file cannot be located (no home to read).
    package static func files(
        childEnvironment environment: [String: String],
        locations: Locations
    ) -> [(file: File, path: String)]? {
        let user: (file: File, path: String)
        if let xdg = environment["XDG_CONFIG_HOME"], !xdg.isEmpty {
            user = (.userXDG, xdg + "/homebrew/brew.env")
        } else if let xdg = environment["HOMEBREW_XDG_CONFIG_HOME"], !xdg.isEmpty {
            user = (.userXDG, xdg + "/homebrew/brew.env")
        } else if let home = environment["HOME"], !home.isEmpty {
            user = (.userHome, home + "/.homebrew/brew.env")
        } else {
            return nil
        }
        return [(.system, locations.systemFile), (.prefix, locations.prefixFile), user]
    }

    /// Nil when bin/brew keeps the agent's prefix and every file it would
    /// load for this child environment is absent or harmless.
    package static func refusal(
        childEnvironment environment: [String: String],
        protectedNames: Set<String>,
        locations: Locations
    ) -> Refusal? {
        if let file = prefixSwitch(locations: locations) {
            return Refusal(file: file, reason: .prefixSwitch)
        }
        guard let files = files(childEnvironment: environment, locations: locations) else {
            return Refusal(file: .userHome, reason: .unreadable)
        }
        let agent = AgentEnvironment(childEnvironment: environment, protectedNames: protectedNames)
        for (file, path) in files {
            if let reason = refusal(filePath: path, agent: agent) { return Refusal(file: file, reason: reason) }
        }
        return nil
    }

    // MARK: The prefix

    private struct FileIdentity: Hashable {
        let device: dev_t
        let inode: ino_t

        /// The object a path names, links followed. Identities are compared
        /// rather than path strings, so case, firmlinks and links on the way
        /// cannot make one repository look like two.
        init?(_ path: String) {
            var status = stat()
            guard stat(path, &status) == 0 else { return nil }
            device = status.st_dev
            inode = status.st_ino
        }
    }

    /// What would make bin/brew use another prefix than `locations.prefix`,
    /// or nil. bin/brew switches to /usr/local when /usr/local/bin/brew is a
    /// link whose target's directory lies in the repository it was started
    /// from. Such a link is admitted only when it provably leads elsewhere (an
    /// Intel Homebrew beside this one is a link into /usr/local/Homebrew); one
    /// that cannot be resolved is refused. bin/brew does not switch when its
    /// Cellar is a link, but the refusal does not depend on that.
    static func prefixSwitch(locations: Locations) -> File? {
        var brew = stat()
        if lstat(locations.prefixBrew, &brew) != 0 {
            // No brew, so nothing is launched and nothing loads a file.
            return errno == ENOENT || errno == ENOTDIR ? nil : .prefixBin
        }
        // bin/brew takes its prefix from the physical parent of its directory.
        guard let prefix = FileIdentity(locations.prefix),
              FileIdentity(locations.prefixBinDirectory + "/..") == prefix
        else { return .prefixBin }
        // Its repository is that prefix, or where bin/brew itself links to.
        var repositories: Set<FileIdentity> = [prefix]
        if (brew.st_mode & S_IFMT) == S_IFLNK {
            guard let linked = linkedRepositories(locations.prefixBrew) else { return .prefixBin }
            repositories.formUnion(linked)
        }

        var link = stat()
        if lstat(locations.usrLocalBrew, &link) != 0 {
            return errno == ENOENT || errno == ENOTDIR ? nil : .usrLocalBrew
        }
        guard (link.st_mode & S_IFMT) == S_IFLNK else { return nil }
        guard let linked = linkedRepositories(locations.usrLocalBrew),
              repositories.isDisjoint(with: linked),
              // A chain of links that ends at this brew is refused as well.
              let target = FileIdentity(locations.usrLocalBrew),
              target != FileIdentity(locations.prefixBrew)
        else { return .usrLocalBrew }
        return nil
    }

    /// The repositories bin/brew's symlink_target_directory could find from a
    /// link: the parent of its target's directory. Only the first link is
    /// read, as `readlink` does. bash `cd` drops a `..` by text and the kernel
    /// resolves it, so both answers are returned. Nil when either cannot be
    /// resolved.
    private static func linkedRepositories(_ link: String) -> Set<FileIdentity>? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let count = readlink(link, &buffer, buffer.count)
        guard count > 0, count < buffer.count,
              let target = String(bytes: buffer[0..<count].map { UInt8(bitPattern: $0) }, encoding: .utf8),
              // `$(readlink)` drops a trailing newline: refuse any.
              !target.utf8.contains(0x0A)
        else { return nil }
        var targetDirectory = "."
        if let slash = target.utf8.lastIndex(of: 0x2F) {
            targetDirectory = slash == target.startIndex ? "/" : String(target[..<slash])
        }
        // `cd -- -` is the previous directory, not one named "-".
        guard targetDirectory != "-" else { return nil }
        if targetDirectory.utf8.first != 0x2F {
            targetDirectory = (link as NSString).deletingLastPathComponent + "/" + targetDirectory
        }
        var repositories: Set<FileIdentity> = []
        for directory in [targetDirectory, textuallyResolved(targetDirectory)] {
            guard let repository = FileIdentity(directory + "/..") else { return nil }
            repositories.insert(repository)
        }
        return repositories
    }

    /// An absolute path with `.` and `..` removed by text alone.
    static func textuallyResolved(_ path: String) -> String {
        var components: [String] = []
        for component in path.unicodeScalars.split(separator: "/").map(String.init) where component != "." {
            if component == ".." {
                _ = components.popLast()
            } else {
                components.append(component)
            }
        }
        return "/" + components.joined(separator: "/")
    }

    // MARK: The files

    /// Nil when the file is absent or harmless. Symbolic links are followed,
    /// as bash's `done < file` does. A file that is not a regular file (a
    /// FIFO would block the agent) or that cannot be opened and read in full
    /// within the size limit is refused; an absent file (or a dangling link)
    /// is not.
    package static func refusal(filePath path: String, agent: AgentEnvironment) -> Reason? {
        inspect(filePath: path) { refusal(contents: $0, agent: agent) }
    }

    static func inspect(filePath path: String, contents: (Data) -> Reason?) -> Reason? {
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
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = read(descriptor, &buffer, buffer.count)
            if count < 0 { return .unreadable }
            if count == 0 { break }
            data.append(contentsOf: buffer[0..<count])
            // The file grew after fstat: still bounded.
            if data.count > maximumFileBytes { return .oversized }
        }
        return contents(data)
    }

    /// Nil when no line bin/brew would export names Homebrew configuration
    /// the boundary cannot hold: every HOMEBREW_ line is exactly NAME=value
    /// with a permitted managed-setting name the agent does not set, or
    /// repeats exactly the value the agent sets for a permitted managed
    /// setting or a baseline name, which changes nothing (a common
    /// HOMEBREW_NO_ANALYTICS=1, say). A boundary name is never admitted.
    ///
    /// bash `read -r line` strips leading and trailing blanks and tabs, and
    /// the loop matches ^HOMEBREW_ on what is left. Homebrew skips a last line
    /// with no newline; this refuses on it all the same. A name is compared
    /// without regard to case so a near miss is refused rather than ignored.
    /// A NUL byte cannot be told apart from a bash read that drops it, so a
    /// file holding one is refused.
    package static func refusal(contents: Data, agent: AgentEnvironment) -> Reason? {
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
            // A name that is not UTF-8 cannot be compared: refuse, never skip.
            guard let name = String(bytes: line[line.startIndex..<equals], encoding: .utf8) else {
                return .unpermittedLine
            }
            if agent.names.contains(name) {
                var exported = line[line.index(after: equals)...]
                // What bash would export: its read drops trailing blanks.
                while let last = exported.last, last == 0x20 || last == 0x09 { exported.removeLast() }
                guard let value = agent.repeatableValues[name], exported.elementsEqual(value.utf8) else {
                    return .unpermittedLine
                }
            } else if !HomebrewMirrorNetworkBoundary.permittedManagedSettingNames.contains(name) {
                return .unpermittedLine
            }
        }
        return nil
    }
}

/// Receives each refusal of a brew run. The diagnostic is the closed file and
/// reason vocabulary, never a path's contents.
package protocol HomebrewBrewEnvironmentRefusalReporting: Sendable {
    func report(_ refusal: HomebrewMirrorBrewEnvironment.Refusal)
}

/// The check as the runner and the coordinator make it: one place decides and
/// reports, so no refusal goes unexplained.
package struct HomebrewMirrorBrewEnvironmentCheck: Sendable {
    private let locations: HomebrewMirrorBrewEnvironment.Locations
    private let reporter: any HomebrewBrewEnvironmentRefusalReporting

    package init(
        locations: HomebrewMirrorBrewEnvironment.Locations = .homebrew,
        reporter: any HomebrewBrewEnvironmentRefusalReporting
    ) {
        self.locations = locations
        self.reporter = reporter
    }

    /// Only add a default when none of the files Homebrew will load can
    /// supply an explicit proxy setting. Uncertainty suppresses the default;
    /// unlike the mirror check it does not refuse the launch.
    func allowsProxyDefault(childEnvironment: [String: String], proxyNames: Set<String>) -> Bool {
        guard HomebrewMirrorBrewEnvironment.prefixSwitch(locations: locations) == nil,
              let files = HomebrewMirrorBrewEnvironment.files(childEnvironment: childEnvironment, locations: locations)
        else { return false }
        let fallsBackToHomebrewXDG = childEnvironment["XDG_CONFIG_HOME", default: ""].isEmpty
        return files.allSatisfy { file, path in
            HomebrewMirrorBrewEnvironment.inspect(filePath: path) { contents in
                guard !contents.contains(0) else { return .unpermittedLine }
                for rawLine in contents.split(separator: 0x0A) {
                    let line = rawLine.drop { $0 == 0x20 || $0 == 0x09 }
                    guard let equals = line.firstIndex(of: 0x3D) else { continue }
                    guard let name = String(bytes: line[..<equals], encoding: .utf8) else { continue }
                    // Unlike the child environment allowlist, bin/brew's file
                    // loader exports only lower-case proxy names.
                    if proxyNames.contains(name) { return .unpermittedLine }
                    // bin/brew reads both global files before selecting the
                    // user file. Do not guess where an override will send it.
                    if fallsBackToHomebrewXDG, (file == .system || file == .prefix),
                       name == "HOMEBREW_XDG_CONFIG_HOME" {
                        return .unpermittedLine
                    }
                }
                return nil
            } == nil
        }
    }

    package func refusal(
        childEnvironment: [String: String],
        protectedNames: Set<String>
    ) -> HomebrewMirrorBrewEnvironment.Refusal? {
        let refusal = HomebrewMirrorBrewEnvironment.refusal(
            childEnvironment: childEnvironment, protectedNames: protectedNames, locations: locations
        )
        if let refusal { reporter.report(refusal) }
        return refusal
    }
}

/// The brew.env check as the coordinator reaches it, before any brew run of an
/// operation, so a refusal carries a named reason rather than failing inside
/// a run.
package protocol HomebrewBrewEnvironmentFileChecking: Sendable {
    /// Nil when bin/brew keeps the agent's prefix and the files it would load
    /// for a brew child with this managed configuration are absent or harmless.
    func refusal(managedEnvironment: [String: String]) -> HomebrewMirrorBrewEnvironment.Refusal?
}

/// No brew.env check (package-local test compositions).
package struct NoHomebrewBrewEnvironmentFiles: HomebrewBrewEnvironmentFileChecking {
    package init() {}
    package func refusal(managedEnvironment _: [String: String]) -> HomebrewMirrorBrewEnvironment.Refusal? { nil }
}
