import BrewMDMInventoryCollector
import BrewMDMPolicy
import BrewMDMProtocol
import Darwin
import Foundation
import os

public enum MacOSHomebrewProcessError: Error, Equatable, Sendable {
    case unsupportedPlatform
    case launchFailed
    case cancelled
    case timedOut
    case stdoutLimitExceeded
    case stderrLimitExceeded
    case exitedNonZero
    case terminatedBySignal
}

struct HomebrewPipeDescriptors {
    var stdoutRead: Int32
    var stdoutWrite: Int32
    var stderrRead: Int32
    var stderrWrite: Int32

    static func open() throws -> Self {
        var descriptors = Self(
            stdoutRead: -1,
            stdoutWrite: -1,
            stderrRead: -1,
            stderrWrite: -1
        )
        do {
            var stdoutPipe: [Int32] = [0, 0]
            guard Darwin.pipe(&stdoutPipe) == 0 else {
                throw MacOSHomebrewProcessError.launchFailed
            }
            descriptors.stdoutRead = stdoutPipe[0]
            descriptors.stdoutWrite = stdoutPipe[1]
            try normalize(&descriptors.stdoutRead)
            try normalize(&descriptors.stdoutWrite)

            var stderrPipe: [Int32] = [0, 0]
            guard Darwin.pipe(&stderrPipe) == 0 else {
                throw MacOSHomebrewProcessError.launchFailed
            }
            descriptors.stderrRead = stderrPipe[0]
            descriptors.stderrWrite = stderrPipe[1]
            try normalize(&descriptors.stderrRead)
            try normalize(&descriptors.stderrWrite)
            return descriptors
        } catch {
            descriptors.closeAll()
            throw MacOSHomebrewProcessError.launchFailed
        }
    }

    mutating func closeAll() {
        Self.close(&stdoutRead)
        Self.close(&stdoutWrite)
        Self.close(&stderrRead)
        Self.close(&stderrWrite)
    }

    private static func normalize(_ descriptor: inout Int32) throws {
        guard descriptor >= 0 else {
            throw MacOSHomebrewProcessError.launchFailed
        }
        if descriptor < 3 {
            let duplicated = fcntl(descriptor, F_DUPFD_CLOEXEC, 3)
            guard duplicated >= 3 else {
                throw MacOSHomebrewProcessError.launchFailed
            }
            let original = descriptor
            descriptor = duplicated
            _ = Darwin.close(original)
            return
        }
        let flags = fcntl(descriptor, F_GETFD)
        guard flags >= 0,
              fcntl(descriptor, F_SETFD, flags | FD_CLOEXEC) == 0
        else {
            throw MacOSHomebrewProcessError.launchFailed
        }
    }

    private static func close(_ descriptor: inout Int32) {
        guard descriptor >= 0 else { return }
        _ = Darwin.close(descriptor)
        descriptor = -1
    }
}

enum MacOSHostSupport {
    static func validate(
        effectiveUserID: UInt32,
        architecture: String,
        operatingSystemMajor: Int
    ) throws {
        guard effectiveUserID != 0,
              architecture == "arm64",
              operatingSystemMajor >= 27
        else {
            throw MacOSHomebrewProcessError.unsupportedPlatform
        }
    }
}

struct HomebrewProcessSpecification: Sendable {
    static let executablePath = "/opt/homebrew/bin/brew"

    /// Process guard for brew mutations (install, uninstall, formula and cask
    /// upgrade, tap). A large bottle pour or a big cask upgrade outlasts the
    /// 120 second read timeout, and expiry kills the process group mid-write.
    /// This is a local process guard, not a protocol bound: promote it to the
    /// homebrew containment runtime limits file at the next protocol cut.
    static let mutationTimeout: Duration = .seconds(1800)

    let arguments: [String]
    let stdoutLimit: Int
    let stderrLimit: Int
    let timeout: Duration
    var launchGuard: PolicyLaunchGuard?
    var mirrorGrant: HomebrewVerifiedMirrorAdmission?
    var lockedLaunchCheck: (@Sendable () throws -> Void)?

    func withLaunchPolicy(_ spawn: () -> Int32) throws -> Int32 {
        guard let launchGuard else { return spawn() }
        return try launchGuard.withCurrentPolicy { pinned in
            try lockedLaunchCheck?()
            try mirrorGrant?.revalidateAtSpawn(pinned: pinned)
            return spawn()
        }
    }

    init(command: HomebrewCommand) {
        stderrLimit = 64 * 1024
        switch command {
        case .inventory:
            arguments = ["info", "--json=v2", "--installed"]
        case .formulaMetadata(let identities):
            arguments = ["info", "--json=v2", "--formula"] + identities
        case .outdated:
            arguments = ["outdated", "--json=v2"]
        case .version:
            arguments = ["--version"]
        }
        switch command {
        case .inventory, .formulaMetadata, .outdated:
            stdoutLimit = 64 * 1024 * 1024
            timeout = .seconds(120)
        case .version:
            stdoutLimit = 64 * 1024
            timeout = .seconds(15)
        }
    }

    // Fixed native argv for a user's forwarded `brew update` (macos-agent
    // #440). Only the local update runner, under the containment lease, uses it.
    // Match the mutation stdout budget rather than 64 KiB: a real `brew update`
    // after days between runs prints updated/new formulae and casks well past
    // 64 KiB, and `runLocalUpdate` discards the output immediately.
    init(localUpdate: Void) {
        let readBoundary = HomebrewProcessSpecification(command: .inventory)
        arguments = ["update"]
        stdoutLimit = readBoundary.stdoutLimit
        stderrLimit = 1024 * 1024
        timeout = Self.mutationTimeout
    }

    init(greedyOutdated: Void = ()) {
        arguments = ["outdated", "--json=v2", "--greedy"]
        stdoutLimit = 64 * 1024 * 1024
        stderrLimit = 64 * 1024
        timeout = .seconds(120)
    }

    init(
        operation: HomebrewPolicyOperationV1,
        target: HomebrewPackageReferenceV1,
        caskUpgradePolicy: HomebrewCaskUpgradePolicyV1? = nil
    ) throws {
        try Self.validate(target)
        if caskUpgradePolicy != nil,
           operation != .upgrade || target.kind != .cask
        {
            throw HomebrewMutationProcessError.unsupportedOperation
        }
        switch operation {
        case .install:
            guard target.kind == .formula else {
                throw HomebrewMutationProcessError.invalidDependencyPlan
            }
            arguments = ["install", "--formula", "--force-bottle", target.identity]
        case .uninstall:
            let kindArgument = target.kind == .formula ? "--formula" : "--cask"
            arguments = ["uninstall", kindArgument, target.identity]
        case .upgrade:
            if target.kind == .cask {
                guard let caskUpgradePolicy else {
                    throw HomebrewMutationProcessError.unsupportedOperation
                }
                var caskArguments = ["upgrade", "--cask"]
                if caskUpgradePolicy == .includeSelfUpdating {
                    caskArguments.append("--greedy")
                }
                caskArguments.append(target.identity)
                arguments = caskArguments
            } else {
                arguments = ["upgrade", "--formula", "--force-bottle", target.identity]
            }
        case .tapAdd:
            throw HomebrewMutationProcessError.unsupportedOperation
        }
        let readBoundary = HomebrewProcessSpecification(command: .inventory)
        stdoutLimit = readBoundary.stdoutLimit
        stderrLimit = readBoundary.stderrLimit
        timeout = Self.mutationTimeout
    }

    init(tapName: String, remote: String) throws {
        guard Self.isCanonicalTapName(tapName),
              TapOperationExecutor.isCanonicalPublicRemote(remote)
        else { throw HomebrewMutationProcessError.invalidTarget }
        arguments = ["ruby", "--", "-e", TapGitBoundary.program, tapName, remote]
        let readBoundary = HomebrewProcessSpecification(command: .inventory)
        stdoutLimit = readBoundary.stdoutLimit
        stderrLimit = readBoundary.stderrLimit
        timeout = Self.mutationTimeout
    }

    init(dependencyPlanFor target: HomebrewPackageReferenceV1, stableCandidate: Bool = false) throws {
        try Self.validate(target)
        guard target.kind == .formula else {
            throw HomebrewMutationProcessError.invalidDependencyPlan
        }
        // cmd/deps.rb disables receipt-based runtime_dependencies for
        // --include-implicit, --include-build and --include-optional. Never
        // use --missing: an installed keg can already exceed the ceiling.
        let flags = stableCandidate ? ["--include-implicit", "--include-build", "--include-optional"] : []
        arguments = ["deps", "--full-name", "--formula"] + flags + [target.identity]
        let readBoundary = HomebrewProcessSpecification(command: .inventory)
        stdoutLimit = readBoundary.stdoutLimit
        stderrLimit = readBoundary.stderrLimit
        timeout = readBoundary.timeout
    }

    init(dependencyObservationFor formula: String, installedOnly: Bool) throws {
        try self.init(dependencyObservationOf: [formula], options: [], installedOnly: installedOnly)
    }

    init(dependencyObservationForEach formulae: [String], installedOnly: Bool) throws {
        try self.init(dependencyObservationOf: formulae, options: ["--for-each"], installedOnly: installedOnly)
    }

    private init(dependencyObservationOf formulae: [String], options: [String], installedOnly: Bool) throws {
        // Without a name, `--installed` would list every installed formula.
        guard !formulae.isEmpty else { throw HomebrewMutationProcessError.invalidTarget }
        for formula in formulae {
            try Self.validate(HomebrewPackageReferenceV1(kind: .formula, identity: formula))
        }
        arguments = ["deps"] + options + ["--direct", "--full-name", "--formula"]
            + (installedOnly ? ["--installed"] : []) + formulae
        let readBoundary = HomebrewProcessSpecification(command: .inventory)
        stdoutLimit = readBoundary.stdoutLimit
        stderrLimit = readBoundary.stderrLimit
        timeout = readBoundary.timeout
    }
    init(readOnlyCommand command: HomebrewReadOnlyCommand) {
        arguments = command.arguments
        let readBoundary = HomebrewProcessSpecification(command: .inventory)
        stdoutLimit = readBoundary.stdoutLimit
        stderrLimit = readBoundary.stderrLimit
        timeout = readBoundary.timeout
    }

    /// A signed-in user's read-only command. The caller has already validated
    /// the argv against its closed verb, option and name lists.
    init(localRead arguments: [String]) {
        self.arguments = arguments
        stdoutLimit = 16 * 1024 * 1024
        stderrLimit = 64 * 1024
        timeout = .seconds(120)
    }

    // Package-local fixture constructor. It is used only to exercise the POSIX
    // launch boundary without invoking Homebrew from unit tests.
    init(testArguments: [String], timeout: Duration = .seconds(15)) {
        arguments = testArguments
        stdoutLimit = 64 * 1024
        stderrLimit = 64 * 1024
        self.timeout = timeout
    }

    static func isCanonicalTapName(_ name: String) -> Bool {
        name.range(
            of: "^[a-z0-9][a-z0-9-]{0,38}/[a-z0-9][a-z0-9-]{0,98}$",
            options: .regularExpression
        ) != nil
    }

    private static func validate(_ target: HomebrewPackageReferenceV1) throws {
        do {
            guard try canonicalizeHomebrewPackageReferencesV1([target]) == [target] else {
                throw HomebrewMutationProcessError.invalidTarget
            }
        } catch {
            throw HomebrewMutationProcessError.invalidTarget
        }
    }
}

package enum HomebrewReadOnlyCommandError: Error, Equatable, Sendable { case mutatingCommand, invalidTarget }
package struct HomebrewReadOnlyCommand: Equatable, Sendable {
    package let arguments: [String]
    package init(offer: CommandOfferV1) throws {
        guard !offer.mutating else { throw HomebrewReadOnlyCommandError.mutatingCommand }
        let target = offer.target
        switch offer.subcommand {
        case "config", "doctor", "leaves":
            guard target == nil else { throw HomebrewReadOnlyCommandError.invalidTarget }
            arguments = [offer.subcommand]
        case "info", "deps", "uses":
            guard let target else { throw HomebrewReadOnlyCommandError.invalidTarget }
            arguments = try Self.packageArguments(offer.subcommand, target)
        case "list", "outdated":
            arguments = try target.map { try Self.packageArguments(offer.subcommand, $0) }
                ?? [offer.subcommand]
        case "search":
            // The operand is a search term, not a package reference; it must
            // never be readable by brew as an option.
            if let identity = target?.identity {
                guard !identity.isEmpty, !identity.hasPrefix("-") else {
                    throw HomebrewReadOnlyCommandError.invalidTarget
                }
                arguments = [offer.subcommand, identity]
            } else {
                arguments = [offer.subcommand]
            }
        case "tap-info":
            if let identity = target?.identity {
                guard HomebrewProcessSpecification.isCanonicalTapName(identity) else {
                    throw HomebrewReadOnlyCommandError.invalidTarget
                }
                arguments = [offer.subcommand, identity]
            } else {
                arguments = [offer.subcommand]
            }
        default: throw HomebrewReadOnlyCommandError.mutatingCommand
        }
    }

    /// The same canonical-reference check the mutation builders apply, then the
    /// kind flag before the identity so brew cannot read it as an option or path.
    /// `brew uses` is the exception: there `--formula` and `--cask` filter which
    /// dependents are listed rather than naming the target's kind, so adding one
    /// would drop every dependent of the other kind. The canonical identity
    /// cannot start with a dash, so it needs no flag to stay an operand.
    private static func packageArguments(
        _ subcommand: String, _ target: HomebrewPackageReferenceV1
    ) throws -> [String] {
        guard (try? canonicalizeHomebrewPackageReferencesV1([target])) == [target] else {
            throw HomebrewReadOnlyCommandError.invalidTarget
        }
        if subcommand == "uses" { return [subcommand, target.identity] }
        return [subcommand, target.kind == .formula ? "--formula" : "--cask", target.identity]
    }
}

enum HomebrewMutationProcessError: Error, Equatable, Sendable {
    case invalidDependencyPlan
    case invalidTarget
    case unsupportedOperation
}

struct HomebrewProcessDeadline: Sendable {
    private let deadlineNanoseconds: UInt64

    init(startNanoseconds: UInt64, timeout: Duration) throws {
        let components = timeout.components
        guard components.seconds >= 0, components.attoseconds >= 0 else {
            throw MacOSHomebrewProcessError.launchFailed
        }
        let wholeSeconds = UInt64(components.seconds).multipliedReportingOverflow(by: 1_000_000_000)
        guard !wholeSeconds.overflow else {
            throw MacOSHomebrewProcessError.launchFailed
        }
        // The part below a second counts too, so a timeout given in
        // milliseconds is not cut down to whole seconds.
        let timeoutNanoseconds = wholeSeconds.partialValue.addingReportingOverflow(
            UInt64(components.attoseconds / 1_000_000_000)
        )
        guard !timeoutNanoseconds.overflow else {
            throw MacOSHomebrewProcessError.launchFailed
        }
        let deadline = startNanoseconds.addingReportingOverflow(timeoutNanoseconds.partialValue)
        guard !deadline.overflow else {
            throw MacOSHomebrewProcessError.launchFailed
        }
        deadlineNanoseconds = deadline.partialValue
    }

    func hasExpired(nowNanoseconds: UInt64) -> Bool {
        nowNanoseconds >= deadlineNanoseconds
    }
}

enum HomebrewProcessEnvironment {
    static func localUpdateProtected(
        accountName: String,
        serviceHomeDirectory: String,
        executionHomeDirectory: String,
        deny: HomebrewLocalUpdateDenyProjection
    ) -> [String: String] {
        var environment = packageExecutionProtected(
            accountName: accountName, serviceHomeDirectory: serviceHomeDirectory,
            executionHomeDirectory: executionHomeDirectory, temporaryDirectory: executionHomeDirectory
        )
        environment["HOMEBREW_LOGS"] = serviceHomeDirectory + "/Library/Caches/Homebrew/logs"
        environment["HOMEBREW_NO_SUDO"] = "1"
        environment["HOMEBREW_FORBIDDEN_FORMULAE"] = deny.formulae
        environment["HOMEBREW_FORBIDDEN_CASKS"] = deny.casks
        return environment
    }

    static func make(
        accountName: String,
        homeDirectory: String,
        temporaryDirectory: String
    ) -> [String: String] {
        [
            "HOME": homeDirectory,
            "HOMEBREW_NO_ANALYTICS": "1",
            "HOMEBREW_NO_ASK": "1",
            "HOMEBREW_NO_AUTO_UPDATE": "1",
            "HOMEBREW_NO_ENV_HINTS": "1",
            "HOMEBREW_NO_INSTALL_CLEANUP": "1",
            "LANG": "en_US.UTF-8",
            "LC_ALL": "en_US.UTF-8",
            "LOGNAME": accountName,
            "PATH": "/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin",
            "TMPDIR": temporaryDirectory,
            "USER": accountName,
        ]
    }

    static func packageExecutionProtected(
        accountName: String,
        serviceHomeDirectory: String,
        executionHomeDirectory: String,
        temporaryDirectory: String
    ) -> [String: String] {
        var environment = make(
            accountName: accountName,
            homeDirectory: executionHomeDirectory,
            temporaryDirectory: temporaryDirectory
        )
        environment.merge([
            "HOMEBREW_USER_CONFIG_HOME": executionHomeDirectory,
            "HOMEBREW_CACHE": serviceHomeDirectory + "/Library/Caches/Homebrew",
            "HOMEBREW_LOGS": serviceHomeDirectory + "/Library/Logs/Homebrew",
            "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_TERMINAL_PROMPT": "0",
            "GIT_ASKPASS": "/usr/bin/false",
            "SSH_ASKPASS": "/usr/bin/false",
            "XDG_CACHE_HOME": executionHomeDirectory,
            "XDG_CONFIG_HOME": executionHomeDirectory,
            "XDG_DATA_HOME": executionHomeDirectory,
            "XDG_STATE_HOME": executionHomeDirectory,
        ]) { _, protected in protected }
        return environment
    }
}

/// The brew.env check against the service-account home, the baseline the
/// read-only runs use. Package runs are checked again in the runner against
/// their own isolated execution home, which is where their user file lives.
package struct DarwinHomebrewBrewEnvironmentFileChecker: HomebrewBrewEnvironmentFileChecking {
    private let check = HomebrewMirrorBrewEnvironmentCheck(
        reporter: DarwinHomebrewBrewEnvironmentRefusalReporter()
    )

    package init() {}

    package func refusal(managedEnvironment: [String: String]) -> HomebrewMirrorBrewEnvironment.Refusal? {
        guard let context = try? CurrentMacOSHost.context() else {
            let refusal = HomebrewMirrorBrewEnvironment.Refusal(file: .userHome, reason: .unreadable)
            DarwinHomebrewBrewEnvironmentRefusalReporter().report(refusal)
            return refusal
        }
        let baseline = HomebrewProcessEnvironment.make(
            accountName: context.accountName,
            homeDirectory: context.homeDirectory,
            temporaryDirectory: context.temporaryDirectory
        )
        return check.refusal(
            childEnvironment: managedEnvironment.merging(baseline) { _, protected in protected },
            protectedNames: Set(baseline.keys)
        )
    }
}

/// Logs which brew.env file refused a run and the reason code. Nothing read
/// from the file is ever logged.
package struct DarwinHomebrewBrewEnvironmentRefusalReporter: HomebrewBrewEnvironmentRefusalReporting {
    package init() {}

    package func report(_ refusal: HomebrewMirrorBrewEnvironment.Refusal) {
        Logger(subsystem: "app.brewmdm", category: "containment").error(
            "mirror-brew-environment-refused file=\(refusal.file.rawValue, privacy: .public) reason=\(refusal.reason.rawValue, privacy: .public)"
        )
    }
}

// A tap never inherits the service account's Home. Both descriptors remain
// open through spawn so a pathname swap cannot turn this into ambient config.
package final class TapExecutionHome: Sendable {
    private let parentFD: Int32
    private let childFD: Int32
    private let childName: String
    private let parentPath: String
    private let parentDevice: dev_t
    private let parentInode: ino_t
    private let childDevice: dev_t
    private let childInode: ino_t
    package let path: String

    package init(parentPath: String = "/private/var/db/brewmdm/tap-homes", ownerUID: uid_t = geteuid()) throws {
        var openedParent = open(parentPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        if openedParent < 0, errno == ENOENT {
            guard mkdir(parentPath, S_IRWXU) == 0 || errno == EEXIST else {
                throw MacOSHomebrewProcessError.launchFailed
            }
            openedParent = open(parentPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        }
        parentFD = openedParent
        guard parentFD >= 0 else { throw MacOSHomebrewProcessError.launchFailed }
        var parent = stat()
        guard fstat(parentFD, &parent) == 0, (parent.st_mode & S_IFMT) == S_IFDIR,
              parent.st_uid == ownerUID, (parent.st_mode & 0o7777) == S_IRWXU
        else { close(parentFD); throw MacOSHomebrewProcessError.launchFailed }
        self.parentPath = parentPath
        parentDevice = parent.st_dev
        parentInode = parent.st_ino
        childName = UUID().uuidString.lowercased()
        guard mkdirat(parentFD, childName, S_IRWXU) == 0 else {
            close(parentFD); throw MacOSHomebrewProcessError.launchFailed
        }
        childFD = openat(parentFD, childName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard childFD >= 0 else {
            _ = unlinkat(parentFD, childName, AT_REMOVEDIR); close(parentFD)
            throw MacOSHomebrewProcessError.launchFailed
        }
        var child = stat()
        guard fstat(childFD, &child) == 0, (child.st_mode & S_IFMT) == S_IFDIR,
              child.st_uid == ownerUID, (child.st_mode & 0o7777) == S_IRWXU,
              try Self.isEmpty(childFD)
        else {
            close(childFD); _ = unlinkat(parentFD, childName, AT_REMOVEDIR); close(parentFD)
            throw MacOSHomebrewProcessError.launchFailed
        }
        childDevice = child.st_dev
        childInode = child.st_ino
        path = parentPath + "/" + childName
    }

    package func validateImmediatelyBeforeSpawn(ownerUID: uid_t = geteuid()) throws {
        var currentParent = stat()
        guard lstat(parentPath, &currentParent) == 0,
              (currentParent.st_mode & S_IFMT) == S_IFDIR,
              currentParent.st_dev == parentDevice,
              currentParent.st_ino == parentInode,
              currentParent.st_uid == ownerUID,
              (currentParent.st_mode & 0o7777) == S_IRWXU
        else { throw MacOSHomebrewProcessError.launchFailed }
        var current = stat()
        guard fstat(childFD, &current) == 0, current.st_dev == childDevice,
              current.st_ino == childInode, current.st_uid == ownerUID,
              (current.st_mode & 0o7777) == S_IRWXU,
              fstatat(parentFD, childName, &current, AT_SYMLINK_NOFOLLOW) == 0,
              current.st_dev == childDevice, current.st_ino == childInode,
              try Self.isEmpty(childFD)
        else { throw MacOSHomebrewProcessError.launchFailed }
    }

    deinit {
        _ = unlinkat(parentFD, childName, AT_REMOVEDIR)
        _ = close(childFD)
        _ = close(parentFD)
    }

    private static func isEmpty(_ fd: Int32) throws -> Bool {
        let duplicate = dup(fd)
        guard duplicate >= 0, let directory = fdopendir(duplicate) else {
            if duplicate >= 0 { _ = close(duplicate) }
            throw MacOSHomebrewProcessError.launchFailed
        }
        defer { _ = closedir(directory) }
        while let entry = readdir(directory) {
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN)) { String(cString: $0) }
            }
            if name != "." && name != ".." { return false }
        }
        return true
    }
}

// `brew tap` may reuse a repository under the fixed Homebrew prefix. Git then
// reads that repository's local config, which is outside the isolated HOME and
// can alter HTTP headers, credential helpers, or proxy routing. Reuse is not a
// required capability for a remotely authorised tap, so fail closed before
// Homebrew can invoke Git when such a repository is present.
package struct TapRepositoryConfiguration: Sendable {
    private let tapsRoot: String

    package init(tapsRoot: String = "/opt/homebrew/Library/Taps") {
        self.tapsRoot = tapsRoot
    }

    package func validate(tapName: String) throws {
        let components = tapName.split(separator: "/", omittingEmptySubsequences: false)
        guard components.count == 2,
              !components[0].isEmpty,
              !components[1].isEmpty
        else { throw MacOSHomebrewProcessError.launchFailed }
        let gitDirectory = URL(filePath: tapsRoot)
            .appending(path: String(components[0]))
            .appending(path: "homebrew-\(components[1])")
            .appending(path: ".git")
        guard !FileManager.default.fileExists(atPath: gitDirectory.path) else {
            throw MacOSHomebrewProcessError.launchFailed
        }
    }
}

enum HomebrewOutputStream {
    case stdout
    case stderr
}

struct HomebrewDrainBudget {
    private var remainingReads = 16

    mutating func takeRead() -> Bool {
        guard remainingReads > 0 else { return false }
        remainingReads -= 1
        return true
    }
}

struct BoundedOutputCapture {
    private(set) var data = Data()
    private let limit: Int
    private let stream: HomebrewOutputStream

    init(limit: Int, stream: HomebrewOutputStream) {
        self.limit = limit
        self.stream = stream
    }

    mutating func append(_ chunk: Data) throws {
        guard chunk.count <= limit - data.count else {
            switch stream {
            case .stdout:
                throw MacOSHomebrewProcessError.stdoutLimitExceeded
            case .stderr:
                throw MacOSHomebrewProcessError.stderrLimitExceeded
            }
        }
        data.append(chunk)
    }
}

protocol HomebrewProcessOutputAccumulating {
  associatedtype Output

  mutating func append(_ bytes: UnsafeRawBufferPointer, stream: HomebrewOutputStream) throws
  mutating func complete(status: Int32) throws -> Output
  mutating func complete(error: MacOSHomebrewProcessError) -> Output
}

private struct HomebrewLegacyOutputAccumulator: HomebrewProcessOutputAccumulating {
  private var stdout: BoundedOutputCapture
  private var stderr: BoundedOutputCapture

  init(specification: HomebrewProcessSpecification) {
    stdout = BoundedOutputCapture(limit: specification.stdoutLimit, stream: .stdout)
    stderr = BoundedOutputCapture(limit: specification.stderrLimit, stream: .stderr)
  }

  mutating func append(_ bytes: UnsafeRawBufferPointer, stream: HomebrewOutputStream) throws {
    let chunk = Data(bytes)
    switch stream {
    case .stdout: try stdout.append(chunk)
    case .stderr: try stderr.append(chunk)
    }
  }

  func complete(status: Int32) throws -> Data {
    try HomebrewWaitStatus.result(stdout: stdout.data, status: status)
  }

  func complete(error: MacOSHomebrewProcessError) -> Data {
    Data()
  }
}

/// Keeps standard output whatever the exit status, since `brew outdated <name>`
/// and `brew missing` report a finding by failing. Standard error is dropped.
private struct HomebrewLocalReadAccumulator: HomebrewProcessOutputAccumulating {
  private var stdout: BoundedOutputCapture

  init(specification: HomebrewProcessSpecification) {
    stdout = BoundedOutputCapture(limit: specification.stdoutLimit, stream: .stdout)
  }

  mutating func append(_ bytes: UnsafeRawBufferPointer, stream: HomebrewOutputStream) throws {
    guard stream == .stdout else { return }
    try stdout.append(Data(bytes))
  }

  func complete(status: Int32) throws -> HomebrewLocalReadOutput {
    guard (status & 0x7f) == 0 else { throw MacOSHomebrewProcessError.terminatedBySignal }
    return HomebrewLocalReadOutput(stdout: stdout.data, exitStatus: (status >> 8) & 0xff)
  }

  func complete(error _: MacOSHomebrewProcessError) -> HomebrewLocalReadOutput {
    HomebrewLocalReadOutput(stdout: Data(), exitStatus: EXIT_FAILURE)
  }
}

private struct HomebrewSafeOutputAccumulator: HomebrewProcessOutputAccumulating {
  private var gateway = HomebrewOperationOutputGateway()
  private var stdoutRedactor: HomebrewStreamingExactValueRedactor
  private var stderrRedactor: HomebrewStreamingExactValueRedactor

  init(redactionValues: [String] = []) {
    stdoutRedactor = HomebrewStreamingExactValueRedactor(values: redactionValues)
    stderrRedactor = HomebrewStreamingExactValueRedactor(values: redactionValues)
  }

  mutating func append(_ bytes: UnsafeRawBufferPointer, stream: HomebrewOutputStream) {
    switch stream {
    case .stdout:
      stdoutRedactor.consume(bytes) { gateway.consume($0, stream: .stdout) }
    case .stderr:
      stderrRedactor.consume(bytes) { gateway.consume($0, stream: .stderr) }
    }
  }

  mutating func complete(status: Int32) -> HomebrewOperationOutputCapture {
    stdoutRedactor.finish { gateway.consume($0, stream: .stdout) }
    stderrRedactor.finish { gateway.consume($0, stream: .stderr) }
    let signal = status & 0x7f
    if signal != 0 { return gateway.finish(termination: .terminated) }
    return gateway.finish(termination: ((status >> 8) & 0xff) == 0 ? .succeeded : .exitedNonZero)
  }

  mutating func complete(error: MacOSHomebrewProcessError) -> HomebrewOperationOutputCapture {
    stdoutRedactor.finish { gateway.consume($0, stream: .stdout) }
    stderrRedactor.finish { gateway.consume($0, stream: .stderr) }
    let termination: HomebrewProcessTermination
    switch error {
    case .cancelled: termination = .cancelled
    case .timedOut: termination = .timedOut
    case .exitedNonZero: termination = .exitedNonZero
    case .terminatedBySignal: termination = .terminated
    case .unsupportedPlatform, .launchFailed, .stdoutLimitExceeded, .stderrLimitExceeded:
      termination = .ioFailed
    }
    return gateway.finish(termination: termination)
  }
}

enum HomebrewSpawnAttributes {
    static func withConfigured<Result>(
        _ body: (inout posix_spawnattr_t?) throws -> Result
    ) throws -> Result {
        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else {
            throw MacOSHomebrewProcessError.launchFailed
        }
        defer { posix_spawnattr_destroy(&attributes) }

        let flags = Int16(POSIX_SPAWN_SETPGROUP) | Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)
        guard posix_spawnattr_setpgroup(&attributes, 0) == 0,
              posix_spawnattr_setflags(&attributes, flags) == 0
        else {
            throw MacOSHomebrewProcessError.launchFailed
        }
        return try body(&attributes)
    }
}

enum HomebrewWaitStatus {
    static func result(stdout: Data, status: Int32) throws -> Data {
        let terminationSignal = status & 0x7f
        if terminationSignal == 0 {
            guard ((status >> 8) & 0xff) == 0 else {
                throw MacOSHomebrewProcessError.exitedNonZero
            }
            return stdout
        }
        throw MacOSHomebrewProcessError.terminatedBySignal
    }
}

enum HomebrewProcessCleanup {
    static func terminateAndReap(
        _ processIdentifier: pid_t,
        stdoutRead: inout Int32,
        stderrRead: inout Int32,
        childWasAlreadyReaped: Bool = false
    ) {
        _ = kill(-processIdentifier, SIGTERM)
        let graceDeadline = DispatchTime.now().uptimeNanoseconds + 5_000_000_000
        var childReaped = childWasAlreadyReaped
        while DispatchTime.now().uptimeNanoseconds < graceDeadline {
            drain(descriptor: &stdoutRead)
            drain(descriptor: &stderrRead)
            if !childReaped, reapIfExited(processIdentifier) {
                childReaped = true
            }
            errno = 0
            let groupExists = kill(-processIdentifier, 0) == 0 || errno == EPERM
            if !groupExists, childReaped { break }
            pollDescriptors(stdoutRead: stdoutRead, stderrRead: stderrRead)
        }

        errno = 0
        if kill(-processIdentifier, 0) == 0 || errno == EPERM {
            _ = kill(-processIdentifier, SIGKILL)
        }
        drain(descriptor: &stdoutRead)
        drain(descriptor: &stderrRead)
        closeDescriptor(&stdoutRead)
        closeDescriptor(&stderrRead)

        if !childReaped {
            var status: Int32 = 0
            while waitpid(processIdentifier, &status, 0) < 0, errno == EINTR {}
        }
    }

    private static func reapIfExited(_ processIdentifier: pid_t) -> Bool {
        var status: Int32 = 0
        while true {
            let result = waitpid(processIdentifier, &status, WNOHANG)
            if result == processIdentifier { return true }
            if result == 0 { return false }
            if result < 0, errno == EINTR { continue }
            return errno == ECHILD
        }
    }

    private static func drain(descriptor: inout Int32) {
        guard descriptor >= 0 else { return }
        var buffer = [UInt8](repeating: 0, count: Int(OperationOutputLimitsV1.chunkBytes))
        defer {
            _ = buffer.withUnsafeMutableBytes { rawBuffer in
                rawBuffer.initializeMemory(as: UInt8.self, repeating: 0)
            }
        }
        var budget = HomebrewDrainBudget()
        while budget.takeRead() {
            let byteCount = buffer.withUnsafeMutableBytes {
                Darwin.read(descriptor, $0.baseAddress, $0.count)
            }
            if byteCount > 0 { continue }
            if byteCount == 0 { closeDescriptor(&descriptor) }
            if byteCount < 0, errno == EINTR { continue }
            return
        }
    }

    private static func pollDescriptors(stdoutRead: Int32, stderrRead: Int32) {
        var descriptors = [stdoutRead, stderrRead]
            .filter { $0 >= 0 }
            .map { pollfd(fd: $0, events: Int16(POLLIN | POLLHUP), revents: 0) }
        guard !descriptors.isEmpty else {
            usleep(10_000)
            return
        }
        _ = descriptors.withUnsafeMutableBufferPointer {
            Darwin.poll($0.baseAddress, nfds_t($0.count), 50)
        }
    }

    private static func closeDescriptor(_ descriptor: inout Int32) {
        guard descriptor >= 0 else { return }
        while Darwin.close(descriptor) < 0, errno == EINTR {}
        descriptor = -1
    }
}

protocol HomebrewProcessExecuting: Sendable {
    func execute(
        specification: HomebrewProcessSpecification,
        environment: [String: String]
    ) async throws -> Data
    func execute(
        specification: HomebrewProcessSpecification,
        environment: [String: String],
        beforeSpawn: @escaping @Sendable () throws -> Void
    ) async throws -> Data
}

extension HomebrewProcessExecuting {
    func execute(
        specification: HomebrewProcessSpecification,
        environment: [String: String],
        beforeSpawn: @escaping @Sendable () throws -> Void
    ) async throws -> Data {
        try beforeSpawn()
        return try await execute(specification: specification, environment: environment)
    }
}

private protocol HomebrewProcessOutputCapturing: HomebrewProcessExecuting {
  func executeCapturing(
    specification: HomebrewProcessSpecification,
    environment: [String: String],
    redactionValues: [String],
    beforeSpawn: (@Sendable () throws -> Void)?
  ) async -> HomebrewOperationOutputCapture
}

private protocol HomebrewProcessLaunchBoundOutputCapturing:
  HomebrewProcessOutputCapturing
{
  func executeCapturing(
    specification: HomebrewProcessSpecification,
    environment: [String: String],
    redactionValues: [String],
    launchObservation: HomebrewGreedyCaskArtifactLaunchObservationRequest,
    beforeSpawn: (@Sendable () throws -> Void)?
  ) async -> HomebrewFixedOperationCaptureResult
}

// Read-only command execution is deliberately a separate capability from the
// containment executor.  The latter is the only mutation boundary; this seam
// shares its process implementation and bounded output behaviour without
// gaining its privilege or package-mutation authority.
package protocol HomebrewReadOnlyCommandExecuting: Sendable {
  func executeCapturing(
    _ command: HomebrewReadOnlyCommand
  ) async -> HomebrewReadOnlyCommandExecution
}

package struct HomebrewReadOnlyCommandExecution: Equatable, Sendable {
  package let capture: HomebrewOperationOutputCapture
  package let exitStatus: UInt64?

  package init(capture: HomebrewOperationOutputCapture, exitStatus: UInt64?) {
    self.capture = capture
    self.exitStatus = exitStatus
  }
}

/// What a signed-in user's read-only command printed, for that user's terminal.
package struct HomebrewLocalReadOutput: Equatable, Sendable {
  package let stdout: Data
  package let exitStatus: Int32

  package init(stdout: Data, exitStatus: Int32) {
    self.stdout = stdout
    self.exitStatus = exitStatus
  }
}

private protocol HomebrewReadOnlyCommandOutputCapturing: HomebrewProcessExecuting {
  func executeLocalRead(
    specification: HomebrewProcessSpecification,
    environment: [String: String],
    beforeSpawn: (@Sendable () throws -> Void)?
  ) async throws -> HomebrewLocalReadOutput

  func executeReadOnlyCommand(
    specification: HomebrewProcessSpecification,
    environment: [String: String],
    beforeSpawn: (@Sendable () throws -> Void)?
  ) async -> HomebrewReadOnlyCommandExecution
}

struct HomebrewSpawnedProcess: Sendable {
    let processIdentifier: pid_t
    var stdoutRead: Int32
    var stderrRead: Int32
    let launchObservation: HomebrewGreedyCaskArtifactObservation?

    init(
        processIdentifier: pid_t,
        stdoutRead: Int32,
        stderrRead: Int32,
        launchObservation: HomebrewGreedyCaskArtifactObservation? = nil
    ) {
        self.processIdentifier = processIdentifier
        self.stdoutRead = stdoutRead
        self.stderrRead = stderrRead
        self.launchObservation = launchObservation
    }
}

protocol HomebrewProcessSpawning: Sendable {
    func spawnHomebrew(
        specification: HomebrewProcessSpecification,
        environment: [String: String]
    ) throws -> HomebrewSpawnedProcess
    func spawnHomebrew(
        specification: HomebrewProcessSpecification,
        environment: [String: String],
        launchObservation: HomebrewGreedyCaskArtifactLaunchObservationRequest?
    ) throws -> HomebrewSpawnedProcess
    func spawnHomebrew(
        specification: HomebrewProcessSpecification,
        environment: [String: String],
        launchObservation: HomebrewGreedyCaskArtifactLaunchObservationRequest?,
        beforeSpawn: (@Sendable () throws -> Void)?
    ) throws -> HomebrewSpawnedProcess
}

extension HomebrewProcessSpawning {
    func spawnHomebrew(
        specification: HomebrewProcessSpecification,
        environment: [String: String],
        launchObservation: HomebrewGreedyCaskArtifactLaunchObservationRequest?,
        beforeSpawn: (@Sendable () throws -> Void)?
    ) throws -> HomebrewSpawnedProcess {
        try beforeSpawn?()
        return try spawnHomebrew(
            specification: specification, environment: environment, launchObservation: launchObservation
        )
    }

    func spawnHomebrew(
        specification: HomebrewProcessSpecification,
        environment: [String: String],
        launchObservation _: HomebrewGreedyCaskArtifactLaunchObservationRequest?
    ) throws -> HomebrewSpawnedProcess {
        // Existing spawners do not claim launch-bound observation support.
        try spawnHomebrew(specification: specification, environment: environment)
    }
}

struct FixedHomebrewProcessSpawner: HomebrewProcessSpawning {
    // Tests use this seam to mutate after all spawn setup but before the
    // witness pre-image. Production always uses the no-op default.
    let beforeLaunchObservation: @Sendable () -> Void
    private let executablePath: String

    init(
        executablePath: String = HomebrewProcessSpecification.executablePath,
        beforeLaunchObservation: @escaping @Sendable () -> Void = {}
    ) {
        self.executablePath = executablePath
        self.beforeLaunchObservation = beforeLaunchObservation
    }

    func spawnHomebrew(
        specification: HomebrewProcessSpecification,
        environment: [String: String]
    ) throws -> HomebrewSpawnedProcess {
        try spawnHomebrew(specification: specification, environment: environment, launchObservation: nil)
    }

    func spawnHomebrew(
        specification: HomebrewProcessSpecification,
        environment: [String: String],
        launchObservation: HomebrewGreedyCaskArtifactLaunchObservationRequest?
    ) throws -> HomebrewSpawnedProcess {
        try spawnHomebrew(
            specification: specification, environment: environment, launchObservation: launchObservation, beforeSpawn: nil
        )
    }

    func spawnHomebrew(
        specification: HomebrewProcessSpecification,
        environment: [String: String],
        launchObservation: HomebrewGreedyCaskArtifactLaunchObservationRequest?,
        beforeSpawn: (@Sendable () throws -> Void)?
    ) throws -> HomebrewSpawnedProcess {
        var descriptors = try HomebrewPipeDescriptors.open()
        defer { descriptors.closeAll() }

        var fileActions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&fileActions) == 0 else {
            throw MacOSHomebrewProcessError.launchFailed
        }
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        guard posix_spawn_file_actions_addclose(&fileActions, descriptors.stdoutRead) == 0,
              posix_spawn_file_actions_addclose(&fileActions, descriptors.stderrRead) == 0,
              posix_spawn_file_actions_adddup2(
                  &fileActions,
                  descriptors.stdoutWrite,
                  STDOUT_FILENO
              ) == 0,
              posix_spawn_file_actions_adddup2(
                  &fileActions,
                  descriptors.stderrWrite,
                  STDERR_FILENO
              ) == 0,
              posix_spawn_file_actions_addclose(&fileActions, descriptors.stdoutWrite) == 0,
              posix_spawn_file_actions_addclose(&fileActions, descriptors.stderrWrite) == 0,
              posix_spawn_file_actions_addopen(
                  &fileActions,
                  STDIN_FILENO,
                  "/dev/null",
                  O_RDONLY,
                  0
              ) == 0
        else {
            throw MacOSHomebrewProcessError.launchFailed
        }

        var processIdentifier: pid_t = 0
        let arguments = [executablePath] + specification.arguments
    let environmentVariables =
      environment
            .map { "\($0.key)=\($0.value)" }
            .sorted()
        let spawnResult = try HomebrewSpawnAttributes.withConfigured { attributes in
            try withMutableCStringArray(arguments) { argumentPointers in
                try withMutableCStringArray(environmentVariables) { environmentPointers in
                    // All setup and callbacks precede the final grant check.
                    beforeLaunchObservation()
                    let preObservation = launchObservation?.observe()
                    try beforeSpawn?()
                    // Grant callbacks can read the trust store, so run them
                    // before taking the final policy lock, never inside it.
                    let result = try specification.withLaunchPolicy {
                        posix_spawn(
                            &processIdentifier,
                            executablePath,
                            &fileActions,
                            &attributes,
                            argumentPointers,
                            environmentPointers
                        )
                    }
                    return (result, preObservation)
                }
            }
        }
        guard spawnResult.0 == 0 else {
            throw MacOSHomebrewProcessError.launchFailed
        }

        closeDescriptor(&descriptors.stdoutWrite)
        closeDescriptor(&descriptors.stderrWrite)
        let spawned = HomebrewSpawnedProcess(
            processIdentifier: processIdentifier,
            stdoutRead: descriptors.stdoutRead,
            stderrRead: descriptors.stderrRead,
            launchObservation: spawnResult.1
        )
        descriptors.stdoutRead = -1
        descriptors.stderrRead = -1
        return spawned
    }

    private func closeDescriptor(_ descriptor: inout Int32) {
        guard descriptor >= 0 else { return }
        _ = Darwin.close(descriptor)
        descriptor = -1
    }

    private func withMutableCStringArray<Result>(
        _ strings: [String],
        body: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) throws -> Result
    ) rethrows -> Result {
        let pointers = strings.map { strdup($0) }
        defer { pointers.forEach { free($0) } }
        var terminated = pointers + [nil]
        return try terminated.withUnsafeMutableBufferPointer { try body($0.baseAddress!) }
    }
}

public struct MacOSHomebrewProcessRunner: HomebrewLocalUpdateRunning, HomebrewCommandRunning, HomebrewDependencyCommandRunning, Sendable {
    private let executor: any HomebrewProcessExecuting
    private let tapRepositoryConfiguration: TapRepositoryConfiguration
    private let makeTapExecutionHome: @Sendable () throws -> TapExecutionHome
    private let managedConfiguration: any HomebrewManagedConfigurationReading
    fileprivate let launchConfigurationStore: DarwinHomebrewConfigurationStore
    private let localUpdateService: @Sendable () throws -> HomebrewLocalUpdateServiceAccount
    fileprivate let makePackageExecutionHome: @Sendable () throws -> HomebrewPackageExecutionHome
    /// Where every package brew child's network may go (owner decision P6).
    let networkBoundary: any HomebrewNetworkBoundaryResolving
    /// The directory holding mirror boundary scopes; nil means
    /// `homebrew-mirror` under the service-account home.
    private let mirrorBoundaryRoot: String?
    /// The brew.env files and the prefix bin/brew would load them from, which
    /// a mirror boundary checks before every brew run.
    private let brewEnvironment: HomebrewMirrorBrewEnvironmentCheck
    private let readSystemProxies: @Sendable () -> [String: Any]

    public init() {
        executor = POSIXHomebrewProcessExecutor()
        tapRepositoryConfiguration = TapRepositoryConfiguration()
        makeTapExecutionHome = { try TapExecutionHome() }
        managedConfiguration = DarwinHomebrewConfigurationStore()
        launchConfigurationStore = DarwinHomebrewConfigurationStore()
        localUpdateService = Self.productionLocalUpdateService
        makePackageExecutionHome = { try HomebrewPackageExecutionHome() }
        // The daemon's durable assignment state, the store mirror admission
        // converges, so every production runner is confined while a mirror
        // assignment is retained.
        networkBoundary = StoredHomebrewNetworkBoundary(store: DarwinHomebrewMirrorAssignmentStore())
        mirrorBoundaryRoot = nil
        readSystemProxies = HomebrewSystemProxy.readSettings
        brewEnvironment = HomebrewMirrorBrewEnvironmentCheck(
            reporter: DarwinHomebrewBrewEnvironmentRefusalReporter()
        )
    }

    init(
        executor: any HomebrewProcessExecuting,
        tapRepositoryConfiguration: TapRepositoryConfiguration = TapRepositoryConfiguration(),
        makeTapExecutionHome: @escaping @Sendable () throws -> TapExecutionHome = {
            try TapExecutionHome()
        },
        makePackageExecutionHome: @escaping @Sendable () throws -> HomebrewPackageExecutionHome = {
            try HomebrewPackageExecutionHome()
        },
        networkBoundary: any HomebrewNetworkBoundaryResolving = NoHomebrewMirrorNetworkBoundary(),
        mirrorBoundaryRoot: String? = nil,
        tapManagedConfiguration: any HomebrewManagedConfigurationReading = NoHomebrewManagedConfiguration(),
        launchConfigurationStore: DarwinHomebrewConfigurationStore = DarwinHomebrewConfigurationStore(),
        localUpdateService: (@Sendable () throws -> HomebrewLocalUpdateServiceAccount)? = nil,
        readSystemProxies: @escaping @Sendable () -> [String: Any] = { [:] },
        brewEnvironment: HomebrewMirrorBrewEnvironmentCheck = HomebrewMirrorBrewEnvironmentCheck(
            reporter: DarwinHomebrewBrewEnvironmentRefusalReporter()
        )
    ) {
        self.executor = executor
        self.tapRepositoryConfiguration = tapRepositoryConfiguration
        self.makeTapExecutionHome = makeTapExecutionHome
        managedConfiguration = tapManagedConfiguration
        self.launchConfigurationStore = launchConfigurationStore
        self.localUpdateService = localUpdateService ?? Self.productionLocalUpdateService
        self.makePackageExecutionHome = makePackageExecutionHome
        self.networkBoundary = networkBoundary
        self.mirrorBoundaryRoot = mirrorBoundaryRoot
        self.readSystemProxies = readSystemProxies
        self.brewEnvironment = brewEnvironment
    }

    /// The boundary and environment overlay for one brew child. Only the
    /// public path can add a proxy from macOS or verified Brew Configuration.
    /// A mirror overlay is merged last, over the managed
    /// configuration, any secret binding and the protected baseline, so none
    /// of them can replace a boundary value. Merging last cannot stop a Homebrew name the overlay
    /// does not set from moving Homebrew off the mirror, so under a mirror the
    /// child's environment before the overlay (`childEnvironment`) must also
    /// carry only permitted Homebrew names, and an install or upgrade no
    /// attestation demand. An unusable boundary throws, and the child is
    /// never spawned.
    fileprivate struct BoundaryEnvironment {
        let boundary: HomebrewNetworkBoundary
        let environment: [String: String]
        var managedProxyApplied = false
    }

    fileprivate func networkBoundaryEnvironment(
        serviceHomeDirectory: String,
        childEnvironment: [String: String],
        protectedNames: Set<String>,
        operation: HomebrewPolicyOperationV1? = nil,
        expectedBoundary: HomebrewNetworkBoundary? = nil,
        managedProxy: BrewConfigurationProxyV3? = nil
    ) throws -> BoundaryEnvironment {
        let boundary = networkBoundary.resolve()
        if let expectedBoundary, boundary != expectedBoundary {
            throw MacOSHomebrewProcessError.launchFailed
        }
        let names = HomebrewSystemProxy.names
        // Check names, not values. Endpoint secret bindings must not supply
        // proxy credentials or override routing, including under a mirror.
        guard !childEnvironment.keys.contains(where: { names.contains($0.lowercased()) }) else {
            throw MacOSHomebrewProcessError.launchFailed
        }
        switch boundary {
        case .publicDefault:
            if let managedProxy {
                guard brewEnvironment.allowsProxyDefault(childEnvironment: childEnvironment, proxyNames: names)
                else { throw MacOSHomebrewProcessError.launchFailed }
                var overlay: [String: String] = [:]
                for (key, value) in HomebrewConfigurationCodec.proxyFields(managedProxy) { overlay[key] = value }
                return .init(boundary: boundary, environment: overlay, managedProxyApplied: true)
            }
            let proxy = HomebrewSystemProxy.environment(settings: readSystemProxies())
            guard !proxy.isEmpty, brewEnvironment.allowsProxyDefault(
                childEnvironment: childEnvironment, proxyNames: names
            ) else { return .init(boundary: boundary, environment: [:]) }
            return .init(boundary: boundary, environment: proxy)
        case .unavailable:
            throw MacOSHomebrewProcessError.launchFailed
        case .mirror(let mirror):
            guard HomebrewMirrorNetworkBoundary.confines(
                childEnvironment: childEnvironment, protectedNames: protectedNames, operation: operation
            ) else { throw MacOSHomebrewProcessError.launchFailed }
            // bin/brew loads brew.env files after the environment, so a HOMEBREW_
            // line in one would replace the boundary: check them, and that
            // bin/brew loads no other prefix's, before launch.
            guard brewEnvironment.refusal(
                childEnvironment: childEnvironment, protectedNames: protectedNames
            ) == nil else { throw MacOSHomebrewProcessError.launchFailed }
            let root = mirrorBoundaryRoot
                ?? serviceHomeDirectory + "/" + HomebrewMirrorBoundaryDirectory.defaultName
            return .init(boundary: boundary, environment: try HomebrewMirrorBoundaryDirectory(rootPath: root).establish(mirror))
        }
    }

    public func run(_ command: HomebrewCommand) async throws -> HomebrewCommandOutput {
        if case .formulaMetadata(let identities) = command {
            let references = identities.map {
                HomebrewPackageReferenceV1(kind: .formula, identity: $0)
            }
            guard !references.isEmpty,
                  (try? canonicalizeHomebrewPackageReferencesV1(references)) == references
            else {
                throw MacOSHomebrewProcessError.launchFailed
            }
        }
        let stdout = try await execute(
            specification: HomebrewProcessSpecification(command: command)
        )
        return HomebrewCommandOutput(stdout: stdout)
    }

    public func collectGreedyOutdated() async throws -> HomebrewCommandOutput {
        let stdout = try await execute(
            specification: HomebrewProcessSpecification(greedyOutdated: ())
        )
        return HomebrewCommandOutput(stdout: stdout)
    }

    public func dependencies(
        for formula: String, observation: HomebrewDependencyObservation
    ) async throws -> HomebrewCommandOutput {
        let stdout = try await execute(specification: HomebrewProcessSpecification(
            dependencyObservationFor: formula, installedOnly: observation == .installed
        ))
        return HomebrewCommandOutput(stdout: stdout)
    }

    public func dependencies(
        forEach formulae: [String], observation: HomebrewDependencyObservation
    ) async throws -> HomebrewCommandOutput {
        let stdout = try await execute(specification: HomebrewProcessSpecification(
            dependencyObservationForEach: formulae, installedOnly: observation == .installed
        ))
        return HomebrewCommandOutput(stdout: stdout)
    }

    func execute(
        specification: HomebrewProcessSpecification,
        expectedBoundary: HomebrewNetworkBoundary? = nil,
        ceiling: HomebrewVersionCeiling? = nil
    ) async throws -> Data {
        let context = try CurrentMacOSHost.context()
        try MacOSHostSupport.validate(
            effectiveUserID: context.effectiveUserID,
            architecture: context.architecture,
            operatingSystemMajor: context.operatingSystemMajor
        )
        let executionHome = try makePackageExecutionHome()
        let protectedEnvironment = HomebrewProcessEnvironment.packageExecutionProtected(
            accountName: context.accountName,
            serviceHomeDirectory: context.homeDirectory,
            executionHomeDirectory: executionHome.path,
            temporaryDirectory: context.temporaryDirectory
        )
        let configuration = try launchConfigurationStore.launchConfiguration(over: protectedEnvironment)
        var environment = configuration.environment
        environment.merge(protectedEnvironment) { _, protected in protected }
        let overlay = try networkBoundaryEnvironment(
            serviceHomeDirectory: context.homeDirectory,
            childEnvironment: environment,
            protectedNames: Set(protectedEnvironment.keys),
            expectedBoundary: expectedBoundary, managedProxy: configuration.proxy
        )
        environment.merge(overlay.environment) { _, boundary in boundary }
        try executionHome.validateImmediatelyBeforeSpawn()
        var specification = specification
        if let ceiling {
            let verifyProxy = managedProxyPrecondition(applied: overlay.managedProxyApplied, environment: environment)
            try environment.merge(ceiling.protectedEnvironment) { current, required in
                guard current == required else { throw MacOSHomebrewProcessError.launchFailed }
                return required
            }
            let check = try await ceilingPrecondition(
                ceiling, environment: environment, protectedNames: Set(protectedEnvironment.keys),
                boundary: overlay.boundary, prior: verifyProxy
            )
            try executionHome.validateImmediatelyBeforeSpawn()
            if specification.launchGuard != nil {
                specification.lockedLaunchCheck = lockedLaunchCheck(
                    home: executionHome, overlay: overlay, environment: environment,
                    protectedNames: Set(protectedEnvironment.keys).union(ceiling.protectedEnvironment.keys), checkFiles: true
                )
            }
            return try await executor.execute(specification: specification, environment: environment, beforeSpawn: check)
        }
        if specification.launchGuard != nil {
            specification.lockedLaunchCheck = lockedLaunchCheck(
                home: executionHome, overlay: overlay, environment: environment, protectedNames: Set(protectedEnvironment.keys)
            )
        }
        if let verifyProxy = managedProxyPrecondition(applied: overlay.managedProxyApplied, environment: environment) {
            return try await executor.execute(specification: specification, environment: environment, beforeSpawn: verifyProxy)
        }
        if let expectedBoundary {
            let boundary = networkBoundary
            return try await executor.execute(specification: specification, environment: environment) {
                guard boundary.resolve() == expectedBoundary else { throw MacOSHomebrewProcessError.launchFailed }
            }
        }
        return try await executor.execute(specification: specification, environment: environment)
    }

    /// Only local checks may run with publication excluded. In particular,
    /// never call the mirror trust reader from here: it opens the same store.
    fileprivate func lockedLaunchCheck(
        home: HomebrewPackageExecutionHome, overlay: BoundaryEnvironment, environment: [String: String],
        protectedNames: Set<String>, checkFiles: Bool = false
    ) -> @Sendable () throws -> Void {
        let verifyProxy = managedProxyPrecondition(applied: overlay.managedProxyApplied, environment: environment)
        return { [networkBoundary, brewEnvironment] in
            try Task.checkCancellation()
            try home.validateImmediatelyBeforeSpawn()
            guard networkBoundary.resolve() == overlay.boundary else { throw MacOSHomebrewProcessError.launchFailed }
            if checkFiles || overlay.boundary != .publicDefault {
                guard brewEnvironment.refusal(childEnvironment: environment, protectedNames: protectedNames) == nil
                else { throw MacOSHomebrewProcessError.launchFailed }
            }
            try verifyProxy?()
        }
    }

    /// As for mirror bottle admission, use Homebrew's own resolution in the
    /// mutation environment. NO_AUTO_UPDATE keeps the API cache fixed between
    /// the info and mutation children. Reject overrides in brew.env as well.
    fileprivate func ceilingPrecondition(
        _ ceiling: HomebrewVersionCeiling, environment: [String: String], protectedNames: Set<String>,
        boundary: HomebrewNetworkBoundary, prior: (@Sendable () throws -> Void)?
    ) async throws -> @Sendable () throws -> Void {
        let names = protectedNames.union(ceiling.protectedEnvironment.keys)
        let check: @Sendable () throws -> Void = { [networkBoundary, brewEnvironment] in
            try prior?()
            guard networkBoundary.resolve() == boundary,
                  environment["HOMEBREW_NO_AUTO_UPDATE"] == "1",
                  HomebrewMirrorNetworkBoundary.confines(
                    childEnvironment: environment, protectedNames: names, operation: nil
                  ),
                  brewEnvironment.refusal(childEnvironment: environment, protectedNames: names) == nil
            else { throw MacOSHomebrewProcessError.launchFailed }
        }
        // Each child gets an empty HOME. Keep the same service cache, API
        // domain and bottle settings, never the probe's writable home.
        func resolve(_ query: HomebrewProcessSpecification) async throws -> Data {
            let probeHome = try makePackageExecutionHome()
            var probe = environment
            for name in ["HOME", "HOMEBREW_USER_CONFIG_HOME", "XDG_CACHE_HOME", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME"] {
                probe[name] = probeHome.path
            }
            return try await executor.execute(specification: query, environment: probe) { [probe, brewEnvironment] in
                try check()
                try probeHome.validateImmediatelyBeforeSpawn()
                guard brewEnvironment.refusal(childEnvironment: probe, protectedNames: names) == nil else {
                    throw MacOSHomebrewProcessError.launchFailed
                }
            }
        }
        do {
            try ceiling.validate(await resolve(ceiling.query))
            try ceiling.validateCandidate(await resolve(ceiling.candidateQuery))
        } catch {
            // A fleet denial published during a failing probe still takes
            // precedence. Do not describe an obsolete decision as a ban.
            try await ceiling.revalidatePolicy()
            if error is DecodingError { throw HomebrewMutationProcessError.invalidDependencyPlan }
            throw error
        }
        try await ceiling.revalidatePolicy()
        return check
    }

    private static func productionLocalUpdateService() throws -> HomebrewLocalUpdateServiceAccount {
        let context = try CurrentMacOSHost.context()
        try MacOSHostSupport.validate(
            effectiveUserID: context.effectiveUserID, architecture: context.architecture,
            operatingSystemMajor: context.operatingSystemMajor
        )
        let serviceHome = "/private/var/db/brewmdm"
        // The installer writes /var/db/brewmdm in the account record and
        // permits only that Darwin alias or the fixed physical path.
        guard context.accountName == "brewmdm",
              context.homeDirectory == "/var/db/brewmdm" || context.homeDirectory == serviceHome
        else { throw MacOSHomebrewProcessError.unsupportedPlatform }
        return .init(name: context.accountName, homeDirectory: serviceHome)
    }

    /// A user's forwarded `brew update`, run by the local update runner under
    /// the shared containment lease. No request sets service paths, argv or
    /// environment; brew.env may not replace the deny lists or any other
    /// protected setting, and a retained customer mirror refuses the run.
    package func runLocalUpdate(deny: HomebrewLocalUpdateDenyProjection, launchGuard: PolicyLaunchGuard? = nil) async throws {
        let service = try localUpdateService()
        let executionHome = try makePackageExecutionHome()
        var environment = HomebrewProcessEnvironment.localUpdateProtected(
            accountName: service.name, serviceHomeDirectory: service.homeDirectory,
            executionHomeDirectory: executionHome.path, deny: deny
        )
        var protectedNames = Set(environment.keys)
        // The durable reader supplies settings and proxy from one verified
        // snapshot. The settings-only reader cannot supply network policy.
        let configured: [String: String]
        let managedProxy: BrewConfigurationProxyV3?
        if let store = managedConfiguration as? DarwinHomebrewConfigurationStore {
            let snapshot = try store.launchConfiguration(over: [:])
            configured = snapshot.environment
            managedProxy = snapshot.proxy
        } else {
            configured = try managedConfiguration.managedEnvironment()
            managedProxy = nil
        }
        // `runLocalUpdate` runs only on `.publicDefault` (never under a
        // customer mirror), so the full closed managed configuration vocabulary
        // applies, including `HOMEBREW_VERIFY_ATTESTATIONS`. Protect that
        // setting when configured so `brew.env` cannot unset or weaken it.
        let permittedSettings = HomebrewMirrorNetworkBoundary.permittedManagedSettingNames
            .union([HomebrewMirrorNetworkBoundary.attestationsName])
        guard configured.keys.allSatisfy({ permittedSettings.contains($0) }) else {
            throw MacOSHomebrewProcessError.launchFailed
        }
        environment.merge(configured) { protected, _ in protected }
        if configured[HomebrewMirrorNetworkBoundary.attestationsName] != nil {
            protectedNames.insert(HomebrewMirrorNetworkBoundary.attestationsName)
        }
        // Even with no retained mirror, brew.env may replace the native deny
        // lists or other protected settings after exec.
        guard brewEnvironment.refusal(childEnvironment: environment, protectedNames: protectedNames) == nil else {
            throw MacOSHomebrewProcessError.launchFailed
        }
        let boundary = try networkBoundaryEnvironment(
            serviceHomeDirectory: service.homeDirectory, childEnvironment: environment,
            protectedNames: protectedNames, expectedBoundary: .publicDefault, managedProxy: managedProxy
        )
        environment.merge(boundary.environment) { _, boundary in boundary }
        try Task.checkCancellation()
        try executionHome.validateImmediatelyBeforeSpawn()
        // Do not return raw output or use it as package/refresh evidence.
        var specification = HomebrewProcessSpecification(localUpdate: ())
        specification.launchGuard = launchGuard
        if launchGuard != nil {
            specification.lockedLaunchCheck = lockedLaunchCheck(
                home: executionHome, overlay: boundary, environment: environment, protectedNames: protectedNames, checkFiles: true
            )
        }
        if let verifyProxy = managedProxyPrecondition(applied: boundary.managedProxyApplied, environment: environment) {
            _ = try await executor.execute(specification: specification, environment: environment) {
                [brewEnvironment, environment, protectedNames] in
                try Task.checkCancellation()
                try executionHome.validateImmediatelyBeforeSpawn()
                guard brewEnvironment.refusal(childEnvironment: environment, protectedNames: protectedNames) == nil
                else { throw MacOSHomebrewProcessError.launchFailed }
                try verifyProxy()
            }
        } else {
            _ = try await executor.execute(specification: specification, environment: environment)
        }
    }

    func runTap(name: String, remote: String, gitEnvironment: [String: String]) async throws -> Data {
        let specification = try HomebrewProcessSpecification(tapName: name, remote: remote)
        try tapRepositoryConfiguration.validate(tapName: name)
        let context = try CurrentMacOSHost.context()
        try MacOSHostSupport.validate(
            effectiveUserID: context.effectiveUserID,
            architecture: context.architecture,
            operatingSystemMajor: context.operatingSystemMajor
        )
        let tapHome = try makeTapExecutionHome()
        var environment = HomebrewProcessEnvironment.make(
            accountName: context.accountName,
            homeDirectory: tapHome.path,
            temporaryDirectory: context.temporaryDirectory
        )
        // No API refresh or automatic update is needed for the tap clone.
        environment["HOMEBREW_NO_INSTALL_FROM_API"] = "1"
        environment["HOMEBREW_NO_SUDO"] = "1"
        // brew.sh otherwise persists its first developer command to the brew repo.
        environment["HOMEBREW_DEV_CMD_RUN"] = "1"
        // bin/brew keeps HOMEBREW_* across its reset. Only the non-network
        // settings may travel from managed configuration; the tap baseline wins.
        let configured = try managedConfiguration.managedEnvironment().filter {
            HomebrewMirrorNetworkBoundary.permittedManagedSettingNames.contains($0.key)
        }
        environment.merge(configured) { protected, _ in protected }
        // The tap programme re-applies the fixed Git policy after the reset.
        // Do not let the launcher's Git input alter Homebrew's own environment.
        let fixedGitEnvironment = TapOperationExecutor.publicGitEnvironment
        environment.merge(gitEnvironment.filter { fixedGitEnvironment[$0.key] == $0.value }) { protected, _ in
            protected
        }
        try TapGitBoundary.validateBrewEnvironment(environment, locations: .homebrew)
        try tapHome.validateImmediatelyBeforeSpawn()
        return try await executor.execute(
            specification: specification,
            environment: environment
        )
    }
}

package struct MacOSHomebrewFixedOperationExecutor: HomebrewFixedOperationExecuting,
  HomebrewFixedOperationOutputCapturing, HomebrewLaunchBoundFixedOperationCapturing, Sendable
{
    private let runner: MacOSHomebrewProcessRunner
    private var ceiling: HomebrewVersionCeiling?
    private var launchGuard: PolicyLaunchGuard?

    func binding(
        _ guardAtSpawn: PolicyLaunchGuard, revalidatePolicy: (@Sendable () async throws -> Void)? = nil
    ) -> Self {
        var bound = self
        bound.launchGuard = guardAtSpawn
        if let revalidatePolicy { bound.ceiling?.revalidatePolicy = revalidatePolicy }
        return bound
    }

    func admitting(
        plan: HomebrewDependencyPlanV2, ceilings: [VersionCeilingV1],
        revalidatePolicy: @escaping @Sendable () async throws -> Void
    ) async throws -> Self {
        let constraint = try HomebrewVersionCeiling(plan: plan, ceilings: ceilings, revalidatePolicy: revalidatePolicy)
        let metadata = try await runner.execute(specification: constraint.query)
        try constraint.validate(metadata)
        let candidate = try await runner.execute(specification: constraint.candidateQuery)
        try constraint.validateCandidate(candidate)
        var bound = self
        bound.ceiling = constraint
        return bound
    }

    package init() {
        runner = MacOSHomebrewProcessRunner()
    }

    init(processExecutor: any HomebrewProcessExecuting) {
        runner = MacOSHomebrewProcessRunner(executor: processExecutor)
    }

    init(runner: MacOSHomebrewProcessRunner) {
        self.runner = runner
    }

    package func execute(
        operation: HomebrewPolicyOperationV1,
        target: HomebrewPackageReferenceV1
    ) async throws {
        try await execute(
            operation: operation,
            target: target,
            caskUpgradePolicy: nil
        )
    }

    package func execute(
        operation: HomebrewPolicyOperationV1,
        target: HomebrewPackageReferenceV1,
        caskUpgradePolicy: HomebrewCaskUpgradePolicyV1?
    ) async throws {
        guard ceiling?.matches(operation: operation, target: target) != false else {
            throw HomebrewMutationProcessError.invalidDependencyPlan
        }
        let launch = MacOSHomebrewProcessRunner.LaunchTarget(operation: operation, target: target)
        // This path has no remote admission. The launch must not inherit a
        // mirror selected after local or scheduled authorization.
        var specification = try HomebrewProcessSpecification(
            operation: operation, target: target, caskUpgradePolicy: caskUpgradePolicy
        )
        specification.launchGuard = launchGuard
        _ = try await runner.execute(
            specification: specification,
            expectedBoundary: launch.requiresFormulaAdmission ? .publicDefault : nil, ceiling: ceiling
        )
    }

  package func executeCapturing(
    operation: HomebrewPolicyOperationV1,
    target: HomebrewPackageReferenceV1
  ) async -> HomebrewOperationOutputCapture {
    await executeCapturing(
      operation: operation,
      target: target,
      caskUpgradePolicy: nil,
      secretContext: .empty
    )
  }

  package func executeCapturing(
    operation: HomebrewPolicyOperationV1,
    target: HomebrewPackageReferenceV1,
    secretContext: HomebrewEndpointSecretContext
  ) async -> HomebrewOperationOutputCapture {
    await executeCapturing(
      operation: operation,
      target: target,
      caskUpgradePolicy: nil,
      secretContext: secretContext
    )
  }

  package func executeCapturing(
    operation: HomebrewPolicyOperationV1,
    target: HomebrewPackageReferenceV1,
    caskUpgradePolicy: HomebrewCaskUpgradePolicyV1?
  ) async -> HomebrewOperationOutputCapture {
    await executeCapturing(
      operation: operation,
      target: target,
      caskUpgradePolicy: caskUpgradePolicy,
      secretContext: .empty
    )
  }

  package func executeCapturing(
    operation: HomebrewPolicyOperationV1,
    target: HomebrewPackageReferenceV1,
    caskUpgradePolicy: HomebrewCaskUpgradePolicyV1?,
    secretContext: HomebrewEndpointSecretContext
  ) async -> HomebrewOperationOutputCapture {
    var specification: HomebrewProcessSpecification
    do {
      specification = try HomebrewProcessSpecification(
        operation: operation,
        target: target,
        caskUpgradePolicy: caskUpgradePolicy
      )
      specification.launchGuard = launchGuard
      specification.mirrorGrant = secretContext.mirrorAdmission
      let context = try CurrentMacOSHost.context()
      try MacOSHostSupport.validate(
        effectiveUserID: context.effectiveUserID,
        architecture: context.architecture,
        operatingSystemMajor: context.operatingSystemMajor
      )
      let executionHome = try runner.makePackageExecutionHome()
      let protectedEnvironment = HomebrewProcessEnvironment.packageExecutionProtected(
        accountName: context.accountName,
        serviceHomeDirectory: context.homeDirectory,
        executionHomeDirectory: executionHome.path,
        temporaryDirectory: context.temporaryDirectory
      )
      let configuration = try runner.launchConfigurationStore.launchConfiguration(over: protectedEnvironment)
      var environment = configuration.environment
      environment.merge(secretContext.environment) { _, secret in secret }
      environment.merge(protectedEnvironment) { _, protected in protected }
      let overlay = try runner.launchBoundaryEnvironment(
        serviceHomeDirectory: context.homeDirectory, secretContext: secretContext,
        childEnvironment: environment, protectedNames: Set(protectedEnvironment.keys),
        launchTarget: .init(operation: operation, target: target), managedProxy: configuration.proxy
      )
      environment.merge(overlay.environment) { _, boundary in boundary }
      try executionHome.validateImmediatelyBeforeSpawn()
      guard let capturing = runner.outputCapturingExecutor else {
        var output = HomebrewSafeOutputAccumulator()
        return output.complete(error: .launchFailed)
      }
      var check = runner.formulaLaunchPrecondition(
        secretContext: secretContext, launchTarget: .init(operation: operation, target: target),
        verifyProxy: runner.managedProxyPrecondition(applied: overlay.managedProxyApplied, environment: environment)
      )
      if let ceiling {
        // A metadata probe must never inherit secrets staged for the mutation.
        let coordinates = secretContext.mirrorAdmission?.boundary.admissionEnvironment ?? [:]
        guard ceiling.matches(operation: operation, target: target), secretContext.environment == coordinates else {
          throw HomebrewMutationProcessError.invalidDependencyPlan
        }
        try environment.merge(ceiling.protectedEnvironment) { current, required in
          guard current == required else { throw MacOSHomebrewProcessError.launchFailed }
          return required
        }
        check = try await runner.ceilingPrecondition(
          ceiling, environment: environment, protectedNames: Set(protectedEnvironment.keys),
          boundary: overlay.boundary, prior: check
        )
        try executionHome.validateImmediatelyBeforeSpawn()
      }
      if launchGuard != nil {
        var protectedNames = Set(protectedEnvironment.keys)
        if let ceiling { protectedNames.formUnion(ceiling.protectedEnvironment.keys) }
        specification.lockedLaunchCheck = runner.lockedLaunchCheck(
          home: executionHome, overlay: overlay, environment: environment, protectedNames: protectedNames, checkFiles: ceiling != nil
        )
      }
      return await capturing.executeCapturing(
        specification: specification, environment: environment,
        redactionValues: secretContext.redactionValues, beforeSpawn: check
      )
    } catch HomebrewMutationProcessError.invalidDependencyPlan {
      return .init(policyRefusal: .memberDenied)
    } catch is PolicyLaunchGuard.Refusal {
      return .init(policyRefusal: .stale)
    } catch let refusal as HomebrewMirrorLaunchRefusal {
      return .init(mirrorRefusal: refusal)
    } catch {
      var output = HomebrewSafeOutputAccumulator()
      return output.complete(error: .launchFailed)
    }
  }

  package func executeCapturing(
    operation: HomebrewPolicyOperationV1,
    target: HomebrewPackageReferenceV1,
    caskUpgradePolicy: HomebrewCaskUpgradePolicyV1?,
    secretContext: HomebrewEndpointSecretContext,
    launchObservation: HomebrewGreedyCaskArtifactLaunchObservationRequest?
  ) async -> HomebrewFixedOperationCaptureResult {
    guard let launchObservation else {
      return .init(
        capture: await executeCapturing(
          operation: operation, target: target, caskUpgradePolicy: caskUpgradePolicy,
          secretContext: secretContext
        ),
        greedyCaskArtifactWitness: .notRequired
      )
    }
    var specification: HomebrewProcessSpecification
    do {
      guard ceiling == nil else { throw HomebrewMutationProcessError.invalidDependencyPlan }
      specification = try HomebrewProcessSpecification(
        operation: operation, target: target, caskUpgradePolicy: caskUpgradePolicy
      )
      specification.launchGuard = launchGuard
      specification.mirrorGrant = secretContext.mirrorAdmission
      let context = try CurrentMacOSHost.context()
      try MacOSHostSupport.validate(
        effectiveUserID: context.effectiveUserID, architecture: context.architecture,
        operatingSystemMajor: context.operatingSystemMajor
      )
      let executionHome = try runner.makePackageExecutionHome()
      let protectedEnvironment = HomebrewProcessEnvironment.packageExecutionProtected(
        accountName: context.accountName, serviceHomeDirectory: context.homeDirectory,
        executionHomeDirectory: executionHome.path, temporaryDirectory: context.temporaryDirectory
      )
      let configuration = try runner.launchConfigurationStore.launchConfiguration(over: protectedEnvironment)
      var environment = configuration.environment
      environment.merge(secretContext.environment) { _, secret in secret }
      environment.merge(protectedEnvironment) { _, protected in protected }
      let overlay = try runner.launchBoundaryEnvironment(
        serviceHomeDirectory: context.homeDirectory, secretContext: secretContext,
        childEnvironment: environment, protectedNames: Set(protectedEnvironment.keys),
        launchTarget: .init(operation: operation, target: target), managedProxy: configuration.proxy
      )
      environment.merge(overlay.environment) { _, boundary in boundary }
      try executionHome.validateImmediatelyBeforeSpawn()
      guard let capturing = runner.launchBoundOutputCapturingExecutor else {
        var output = HomebrewSafeOutputAccumulator()
        return .init(capture: output.complete(error: .launchFailed), greedyCaskArtifactWitness: .unavailable)
      }
      if launchGuard != nil {
        specification.lockedLaunchCheck = runner.lockedLaunchCheck(
          home: executionHome, overlay: overlay, environment: environment, protectedNames: Set(protectedEnvironment.keys)
        )
      }
      return await capturing.executeCapturing(
        specification: specification, environment: environment,
        redactionValues: secretContext.redactionValues, launchObservation: launchObservation,
        beforeSpawn: runner.formulaLaunchPrecondition(
          secretContext: secretContext, launchTarget: .init(operation: operation, target: target),
          verifyProxy: runner.managedProxyPrecondition(applied: overlay.managedProxyApplied, environment: environment)
        )
      )
    } catch let refusal as HomebrewMirrorLaunchRefusal {
      return .init(capture: .init(mirrorRefusal: refusal), greedyCaskArtifactWitness: .unavailable)
    } catch {
      var output = HomebrewSafeOutputAccumulator()
      return .init(capture: output.complete(error: .launchFailed), greedyCaskArtifactWitness: .unavailable)
    }
  }
}

package struct MacOSHomebrewReadOnlyCommandExecutor: HomebrewReadOnlyCommandExecuting,
  Sendable
{
  private let runner: MacOSHomebrewProcessRunner
  /// The child's HOME; nil means the service account's.
  private let homeDirectory: String?

  package init() {
    runner = MacOSHomebrewProcessRunner()
    homeDirectory = nil
  }

  init(processExecutor: any HomebrewProcessExecuting) {
    runner = MacOSHomebrewProcessRunner(executor: processExecutor)
    homeDirectory = nil
  }

  init(runner: MacOSHomebrewProcessRunner, homeDirectory: String? = nil) {
    self.runner = runner
    self.homeDirectory = homeDirectory
  }

  package func executeCapturing(
    _ command: HomebrewReadOnlyCommand
  ) async -> HomebrewReadOnlyCommandExecution {
    do {
      let launch = try prepareLaunch()
      guard let capturing = runner.readOnlyCommandCapturingExecutor else {
        throw MacOSHomebrewProcessError.launchFailed
      }
      return await capturing.executeReadOnlyCommand(
        specification: HomebrewProcessSpecification(readOnlyCommand: command),
        environment: launch.environment, beforeSpawn: launch.beforeSpawn
      )
    } catch {
      var output = HomebrewSafeOutputAccumulator()
      return HomebrewReadOnlyCommandExecution(
        capture: output.complete(error: .launchFailed),
        exitStatus: nil
      )
    }
  }

  /// Answers a signed-in user's read-only command in the same service-account
  /// environment and network boundary as a remote one, returning what it printed.
  package func executeLocalRead(arguments: [String]) async throws -> HomebrewLocalReadOutput {
    let launch = try prepareLaunch()
    guard let capturing = runner.readOnlyCommandCapturingExecutor else {
      throw MacOSHomebrewProcessError.launchFailed
    }
    return try await capturing.executeLocalRead(
      specification: HomebrewProcessSpecification(localRead: arguments),
      environment: launch.environment, beforeSpawn: launch.beforeSpawn
    )
  }

  private struct Launch {
    let environment: [String: String]
    let beforeSpawn: (@Sendable () throws -> Void)?
  }

  private func prepareLaunch() throws -> Launch {
    let context = try CurrentMacOSHost.context()
    try MacOSHostSupport.validate(
      effectiveUserID: context.effectiveUserID,
      architecture: context.architecture,
      operatingSystemMajor: context.operatingSystemMajor
    )
    let baseline = HomebrewProcessEnvironment.make(
      accountName: context.accountName,
      homeDirectory: homeDirectory ?? context.homeDirectory,
      temporaryDirectory: context.temporaryDirectory
    )
    let configuration = try runner.launchConfigurationStore.launchConfiguration(over: baseline)
    var environment = configuration.environment
    let overlay = try runner.networkBoundaryEnvironment(
      serviceHomeDirectory: context.homeDirectory,
      childEnvironment: environment,
      protectedNames: Set(baseline.keys), managedProxy: configuration.proxy
    )
    environment.merge(overlay.environment) { _, boundary in boundary }
    return Launch(
      environment: environment,
      beforeSpawn: runner.managedProxyPrecondition(applied: overlay.managedProxyApplied, environment: environment)
    )
  }
}

extension MacOSHomebrewProcessRunner {
  fileprivate struct LaunchTarget: Sendable {
    let operation: HomebrewPolicyOperationV1
    let target: HomebrewPackageReferenceV1

    var requiresFormulaAdmission: Bool {
      target.kind == .formula && (operation == .install || operation == .upgrade)
    }
  }

  /// The boundary overlay for a launch. The admitted assignment must still
  /// be retained, even if a newer assignment uses the same coordinates.
  fileprivate func launchBoundaryEnvironment(
    serviceHomeDirectory: String,
    secretContext: HomebrewEndpointSecretContext,
    childEnvironment: [String: String],
    protectedNames: Set<String>,
    launchTarget: LaunchTarget,
    managedProxy: BrewConfigurationProxyV3?
  ) throws -> BoundaryEnvironment {
    let operation = launchTarget.operation
    let expectedBoundary: HomebrewNetworkBoundary?
    if let admission = secretContext.mirrorAdmission {
      try admission.revalidate(operation: operation, target: launchTarget.target)
      expectedBoundary = .mirror(admission.boundary)
      guard networkBoundary.resolve() == .mirror(admission.boundary) else { throw HomebrewMirrorLaunchRefusal.refused }
    } else if launchTarget.requiresFormulaAdmission {
      // A formula without mirror admission can launch only on the public path.
      guard networkBoundary.resolve() == .publicDefault else { throw HomebrewMirrorLaunchRefusal.unavailable }
      expectedBoundary = .publicDefault
    } else {
      expectedBoundary = nil
    }
    let resolved = try networkBoundaryEnvironment(
      serviceHomeDirectory: serviceHomeDirectory,
      childEnvironment: childEnvironment,
      protectedNames: protectedNames,
      operation: operation,
      expectedBoundary: expectedBoundary, managedProxy: managedProxy
    )
    guard HomebrewMirrorNetworkBoundary.launchEnvironment(
      secretContext.environment, agreesWith: resolved.boundary
    ) else { throw MacOSHomebrewProcessError.launchFailed }
    return resolved
  }

  fileprivate func managedProxyPrecondition(
    applied: Bool, environment: [String: String]
  ) -> (@Sendable () throws -> Void)? {
    guard applied else { return nil }
    let boundary = networkBoundary
    let files = brewEnvironment
    return {
      guard boundary.resolve() == .publicDefault,
            files.allowsProxyDefault(childEnvironment: environment, proxyNames: HomebrewSystemProxy.names)
      else { throw MacOSHomebrewProcessError.launchFailed }
    }
  }

  fileprivate func formulaLaunchPrecondition(
    secretContext: HomebrewEndpointSecretContext,
    launchTarget: LaunchTarget,
    verifyProxy: (@Sendable () throws -> Void)?
  ) -> (@Sendable () throws -> Void)? {
    guard launchTarget.requiresFormulaAdmission else { return verifyProxy }
    let admission = secretContext.mirrorAdmission
    let networkBoundary = self.networkBoundary
    return {
      let current = networkBoundary.resolve()
      if let admission {
        guard current == .mirror(admission.boundary) else { throw HomebrewMirrorLaunchRefusal.refused }
        try admission.revalidate(operation: launchTarget.operation, target: launchTarget.target)
      } else {
        guard current == .publicDefault else { throw HomebrewMirrorLaunchRefusal.unavailable }
        try verifyProxy?()
      }
    }
  }

  fileprivate var outputCapturingExecutor: (any HomebrewProcessOutputCapturing)? {
    executor as? any HomebrewProcessOutputCapturing
  }

  fileprivate var readOnlyCommandCapturingExecutor:
    (any HomebrewReadOnlyCommandOutputCapturing)?
  {
    executor as? any HomebrewReadOnlyCommandOutputCapturing
  }

  fileprivate var launchBoundOutputCapturingExecutor:
    (any HomebrewProcessLaunchBoundOutputCapturing)?
  {
    executor as? any HomebrewProcessLaunchBoundOutputCapturing
  }
}

package struct MacOSHomebrewDependencyPlanPredictor: HomebrewDependencyPlanPredicting,
    Sendable
{
    private let runner: MacOSHomebrewProcessRunner

    package init() {
        runner = MacOSHomebrewProcessRunner()
    }

    init(processExecutor: any HomebrewProcessExecuting) {
        runner = MacOSHomebrewProcessRunner(executor: processExecutor)
    }

    init(runner: MacOSHomebrewProcessRunner) {
        self.runner = runner
    }

    package func predict(
        operation: HomebrewPolicyOperationV1,
        target: HomebrewPackageReferenceV1
    ) async throws -> HomebrewDependencyPlanV2 {
        switch operation {
        case .install:
            // Cask install remains deliberately unsupported: Homebrew has no
            // typed, execution-binding cask dependency plan, and execution
            // recomputes dependencies. Never substitute --ignore-dependencies.
            guard target.kind == .formula else {
                throw HomebrewMutationProcessError.invalidDependencyPlan
            }
            let output = try await runner.execute(
                specification: HomebrewProcessSpecification(dependencyPlanFor: target)
            )
            return try HomebrewDependencyPlanOutput.decode(
                output,
                operation: operation,
                target: target
            )
        case .upgrade:
            // Casks may affect dependencies, but this product has no typed,
            // execution-binding cask dependency query. Keep the plan
            // target-only rather than inventing one; the coordinator evaluates
            // every post-state change outside that plan as admitted divergence
            // or a containment breach, never as contained execution.
            if target.kind == .cask {
                return HomebrewDependencyPlanV2(
                    operation: operation,
                    target: target,
                    references: try canonicalizeHomebrewPackageReferencesV1([target])
                )
            }
            let output = try await runner.execute(
                specification: HomebrewProcessSpecification(dependencyPlanFor: target)
            )
            return try HomebrewDependencyPlanOutput.decode(
                output,
                operation: operation,
                target: target
            )
        case .uninstall:
            return HomebrewDependencyPlanV2(
                operation: operation,
                target: target,
                references: try canonicalizeHomebrewPackageReferencesV1([target])
            )
        case .tapAdd:
            throw HomebrewMutationProcessError.unsupportedOperation
        }
    }
}

struct POSIXHomebrewProcessExecutor: HomebrewProcessOutputCapturing,
  HomebrewProcessLaunchBoundOutputCapturing, HomebrewReadOnlyCommandOutputCapturing
{
    private let spawner: any HomebrewProcessSpawning

    init() {
        spawner = FixedHomebrewProcessSpawner()
    }

    init(spawner: any HomebrewProcessSpawning) {
        self.spawner = spawner
    }

    func execute(
        specification: HomebrewProcessSpecification,
        environment: [String: String]
    ) async throws -> Data {
        try await execute(specification: specification, environment: environment, beforeSpawn: {})
    }

    func execute(
        specification: HomebrewProcessSpecification,
        environment: [String: String],
        beforeSpawn: @escaping @Sendable () throws -> Void
    ) async throws -> Data {
        guard !Task.isCancelled else {
            throw MacOSHomebrewProcessError.cancelled
        }
        let worker = Task.detached {
      var output = HomebrewLegacyOutputAccumulator(specification: specification)
      var ignoredObservation: HomebrewGreedyCaskArtifactObservation?
      return try Self.executeSynchronously(
        specification: specification, environment: environment, spawner: spawner, output: &output,
        beforeSpawn: beforeSpawn, preObservation: &ignoredObservation
            )
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

  func executeCapturing(
    specification: HomebrewProcessSpecification,
    environment: [String: String],
    redactionValues: [String] = [],
    beforeSpawn: (@Sendable () throws -> Void)? = nil
  ) async -> HomebrewOperationOutputCapture {
    let worker = Task.detached { () -> HomebrewOperationOutputCapture in
      var output = HomebrewSafeOutputAccumulator(redactionValues: redactionValues)
      var ignoredObservation: HomebrewGreedyCaskArtifactObservation?
      do {
        return try Self.executeSynchronously(
          specification: specification, environment: environment, spawner: spawner, output: &output,
          beforeSpawn: beforeSpawn, preObservation: &ignoredObservation
        )
      } catch is PolicyLaunchGuard.Refusal {
        return .init(policyRefusal: .stale)
      } catch let refusal as HomebrewMirrorLaunchRefusal {
        return .init(mirrorRefusal: refusal)
      } catch let error as MacOSHomebrewProcessError {
        return output.complete(error: error)
      } catch {
        return output.complete(error: .launchFailed)
      }
    }
    return await withTaskCancellationHandler {
      await worker.value
    } onCancel: {
      worker.cancel()
    }
  }

  func executeCapturing(
    specification: HomebrewProcessSpecification,
    environment: [String: String],
    redactionValues: [String],
    launchObservation: HomebrewGreedyCaskArtifactLaunchObservationRequest,
    beforeSpawn: (@Sendable () throws -> Void)? = nil
  ) async -> HomebrewFixedOperationCaptureResult {
    let worker = Task.detached { () -> HomebrewFixedOperationCaptureResult in
      var output = HomebrewSafeOutputAccumulator(redactionValues: redactionValues)
      var preObservation: HomebrewGreedyCaskArtifactObservation?
      let capture: HomebrewOperationOutputCapture
      do {
        capture = try Self.executeSynchronously(
          specification: specification, environment: environment, spawner: spawner,
          output: &output, launchObservation: launchObservation,
          beforeSpawn: beforeSpawn, preObservation: &preObservation
        )
      } catch is PolicyLaunchGuard.Refusal {
        capture = .init(policyRefusal: .stale)
      } catch let refusal as HomebrewMirrorLaunchRefusal {
        capture = .init(mirrorRefusal: refusal)
      } catch let error as MacOSHomebrewProcessError {
        capture = output.complete(error: error)
      } catch {
        capture = output.complete(error: .launchFailed)
      }
      // executeSynchronously only returns or throws after normal reap or the
      // synchronous terminate-and-reap cleanup path has completed.
      let postObservation = preObservation.map { _ in launchObservation.observe() }
      return .init(
        capture: capture,
        greedyCaskArtifactWitness: Self.classifyLaunchWitness(
          pre: preObservation, post: postObservation, capture: capture
        )
      )
    }
    return await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
  }

  func executeReadOnlyCommand(
    specification: HomebrewProcessSpecification,
    environment: [String: String],
    beforeSpawn: (@Sendable () throws -> Void)? = nil
  ) async -> HomebrewReadOnlyCommandExecution {
    let worker = Task.detached { () -> HomebrewReadOnlyCommandExecution in
      var output = HomebrewReadOnlyCommandOutputAccumulator()
      var ignoredObservation: HomebrewGreedyCaskArtifactObservation?
      do {
        return try Self.executeSynchronously(
          specification: specification, environment: environment, spawner: spawner, output: &output,
          beforeSpawn: beforeSpawn, preObservation: &ignoredObservation
        )
      } catch let error as MacOSHomebrewProcessError {
        return output.complete(error: error)
      } catch {
        return output.complete(error: .launchFailed)
      }
    }
    return await withTaskCancellationHandler {
      await worker.value
    } onCancel: {
      worker.cancel()
    }
  }

  func executeLocalRead(
    specification: HomebrewProcessSpecification,
    environment: [String: String],
    beforeSpawn: (@Sendable () throws -> Void)?
  ) async throws -> HomebrewLocalReadOutput {
    let worker = Task.detached { () throws -> HomebrewLocalReadOutput in
      var output = HomebrewLocalReadAccumulator(specification: specification)
      var ignoredObservation: HomebrewGreedyCaskArtifactObservation?
      return try Self.executeSynchronously(
        specification: specification, environment: environment, spawner: spawner, output: &output,
        beforeSpawn: beforeSpawn, preObservation: &ignoredObservation
      )
    }
    return try await withTaskCancellationHandler {
      try await worker.value
    } onCancel: {
      worker.cancel()
    }
  }

  private static func executeSynchronously<Output: HomebrewProcessOutputAccumulating>(
        specification: HomebrewProcessSpecification,
        environment: [String: String],
    spawner: any HomebrewProcessSpawning,
    output: inout Output,
    launchObservation: HomebrewGreedyCaskArtifactLaunchObservationRequest? = nil,
    beforeSpawn: (@Sendable () throws -> Void)? = nil,
    preObservation: inout HomebrewGreedyCaskArtifactObservation?
  ) throws -> Output.Output {
        guard !Task.isCancelled else {
            throw MacOSHomebrewProcessError.cancelled
        }
        var spawned = try spawner.spawnHomebrew(
            specification: specification,
            environment: environment,
            launchObservation: launchObservation,
            beforeSpawn: beforeSpawn
        )
        let processIdentifier = spawned.processIdentifier
        preObservation = spawned.launchObservation
        var descriptors = HomebrewPipeDescriptors(
            stdoutRead: spawned.stdoutRead,
            stdoutWrite: -1,
            stderrRead: spawned.stderrRead,
            stderrWrite: -1
        )
        spawned.stdoutRead = -1
        spawned.stderrRead = -1
        defer { descriptors.closeAll() }
        if Task.isCancelled {
            HomebrewProcessCleanup.terminateAndReap(
                processIdentifier,
                stdoutRead: &descriptors.stdoutRead,
                stderrRead: &descriptors.stderrRead
            )
            throw MacOSHomebrewProcessError.cancelled
        }
        guard setNonBlocking(descriptors.stdoutRead),
              setNonBlocking(descriptors.stderrRead)
        else {
            HomebrewProcessCleanup.terminateAndReap(
                processIdentifier,
                stdoutRead: &descriptors.stdoutRead,
                stderrRead: &descriptors.stderrRead
            )
            throw MacOSHomebrewProcessError.launchFailed
        }

        let deadline: HomebrewProcessDeadline
        do {
            deadline = try HomebrewProcessDeadline(
                startNanoseconds: DispatchTime.now().uptimeNanoseconds,
                timeout: specification.timeout
            )
        } catch {
            HomebrewProcessCleanup.terminateAndReap(
                processIdentifier,
                stdoutRead: &descriptors.stdoutRead,
                stderrRead: &descriptors.stderrRead
            )
            throw MacOSHomebrewProcessError.launchFailed
        }

        var status: Int32?
        while true {
            if Task.isCancelled {
                HomebrewProcessCleanup.terminateAndReap(
                    processIdentifier,
                    stdoutRead: &descriptors.stdoutRead,
                    stderrRead: &descriptors.stderrRead,
                    childWasAlreadyReaped: status != nil
                )
                throw MacOSHomebrewProcessError.cancelled
            }
            do {
                try drain(
                    descriptor: &descriptors.stdoutRead,
          into: &output,
          stream: .stdout
                )
                try drain(
                    descriptor: &descriptors.stderrRead,
          into: &output,
          stream: .stderr
                )
            } catch let error as MacOSHomebrewProcessError {
                HomebrewProcessCleanup.terminateAndReap(
                    processIdentifier,
                    stdoutRead: &descriptors.stdoutRead,
                    stderrRead: &descriptors.stderrRead
                )
                throw error
            } catch {
                HomebrewProcessCleanup.terminateAndReap(
                    processIdentifier,
                    stdoutRead: &descriptors.stdoutRead,
                    stderrRead: &descriptors.stderrRead
                )
                throw MacOSHomebrewProcessError.launchFailed
            }

            if status == nil {
                status = reapIfExited(processIdentifier)
            }
            if let status,
               descriptors.stdoutRead < 0,
        descriptors.stderrRead < 0
      {
        return try output.complete(status: status)
            }
            if deadline.hasExpired(nowNanoseconds: DispatchTime.now().uptimeNanoseconds) {
                HomebrewProcessCleanup.terminateAndReap(
                    processIdentifier,
                    stdoutRead: &descriptors.stdoutRead,
                    stderrRead: &descriptors.stderrRead,
                    childWasAlreadyReaped: status != nil
                )
                throw MacOSHomebrewProcessError.timedOut
            }
            pollDescriptors(
                stdoutRead: descriptors.stdoutRead,
                stderrRead: descriptors.stderrRead
            )
        }
    }

  private static func classifyLaunchWitness(
    pre: HomebrewGreedyCaskArtifactObservation?,
    post: HomebrewGreedyCaskArtifactObservation?,
    capture: HomebrewOperationOutputCapture
  ) -> HomebrewGreedyCaskArtifactWitness {
    guard capture.succeeded,
          case let .available(preDigest)? = pre,
          case let .available(postDigest)? = post
    else { return .unavailable }
    return preDigest == postDigest
      ? .unchanged(sha256: preDigest)
      : .changed(preSHA256: preDigest, postSHA256: postDigest)
  }

  private static func drain<Output: HomebrewProcessOutputAccumulating>(
        descriptor: inout Int32,
    into output: inout Output,
    stream: HomebrewOutputStream
    ) throws {
        guard descriptor >= 0 else { return }
        var buffer = [UInt8](
            repeating: 0,
            count: Int(OperationOutputLimitsV1.chunkBytes)
        )
        while true {
            let byteCount = buffer.withUnsafeMutableBytes {
                Darwin.read(descriptor, $0.baseAddress, $0.count)
            }
            if byteCount > 0 {
                try buffer.withUnsafeMutableBytes { rawBuffer in
                    let chunk = UnsafeRawBufferPointer(rebasing: rawBuffer[..<byteCount])
                    defer { memset(rawBuffer.baseAddress, 0, rawBuffer.count) }
                    try output.append(chunk, stream: stream)
                }
                // Yield to the sibling descriptor after every successful read.
                return
            }
            if byteCount == 0 {
                closeDescriptor(&descriptor)
                return
            }
            if errno == EINTR { continue }
            if errno == EAGAIN || errno == EWOULDBLOCK { return }
            throw MacOSHomebrewProcessError.launchFailed
        }
    }

    private static func pollDescriptors(stdoutRead: Int32, stderrRead: Int32) {
        var descriptors = [stdoutRead, stderrRead]
            .filter { $0 >= 0 }
            .map { pollfd(fd: $0, events: Int16(POLLIN | POLLHUP), revents: 0) }
        guard !descriptors.isEmpty else {
            usleep(10_000)
            return
        }
        _ = descriptors.withUnsafeMutableBufferPointer {
            Darwin.poll($0.baseAddress, nfds_t($0.count), 50)
        }
    }

    private static func reapIfExited(_ processIdentifier: pid_t) -> Int32? {
        var status: Int32 = 0
        while true {
            let result = waitpid(processIdentifier, &status, WNOHANG)
            if result == processIdentifier { return status }
            if result == 0 { return nil }
            if result < 0, errno == EINTR { continue }
            return nil
        }
    }

    private static func setNonBlocking(_ descriptor: Int32) -> Bool {
        let flags = fcntl(descriptor, F_GETFL)
        return flags >= 0 && fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0
    }

    private static func closeDescriptor(_ descriptor: inout Int32) {
        guard descriptor >= 0 else { return }
        while Darwin.close(descriptor) < 0, errno == EINTR {}
        descriptor = -1
    }

}

private enum CurrentMacOSHost {
    struct Context {
        let effectiveUserID: UInt32
        let architecture: String
        let operatingSystemMajor: Int
        let accountName: String
        let homeDirectory: String
        let temporaryDirectory: String
    }

    static func context() throws -> Context {
        var systemInformation = utsname()
        guard uname(&systemInformation) == 0 else {
            throw MacOSHomebrewProcessError.launchFailed
        }
        var machine = systemInformation.machine
        let machineSize = MemoryLayout.size(ofValue: machine)
        let architecture = withUnsafePointer(to: &machine) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: machineSize) {
                String(cString: $0)
            }
        }

        let effectiveUserID = geteuid()
        let requestedBufferSize = sysconf(_SC_GETPW_R_SIZE_MAX)
        let bufferSize = requestedBufferSize > 0 ? Int(requestedBufferSize) : 16 * 1024
        var account = passwd()
        var accountResult: UnsafeMutablePointer<passwd>?
        var accountBuffer = [CChar](repeating: 0, count: bufferSize)
        let accountLookup = accountBuffer.withUnsafeMutableBufferPointer {
            getpwuid_r(
                effectiveUserID,
                &account,
                $0.baseAddress,
                $0.count,
                &accountResult
            )
        }
        guard accountLookup == 0,
              accountResult != nil,
              let accountNamePointer = account.pw_name,
              let homeDirectoryPointer = account.pw_dir
        else {
            throw MacOSHomebrewProcessError.launchFailed
        }

        let temporaryDirectoryLength = confstr(_CS_DARWIN_USER_TEMP_DIR, nil, 0)
        guard temporaryDirectoryLength > 0 else {
            throw MacOSHomebrewProcessError.launchFailed
        }
        var temporaryDirectoryBuffer = [CChar](
            repeating: 0,
            count: temporaryDirectoryLength
        )
        let copiedTemporaryDirectoryLength = temporaryDirectoryBuffer.withUnsafeMutableBufferPointer {
            confstr(_CS_DARWIN_USER_TEMP_DIR, $0.baseAddress, $0.count)
        }
        guard copiedTemporaryDirectoryLength == temporaryDirectoryLength else {
            throw MacOSHomebrewProcessError.launchFailed
        }

        return Context(
            effectiveUserID: effectiveUserID,
            architecture: architecture,
            operatingSystemMajor: ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
            accountName: String(cString: accountNamePointer),
            homeDirectory: String(cString: homeDirectoryPointer),
            temporaryDirectory: temporaryDirectoryBuffer.withUnsafeBufferPointer {
                String(cString: $0.baseAddress!)
            }
        )
    }
}
