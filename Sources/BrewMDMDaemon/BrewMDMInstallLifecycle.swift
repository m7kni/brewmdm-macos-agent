import BrewMDMBuild
import BrewMDMHomebrewOwnership
import BrewMDMInventoryCore
import BrewMDMManagedScript
import BrewMDMReportingTransport
import BrewMDMServiceLifecycle
import BrewMDMXPC
import Darwin
import Foundation
import Security
import Synchronization

package enum BrewMDMInstallLifecycleStage: String, Equatable, Sendable {
    case admission
    case serviceAccountComposition = "service-account-composition"
    case operationLock = "operation-lock"
    case stateRead = "state-read"
    case serviceAccountInspection = "service-account-inspection"
    case serviceAccountEnsure = "service-account-ensure"
    case preauthorisationCustody = "pre-authorisation-custody"
    case homebrewPreparation = "homebrew-preparation"
    case homebrewOwnershipInspection = "homebrew-ownership-inspection"
    case homebrewOwnershipMigration = "homebrew-ownership-migration"
    case homebrewOwnershipRestorationPlanning = "homebrew-ownership-restoration-planning"
    case homebrewOwnershipRestoration = "homebrew-ownership-restoration"
    case homebrewOwnershipRestorationReadback = "homebrew-ownership-restoration-readback"
    case installRollback = "install-rollback"
    case serviceAccountRemoval = "service-account-removal"
    case deviceIdentityKeyRemoval = "device-identity-key-removal"
    case endpointLogStatusRemoval = "endpoint-log-status-removal"
    case stateWrite = "state-write"
    case stateRemoval = "state-removal"
    case commandPathShimReconciliation = "command-path-shim-reconciliation"
    case commandPathShimDeactivation = "command-path-shim-deactivation"
    case commandPathShimActivation = "command-path-shim-activation"
    case commandPathShimUninstall = "command-path-shim-uninstall"
}

// A rollback that throws must not swallow the failure it was rolling back.
// Every install rollback used to end `try removal()` then `throw operationError`,
// so a throwing removal destroyed the originating error and the operator was
// left with a stage name pointing at the account system for a fault that was
// never in it. This carries both: `error` stays the real cause.
package struct BrewMDMInstallRollbackFailure: Error, CustomStringConvertible {
    package let originatingError: Error
    package let rollbackError: Error

    package init(originatingError: Error, rollbackError: Error) {
        self.originatingError = originatingError
        self.rollbackError = rollbackError
    }

    // The originating failure is the headline; the rollback is reported
    // separately by the failure log rather than replacing it here.
    package var description: String { String(describing: originatingError) }
}

package enum BrewMDMInstallLifecycleError: Error, Equatable, Sendable {
    case recordedPrefixIdentityMismatch
}

package enum BrewCommandPathShimStatus: String, Equatable, Sendable {
    case available
    case externalManagerPresent = "external-manager-present"
    case collisionCheckUnavailable = "collision-check-unavailable"

    package var markerBytes: Data {
        Data("{\"version\":1,\"status\":\"\(rawValue)\"}\n".utf8)
    }
}

package enum BrewCommandPathShimCollision: Equatable, Sendable {
    case absent
    case externalManagerPresent
    case unavailable(BrewCommandPathShimFailure)
}

// Installer diagnostics only. The persisted status stays unchanged and never
// carries probe errors, child output, or filesystem details.
package enum BrewCommandPathShimFailure: Equatable, Sendable {
    case lifecycleIdentityUnavailable
    case lifecycleIdentityMismatch
    case observerIdentityUnavailable
    case observerVerificationFailed
    case serviceAccountUnavailable
    case probeHomeUnavailable(BrewCommandPathShimProbeHomeError)
    case nativeVersionUnavailable
    case invalidNativeVersionOutput
    case collisionProbeUnavailable
    case deactivationFailed
    case statusPublicationFailed
    case activationReconciliationFailed
    case shellHookUnavailable

    fileprivate var logFields: String {
        switch self {
        case .lifecycleIdentityUnavailable: return "cause=lifecycle-identity-unavailable"
        case .lifecycleIdentityMismatch: return "cause=lifecycle-identity-mismatch"
        case .observerIdentityUnavailable: return "cause=observer-identity-unavailable"
        case .observerVerificationFailed: return "cause=observer-verification-failed"
        case .serviceAccountUnavailable: return "cause=service-account-unavailable"
        case .probeHomeUnavailable(let failure):
            return "cause=probe-home-unavailable operation=\(failure.operation.rawValue)"
                + " reason=\(failure.reason.rawValue)"
        case .nativeVersionUnavailable: return "cause=native-version-unavailable"
        case .invalidNativeVersionOutput: return "cause=invalid-native-version-output"
        case .collisionProbeUnavailable: return "cause=collision-probe-unavailable"
        case .deactivationFailed: return "cause=deactivation-failed"
        case .statusPublicationFailed: return "cause=status-publication-failed"
        case .activationReconciliationFailed: return "cause=activation-reconciliation-failed"
        case .shellHookUnavailable: return "cause=shell-hook-unavailable"
        }
    }
}

private enum BrewCommandPathShimRuntime {
    static let socketPath = BrewCommandObservationV1.socketPath
    static let socketLeaf = URL(fileURLWithPath: socketPath).lastPathComponent
    static let directoryPath = URL(fileURLWithPath: socketPath)
        .deletingLastPathComponent().path
    static let directoryRelativePath = String(directoryPath.dropFirst())
}

private enum BrewCommandPathShimActivation {
    static var bytes: Data {
        let launcherDirectory = URL(fileURLWithPath: BrewCommandPathShimAssets.launcherPath)
            .deletingLastPathComponent().path
        let nativeDirectory = URL(fileURLWithPath: BrewCommandPathShimAssets.nativeBrewPath)
            .deletingLastPathComponent().path
        return Data("\(launcherDirectory)\n\(nativeDirectory)\n".utf8)
    }
}

/// Fixed-path, capability-free seam for PATH-shim reconciliation. Concrete
/// implementations must use descriptor-relative no-follow atomic writes and
/// read back their exact metadata before returning success.
package protocol BrewCommandPathShimReconciling: Sendable {
    func reconcile(recordFailure: (BrewCommandPathShimFailure) -> Void) throws -> BrewCommandPathShimStatus
    func uninstallToTombstone() throws
    func isInactiveAfterUninstall() throws -> Bool
}

extension BrewCommandPathShimReconciling {
    package func isInactiveAfterUninstall() throws -> Bool { false }
}

package protocol BrewCommandPathShimProbe: Sendable {
    func collision() throws -> BrewCommandPathShimCollision
}

package enum BrewCommandPathShimProbeError: Error, Equatable, Sendable {
    /// The `brewmdm` user or group does not exist, so the native `brew` cannot
    /// be run without privilege drop. The probe never falls back to root.
    case serviceAccountUnavailable
}

package struct BrewCommandPathShimProbeHomeError: Error, Equatable, Sendable {
    package enum Operation: String, Equatable, Sendable {
        case openParent = "open-parent"
        case verifyParent = "verify-parent"
        case clearStaleLeaf = "clear-stale-leaf"
        case createLeaf = "create-leaf"
        case openLeaf = "open-leaf"
        case setLeafOwner = "set-leaf-owner"
        case setLeafMode = "set-leaf-mode"
        case verifyLeaf = "verify-leaf"
        case verifyInitialLink = "verify-initial-link"
        case inspectInitialContents = "inspect-initial-contents"
        case inspectFinalContents = "inspect-final-contents"
        case verifyFinalLink = "verify-final-link"
        case removeLeaf = "remove-leaf"
        case syncParent = "sync-parent"
        case verifyRemoval = "verify-removal"
    }

    package enum Reason: String, Equatable, Sendable {
        case missing
        case alreadyExists = "already-exists"
        case permissionDenied = "permission-denied"
        case notDirectory = "not-directory"
        case symlinkRefused = "symlink-refused"
        case readOnly = "read-only"
        case noSpace = "no-space"
        case notEmpty = "not-empty"
        case unsupported
        case invalidOperation = "invalid-operation"
        case systemCallFailed = "system-call-failed"
        case metadataMismatch = "metadata-mismatch"
        case unexpectedEntry = "unexpected-entry"
        case invalidEntryName = "invalid-entry-name"
        case stillPresent = "still-present"
    }

    package let operation: Operation
    package let reason: Reason

    package init(_ operation: Operation, _ reason: Reason) {
        self.operation = operation
        self.reason = reason
    }

    // Classify immediately at the failing call. Never carry raw errno or metadata into the log.
    fileprivate init(_ operation: Operation, errno code: Int32) {
        let reason: Reason
        switch code {
        case ENOENT: reason = .missing
        case EEXIST: reason = .alreadyExists
        case EACCES, EPERM: reason = .permissionDenied
        case ENOTDIR: reason = .notDirectory
        case ELOOP: reason = .symlinkRefused
        case EROFS: reason = .readOnly
        case ENOSPC, EDQUOT: reason = .noSpace
        case ENOTEMPTY: reason = .notEmpty
        case ENOTSUP: reason = .unsupported
        case EINVAL: reason = .invalidOperation
        default: reason = .systemCallFailed
        }
        self.init(operation, reason)
    }
}

/// One fixed, disposable authority directory for the native `brew --version`
/// collision probe. The package-owned parent is root:wheel 0755. Every probe
/// creates the 0700 leaf from absence (owned by the account the probe child
/// runs as, so that child can reach it; root only lists and removes it), proves the opened descriptor
/// is still the linked pathname, requires it to be empty before and after the
/// child, and removes it durably. Homebrew's default cache directory
/// (`Library/Caches/Homebrew`) and everything under it is removed after the
/// child, and a leaf an earlier probe left holding nothing else is cleared the
/// same way first, so the leaf is still created from absence. The probe HOME is
/// the cache's parent, so it needs no separate HOMEBREW_CACHE. Any other
/// residue is retained and makes all later probes unavailable rather than being
/// traversed or silently reused.
package final class DarwinBrewCommandPathShimProbeHome: Sendable {
    package static let productionParentPath = "/Library/Application Support/BrewMDM"
    package static let leafName = ".brew-command-path-shim-probe-home"

    private let parent: URL
    private let expectedOwnerID: uid_t
    private let expectedGroupID: gid_t
    private let leafIdentity: @Sendable () throws -> (owner: uid_t, group: gid_t)
    private let beforeIdentityReadback: @Sendable () throws -> Void

    package convenience init() {
        self.init(
            parent: URL(fileURLWithPath: Self.productionParentPath, isDirectory: true),
            expectedOwnerID: 0,
            expectedGroupID: 0,
            leafIdentity: { try DarwinBrewCommandPathShimProbe.serviceAccountIdentity() }
        )
    }

    package init(
        parent: URL,
        expectedOwnerID: uid_t,
        expectedGroupID: gid_t,
        leafIdentity: (@Sendable () throws -> (owner: uid_t, group: gid_t))? = nil,
        beforeIdentityReadback: @escaping @Sendable () throws -> Void = {}
    ) {
        self.parent = parent
        self.expectedOwnerID = expectedOwnerID
        self.expectedGroupID = expectedGroupID
        self.leafIdentity = leafIdentity ?? { (expectedOwnerID, expectedGroupID) }
        self.beforeIdentityReadback = beforeIdentityReadback
    }

    package func withInitiallyEmptyHome<Result>(
        _ body: (String) throws -> Result
    ) throws -> Result {
        // Resolved before anything is created: an unavailable account leaves no leaf.
        let leaf = try leafIdentity()
        let parentDescriptor = open(
            parent.path,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY
        )
        guard parentDescriptor >= 0 else {
            throw BrewCommandPathShimProbeHomeError(.openParent, errno: errno)
        }
        defer { _ = Darwin.close(parentDescriptor) }

        var linkedParent = stat()
        var openedParent = stat()
        guard lstat(parent.path, &linkedParent) == 0, fstat(parentDescriptor, &openedParent) == 0 else {
            throw BrewCommandPathShimProbeHomeError(.verifyParent, errno: errno)
        }
        guard openedParent.st_dev == linkedParent.st_dev,
              openedParent.st_ino == linkedParent.st_ino,
              (openedParent.st_mode & S_IFMT) == S_IFDIR,
              openedParent.st_uid == expectedOwnerID,
              openedParent.st_gid == expectedGroupID,
              (openedParent.st_mode & 0o7777) == 0o755
        else { throw BrewCommandPathShimProbeHomeError(.verifyParent, .metadataMismatch) }

        try clearStaleHome(in: parentDescriptor, leaf: leaf)
        guard mkdirat(parentDescriptor, Self.leafName, 0o700) == 0 else {
            throw BrewCommandPathShimProbeHomeError(.createLeaf, errno: errno)
        }
        let directory = openat(
            parentDescriptor,
            Self.leafName,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
        )
        guard directory >= 0 else { throw BrewCommandPathShimProbeHomeError(.openLeaf, errno: errno) }
        defer { _ = Darwin.close(directory) }

        guard fchown(directory, leaf.owner, leaf.group) == 0 else {
            throw BrewCommandPathShimProbeHomeError(.setLeafOwner, errno: errno)
        }
        guard fchmod(directory, 0o700) == 0 else {
            throw BrewCommandPathShimProbeHomeError(.setLeafMode, errno: errno)
        }
        var opened = stat()
        guard fstat(directory, &opened) == 0 else {
            throw BrewCommandPathShimProbeHomeError(.verifyLeaf, errno: errno)
        }
        guard (opened.st_mode & S_IFMT) == S_IFDIR,
              opened.st_uid == leaf.owner,
              opened.st_gid == leaf.group,
              (opened.st_mode & 0o7777) == 0o700
        else { throw BrewCommandPathShimProbeHomeError(.verifyLeaf, .metadataMismatch) }

        try beforeIdentityReadback()
        try requireLinkedIdentity(
            parentDescriptor: parentDescriptor,
            opened: opened,
            leaf: leaf,
            operation: .verifyInitialLink
        )
        guard try isEmpty(directory, operation: .inspectInitialContents) else {
            throw BrewCommandPathShimProbeHomeError(.inspectInitialContents, .unexpectedEntry)
        }

        let home = parent.appendingPathComponent(Self.leafName, isDirectory: true).path
        let result: Swift.Result<Result, any Error>
        do {
            result = .success(try body(home))
        } catch {
            result = .failure(error)
        }

        Self.removeHomebrewCacheChain(from: directory, owner: leaf.owner)
        guard try isEmpty(directory, operation: .inspectFinalContents) else {
            throw BrewCommandPathShimProbeHomeError(.inspectFinalContents, .unexpectedEntry)
        }
        try requireLinkedIdentity(
            parentDescriptor: parentDescriptor,
            opened: opened,
            leaf: leaf,
            operation: .verifyFinalLink
        )
        guard unlinkat(parentDescriptor, Self.leafName, AT_REMOVEDIR) == 0 else {
            throw BrewCommandPathShimProbeHomeError(.removeLeaf, errno: errno)
        }
        guard fsync(parentDescriptor) == 0 else {
            throw BrewCommandPathShimProbeHomeError(.syncParent, errno: errno)
        }
        var removed = stat()
        if fstatat(parentDescriptor, Self.leafName, &removed, AT_SYMLINK_NOFOLLOW) == 0 {
            throw BrewCommandPathShimProbeHomeError(.verifyRemoval, .stillPresent)
        }
        let removalCheckError = errno
        guard removalCheckError == ENOENT else {
            throw BrewCommandPathShimProbeHomeError(.verifyRemoval, errno: removalCheckError)
        }
        return try result.get()
    }

    private func clearStaleHome(
        in parentDescriptor: Int32,
        leaf: (owner: uid_t, group: gid_t)
    ) throws {
        // An interrupted probe can leave a cache under the fixed name.
        // Older installers created that HOME as root. Only clear the known
        // cache chain under a verified installer or probe HOME, and require
        // its entries to belong to that same owner.
        let stale = openat(
            parentDescriptor,
            Self.leafName,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
        )
        if stale >= 0 {
            defer { _ = Darwin.close(stale) }
            var metadata = stat()
            guard fstat(stale, &metadata) == 0 else {
                throw BrewCommandPathShimProbeHomeError(.clearStaleLeaf, errno: errno)
            }
            let installerOwned = metadata.st_uid == expectedOwnerID && metadata.st_gid == expectedGroupID
            let probeOwned = metadata.st_uid == leaf.owner && metadata.st_gid == leaf.group
            guard installerOwned || probeOwned, (metadata.st_mode & 0o7777) == 0o700 else {
                throw BrewCommandPathShimProbeHomeError(.clearStaleLeaf, .metadataMismatch)
            }
            Self.removeHomebrewCacheChain(from: stale, owner: metadata.st_uid)
        }
        if unlinkat(parentDescriptor, Self.leafName, AT_REMOVEDIR) != 0 {
            let removalError = errno
            guard [ENOENT, ENOTEMPTY, EEXIST, ENOTDIR].contains(removalError) else {
                throw BrewCommandPathShimProbeHomeError(.clearStaleLeaf, errno: removalError)
            }
        }
    }

    /// The native child creates Homebrew's default cache directory,
    /// HOME/Library/Caches/Homebrew, even for `--version`, and may leave files
    /// in it (for example `tool-selection/git`). Clear that directory's
    /// contents, then remove the chain: every step opens or removes one
    /// component relative to an already opened directory, never following a
    /// link, and a level an interrupted cleanup already removed is skipped. It
    /// stops at the first thing it may not remove (a link or non-directory in
    /// the chain, an entry the leaf owner does not own), so that stays for
    /// the emptiness checks to refuse.
    private static func removeHomebrewCacheChain(from home: Int32, owner: uid_t) {
        let chain = ["Library", "Caches", "Homebrew"]
        var directories = [home]
        defer { for opened in directories.dropFirst() { _ = Darwin.close(opened) } }
        for name in chain {
            let next = openat(
                directories[directories.count - 1],
                name,
                O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
            )
            guard next >= 0 else {
                guard errno == ENOENT else { return }
                break
            }
            directories.append(next)
            var metadata = stat()
            guard fstat(next, &metadata) == 0, metadata.st_uid == owner else { return }
        }
        if directories.count == chain.count + 1 {
            // A version probe leaves only a few files. Bound the whole walk,
            // including names buffered before unlinking from each directory.
            var remaining = 256
            removeContents(of: directories[chain.count], owner: owner, depth: 0, remaining: &remaining)
        }
        for depth in (0..<min(directories.count, chain.count)).reversed() {
            guard unlinkat(directories[depth], chain[depth], AT_REMOVEDIR) == 0 || errno == ENOENT else { return }
        }
    }

    /// Removes the entries below an opened directory. Links and files are
    /// unlinked themselves; directories are entered through no link and removed
    /// once empty. An entry the leaf owner does not own is left in place.
    private static func removeContents(of directory: Int32, owner: uid_t, depth: Int, remaining: inout Int) {
        guard depth < 32 else { return }
        let streamDescriptor = openat(
            directory,
            ".",
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
        )
        guard streamDescriptor >= 0, let stream = fdopendir(streamDescriptor) else {
            if streamDescriptor >= 0 { _ = Darwin.close(streamDescriptor) }
            return
        }
        var names: [String] = []
        while let entry = readdir(stream) {
            guard let name = directoryEntryName(entry) else { _ = closedir(stream); return }
            if name == "." || name == ".." { continue }
            guard remaining > 0 else {
                _ = closedir(stream)
                return
            }
            remaining -= 1
            names.append(name)
        }
        _ = closedir(stream)
        for name in names {
            var info = stat()
            guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_uid == owner else { continue }
            guard (info.st_mode & S_IFMT) == S_IFDIR else {
                _ = unlinkat(directory, name, 0)
                continue
            }
            let child = openat(
                directory,
                name,
                O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
            )
            guard child >= 0 else { continue }
            removeContents(of: child, owner: owner, depth: depth + 1, remaining: &remaining)
            _ = Darwin.close(child)
            _ = unlinkat(directory, name, AT_REMOVEDIR)
        }
    }

    private func requireLinkedIdentity(
        parentDescriptor: Int32,
        opened: stat,
        leaf: (owner: uid_t, group: gid_t),
        operation: BrewCommandPathShimProbeHomeError.Operation
    ) throws {
        var linked = stat()
        guard fstatat(
            parentDescriptor,
            Self.leafName,
            &linked,
            AT_SYMLINK_NOFOLLOW
        ) == 0 else { throw BrewCommandPathShimProbeHomeError(operation, errno: errno) }
        guard linked.st_dev == opened.st_dev,
              linked.st_ino == opened.st_ino,
              (linked.st_mode & S_IFMT) == S_IFDIR,
              linked.st_uid == leaf.owner,
              linked.st_gid == leaf.group,
              (linked.st_mode & 0o7777) == 0o700
        else { throw BrewCommandPathShimProbeHomeError(operation, .metadataMismatch) }
    }

    private func isEmpty(
        _ descriptor: Int32,
        operation: BrewCommandPathShimProbeHomeError.Operation
    ) throws -> Bool {
        let streamDescriptor = openat(
            descriptor,
            ".",
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
        )
        guard streamDescriptor >= 0, let directory = fdopendir(streamDescriptor) else {
            let failure = BrewCommandPathShimProbeHomeError(operation, errno: errno)
            if streamDescriptor >= 0 { _ = Darwin.close(streamDescriptor) }
            throw failure
        }
        defer { _ = closedir(directory) }
        while true {
            errno = 0
            guard let entry = readdir(directory) else {
                let readError = errno
                guard readError == 0 else { throw BrewCommandPathShimProbeHomeError(operation, errno: readError) }
                return true
            }
            guard let name = Self.directoryEntryName(entry) else {
                throw BrewCommandPathShimProbeHomeError(operation, .invalidEntryName)
            }
            if name == "." || name == ".." { continue }
            return false
        }
    }

    private static func directoryEntryName(_ entry: UnsafeMutablePointer<dirent>) -> String? {
        withUnsafePointer(to: entry.pointee.d_name) { name in
            name.withMemoryRebound(
                to: CChar.self,
                capacity: Int(entry.pointee.d_namlen) + 1
            ) { String(validatingCString: $0) }
        }
    }
}

/// Fixed-path compatibility probe. It only reads the package observer's
/// existing signature and the native command's fixed version output; it never
/// signs code, accepts a caller-provided path, or executes user input.
package final class DarwinBrewCommandPathShimProbe:
    BrewCommandPathShimProbe,
    Sendable
{
    package typealias ObserverVerifier = @Sendable (URL, BrewMDMCodeSigningIdentity) -> Bool
    package typealias VersionOutput = @Sendable () throws -> Data
    package typealias ExternalManagerDetector = @Sendable (Data) throws -> Bool
    package typealias ServiceAccountLookup = @Sendable () -> Bool

    package static let sudoPath = "/usr/bin/sudo"
    package static let probeAccountName = "brewmdm"

    private static let versionOutputLimit = 64 * 1024
    private static let versionProbeTimeout = DispatchTimeInterval.seconds(15)

    private let signingInfo: any BrewMDMSelfSigningInfoProviding
    private let observerURL: URL
    private let verifyObserver: ObserverVerifier
    private let versionOutput: VersionOutput
    private let detectsExternalManager: ExternalManagerDetector

    package convenience init() {
        self.init(
            signingInfo: BrewMDMSecuritySelfSigningInfoProvider(),
            observerURL: URL(fileURLWithPath: BrewCommandPathShimAssets.observerPath),
            verifyObserver: Self.verify,
            versionOutput: { try Self.fixedNativeVersionOutput() },
            detectsExternalManager: { output in
                try HomebrewInventorySourceV2.parseVersions(output).workbrewVersion != nil
            }
        )
    }

    package init(
        signingInfo: any BrewMDMSelfSigningInfoProviding,
        observerURL: URL,
        verifyObserver: @escaping ObserverVerifier,
        versionOutput: @escaping VersionOutput,
        detectsExternalManager: @escaping ExternalManagerDetector
    ) {
        self.signingInfo = signingInfo
        self.observerURL = observerURL
        self.verifyObserver = verifyObserver
        self.versionOutput = versionOutput
        self.detectsExternalManager = detectsExternalManager
    }

    package func collision() throws -> BrewCommandPathShimCollision {
        guard let selfIdentity = try? signingInfo.selfSigningInfo() else {
            return .unavailable(.lifecycleIdentityUnavailable)
        }
        guard selfIdentity.bundleIdentifier
            == "\(BrewMDMAgentBuild.variant.productIdentifierPrefix).install-lifecycle"
        else { return .unavailable(.lifecycleIdentityMismatch) }
        guard let observerIdentity = try? BrewMDMCodeSigningIdentity(
            teamIdentifier: selfIdentity.teamIdentifier,
            bundleIdentifier: BrewCommandPathShimAssets.observerBundleIdentifier
        ) else { return .unavailable(.observerIdentityUnavailable) }
        guard verifyObserver(observerURL, observerIdentity) else {
            return .unavailable(.observerVerificationFailed)
        }

        let output: Data
        do {
            output = try versionOutput()
        } catch BrewCommandPathShimProbeError.serviceAccountUnavailable {
            return .unavailable(.serviceAccountUnavailable)
        } catch let failure as BrewCommandPathShimProbeHomeError {
            return .unavailable(.probeHomeUnavailable(failure))
        } catch {
            return .unavailable(.nativeVersionUnavailable)
        }
        guard let collision = try? detectsExternalManager(output) else {
            return .unavailable(.invalidNativeVersionOutput)
        }
        return collision ? .externalManagerPresent : .absent
    }

    private static func verify(
        observerURL: URL,
        identity: BrewMDMCodeSigningIdentity
    ) -> Bool {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(observerURL as CFURL, SecCSFlags(), &staticCode)
                == errSecSuccess,
              let staticCode
        else { return false }
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(
                identity.designatedRequirement as CFString,
                SecCSFlags(),
                &requirement
              ) == errSecSuccess,
              let requirement
        else { return false }
        return SecStaticCodeCheckValidity(staticCode, SecCSFlags(), requirement) == errSecSuccess
    }

    /// True only when both the user and the group exist. A missing account
    /// makes the probe unavailable; it never runs the prefix as root instead.
    package static func serviceAccountExists() -> Bool {
        getpwnam(probeAccountName) != nil && getgrnam(probeAccountName) != nil
    }

    /// The service account's user and group ids; the probe home leaf is owned
    /// by them so the dropped child can reach it.
    package static func serviceAccountIdentity() throws -> (owner: uid_t, group: gid_t) {
        guard let user = getpwnam(probeAccountName), let group = getgrnam(probeAccountName) else {
            throw BrewCommandPathShimProbeError.serviceAccountUnavailable
        }
        return (user.pointee.pw_uid, group.pointee.gr_gid)
    }

    package static let envPath = "/usr/bin/env"

    /// The command `sudo` runs after it drops privilege. `sudo` resets `HOME`
    /// to the target user's home whatever environment it is given, so the
    /// isolated environment is applied by `env -i` after the drop: the native
    /// `brew` receives only the disposable `HOME`.
    package static func nativeVersionChildArguments(
        home: String,
        nativeBrewPath: String = BrewCommandPathShimAssets.nativeBrewPath
    ) -> [String] {
        [envPath, "-i", "HOME=\(home)", nativeBrewPath, "--version"]
    }

    /// The prefix is service-account owned after ownership migration, so no
    /// root process may execute code from it. `sudo` drops to the service
    /// user and group before the native `brew` starts, with the prompt
    /// disabled; the isolated environment is applied after the drop (see
    /// `nativeVersionChildArguments`). The probe home leaf is owned by the
    /// service account, so the child can reach it. The working directory is `/`.
    package static func fixedNativeVersionProcess(
        home: String,
        serviceAccountExists: ServiceAccountLookup = { DarwinBrewCommandPathShimProbe.serviceAccountExists() }
    ) throws -> Process {
        guard serviceAccountExists() else {
            throw BrewCommandPathShimProbeError.serviceAccountUnavailable
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: sudoPath)
        process.arguments = [
            "-n", "-u", probeAccountName, "-g", probeAccountName, "--",
        ] + nativeVersionChildArguments(home: home)
        process.environment = [:]
        process.currentDirectoryURL = URL(fileURLWithPath: "/", isDirectory: true)
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return process
    }

    package static func fixedNativeVersionOutput(
        home: DarwinBrewCommandPathShimProbeHome = DarwinBrewCommandPathShimProbeHome(),
        serviceAccountExists: ServiceAccountLookup = { DarwinBrewCommandPathShimProbe.serviceAccountExists() }
    ) throws -> Data {
        try home.withInitiallyEmptyHome { authorityPath in
            try boundedOutput(
                from: fixedNativeVersionProcess(
                    home: authorityPath,
                    serviceAccountExists: serviceAccountExists
                ),
                maximumBytes: versionOutputLimit,
                timeout: versionProbeTimeout
            )
        }
    }

    /// The production caller fixes the executable and argv before this helper
    /// runs. It drains concurrently so a bounded-output probe cannot deadlock
    /// on a full pipe, and it retains no bytes beyond `maximumBytes`.
    package static func boundedOutput(
        from process: Process,
        maximumBytes: Int,
        timeout: DispatchTimeInterval
    ) throws -> Data {
        guard maximumBytes > 0 else { throw POSIXError(.EINVAL) }
        let output = Pipe()
        let completed = DispatchSemaphore(value: 0)
        let readerCompleted = DispatchSemaphore(value: 0)
        let state = BoundedProcessOutputState()
        let reader = output.fileHandleForReading
        process.standardOutput = output
        process.terminationHandler = { _ in completed.signal() }
        DispatchQueue.global(qos: .utility).async {
            defer { readerCompleted.signal() }
            while true {
                do {
                    guard let chunk = try reader.read(upToCount: 4096), !chunk.isEmpty else { return }
                    if state.append(chunk, maximumBytes: maximumBytes) {
                        process.terminate()
                    }
                } catch {
                    state.recordReadFailure()
                    return
                }
            }
        }
        do {
            try process.run()
        } catch {
            try? output.fileHandleForWriting.close()
            _ = readerCompleted.wait(timeout: .now() + .seconds(1))
            throw error
        }
        try? output.fileHandleForWriting.close()

        var timedOut = false
        if completed.wait(timeout: .now() + timeout) != .success {
            timedOut = true
            process.terminate()
            if completed.wait(timeout: .now() + timeout) != .success {
                _ = kill(process.processIdentifier, SIGKILL)
                guard completed.wait(timeout: .now() + .seconds(1)) == .success else {
                    try? reader.close()
                    throw POSIXError(.ETIMEDOUT)
                }
            }
        }
        guard readerCompleted.wait(timeout: .now() + .seconds(1)) == .success else {
            try? reader.close()
            throw POSIXError(.ETIMEDOUT)
        }
        if timedOut { throw POSIXError(.ETIMEDOUT) }
        if state.didOverflow { throw POSIXError(.EFBIG) }
        guard !state.didFailRead, process.terminationStatus == 0 else {
            throw POSIXError(.EIO)
        }
        return state.bytes
    }
}

private final class BoundedProcessOutputState: Sendable {
    private struct State: Sendable {
        var output = Data()
        var overflow = false
        var readFailure = false
    }

    private let state = Mutex(State())

    func append(_ bytes: Data, maximumBytes: Int) -> Bool {
        state.withLock { state in
            guard !state.overflow else { return false }
            guard state.output.count + bytes.count <= maximumBytes else {
                state.overflow = true
                return true
            }
            state.output.append(bytes)
            return false
        }
    }

    func recordReadFailure() {
        state.withLock { $0.readFailure = true }
    }

    var bytes: Data {
        state.withLock { $0.output }
    }

    var didOverflow: Bool {
        state.withLock { $0.overflow }
    }

    var didFailRead: Bool {
        state.withLock { $0.readFailure }
    }
}

/// Every method is fixed-path and must be implemented descriptor-relatively
/// with O_NOFOLLOW, fsync, rename and independent metadata read-back.
package protocol BrewCommandPathShimFileSystem: Sendable {
    func deactivateActivation() throws
    func validateObserverAndTemplate() throws -> Data
    func atomicallyInstallLauncher(_ bytes: Data) throws
    func atomicallyWriteMarker(_ bytes: Data) throws
    func retireLegacyHandoffRuntimeDirectory() throws
    func reconcileHandoffRuntimeDirectory() throws
    func removeHandoffRuntimeDirectory() throws
    func atomicallyActivatePath(_ bytes: Data) throws
    func uninstallToForwardingTombstone() throws
    func isInactiveAfterUninstall() throws -> Bool
    /// Writes the system-wide zsh hook only where no foreign `/etc/zshenv`
    /// exists, and removes it only while it still carries the managed marker.
    func atomicallyInstallShellHook(_ bytes: Data) throws
    func removeShellHook() throws
}

extension BrewCommandPathShimFileSystem {
    package func isInactiveAfterUninstall() throws -> Bool { false }
    package func atomicallyInstallShellHook(_ bytes: Data) throws {}
    package func removeShellHook() throws {}
}

package enum BrewCommandPathShimFileSystemError: Error, Equatable, Sendable {
    case serviceAccountUnavailable
    case unsafePath
    case invalidMetadata
    case readbackFailed
}

/// Darwin implementation used by the lifecycle executable.  The root is
/// injectable solely for focused tests; production uses the fixed paths.
package final class DarwinBrewCommandPathShimFileSystem: BrewCommandPathShimFileSystem, Sendable {
    private static let maximumAssetBytes = 1024 * 1024

    package struct RuntimeIdentityLookup: Sendable {
        package let userID: @Sendable () -> uid_t?
        package let groupID: @Sendable () -> gid_t?

        package init(userID: @escaping @Sendable () -> uid_t?, groupID: @escaping @Sendable () -> gid_t?) {
            self.userID = userID
            self.groupID = groupID
        }

        package static let system = Self(
            userID: { getpwnam("brewmdm")?.pointee.pw_uid },
            groupID: { getgrnam("brewmdm")?.pointee.gr_gid }
        )
    }

    private let rootDescriptor: Int32
    private let expectedUserID: uid_t
    private let expectedGroupID: gid_t
    private let runtimeUserID: uid_t
    private let runtimeGroupID: gid_t
    private let legacyRuntimeParentGroupID: gid_t
    private let legacyRetirementBeforeFinalReadback: @Sendable () throws -> Void

    package init(
        root: URL = URL(fileURLWithPath: "/", isDirectory: true),
        expectedUserID: uid_t = 0,
        expectedGroupID: gid_t = 0,
        runtimeUserID: uid_t? = nil,
        runtimeGroupID: gid_t? = nil,
        allowMissingRuntimeIdentity: Bool = false,
        runtimeIdentityLookup: RuntimeIdentityLookup = .system,
        legacyRuntimeParentGroupID: gid_t? = nil,
        legacyRetirementBeforeFinalReadback: @escaping @Sendable () throws -> Void = {}
    ) throws {
        let descriptor = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { throw Self.posixError() }
        var rootMetadata = stat()
        guard fstat(descriptor, &rootMetadata) == 0,
              (rootMetadata.st_mode & S_IFMT) == S_IFDIR,
              rootMetadata.st_uid == expectedUserID,
              (rootMetadata.st_mode & 0o6000) == 0,
              (rootMetadata.st_mode & 0o022) == 0
        else {
            Darwin.close(descriptor)
            throw BrewCommandPathShimFileSystemError.invalidMetadata
        }
        let resolvedRuntimeUserID: uid_t
        let resolvedRuntimeGroupID: gid_t
        let resolvedLegacyParentGroupID: gid_t
        do {
            resolvedRuntimeUserID = try runtimeUserID
                ?? Self.serviceUserID(lookup: runtimeIdentityLookup, allowMissing: allowMissingRuntimeIdentity)
            resolvedRuntimeGroupID = try runtimeGroupID
                ?? Self.serviceGroupID(lookup: runtimeIdentityLookup, allowMissing: allowMissingRuntimeIdentity)
            resolvedLegacyParentGroupID = try legacyRuntimeParentGroupID
                ?? Self.legacyRuntimeParentGroupID()
        } catch {
            Darwin.close(descriptor)
            throw error
        }
        rootDescriptor = descriptor
        self.expectedUserID = expectedUserID
        self.expectedGroupID = expectedGroupID
        self.runtimeUserID = resolvedRuntimeUserID
        self.runtimeGroupID = resolvedRuntimeGroupID
        self.legacyRuntimeParentGroupID = resolvedLegacyParentGroupID
        self.legacyRetirementBeforeFinalReadback = legacyRetirementBeforeFinalReadback
    }

    deinit { Darwin.close(rootDescriptor) }

    package func deactivateActivation() throws { try remove("private/etc/paths.d/00-brewmdm") }
    package func validateObserverAndTemplate() throws -> Data {
        try validateMetadata(
            at: "Library/Application Support/BrewMDM/brewmdm-command-observer",
            mode: 0o755
        )
        return try validatedBytes(
            at: "Library/Application Support/BrewMDM/brew-command-launcher",
            mode: 0o755
        )
    }
    package func atomicallyInstallLauncher(_ bytes: Data) throws { try atomic(bytes, at: "opt/brewmdm/bin/brew", mode: 0o755) }
    package func atomicallyWriteMarker(_ bytes: Data) throws { try atomic(bytes, at: "Library/Application Support/BrewMDM/brew-command-path-shim-state.v1", mode: 0o644) }
    package func retireLegacyHandoffRuntimeDirectory() throws {
        try withLegacyRuntimeParentDescriptor { parent in
            try retireLegacyRuntimeDirectory(parent: parent, leaf: "brewmdm")
        }
    }
    package func reconcileHandoffRuntimeDirectory() throws {
        try withParentDescriptor(of: BrewCommandPathShimRuntime.directoryRelativePath) { parent, leaf in
            var metadata = stat()
            var created = false
            if fstatat(parent, leaf, &metadata, AT_SYMLINK_NOFOLLOW) != 0 {
                guard errno == ENOENT, mkdirat(parent, leaf, 0o771) == 0
                else { throw Self.posixError() }
                created = true
            } else {
                guard (metadata.st_mode & S_IFMT) == S_IFDIR,
                      metadata.st_uid == expectedUserID,
                      metadata.st_gid == runtimeGroupID,
                      (metadata.st_mode & 0o7000) == 0,
                      (metadata.st_mode & 0o777) == 0o771
                else { throw BrewCommandPathShimFileSystemError.invalidMetadata }
            }
            let directory = openat(parent, leaf, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
            guard directory >= 0 else { throw Self.posixError() }
            defer { Darwin.close(directory) }
            if created {
                guard fchown(directory, expectedUserID, runtimeGroupID) == 0,
                      fchmod(directory, 0o771) == 0
                else { throw Self.posixError() }
            }
            guard fsync(directory) == 0,
                  fstat(directory, &metadata) == 0,
                  (metadata.st_mode & S_IFMT) == S_IFDIR,
                  metadata.st_uid == expectedUserID,
                  metadata.st_gid == runtimeGroupID,
                  (metadata.st_mode & 0o7000) == 0,
                  (metadata.st_mode & 0o777) == 0o771
            else { throw BrewCommandPathShimFileSystemError.invalidMetadata }
            var linkedMetadata = stat()
            guard fstatat(parent, leaf, &linkedMetadata, AT_SYMLINK_NOFOLLOW) == 0,
                  linkedMetadata.st_dev == metadata.st_dev,
                  linkedMetadata.st_ino == metadata.st_ino,
                  fsync(parent) == 0
            else { throw BrewCommandPathShimFileSystemError.readbackFailed }
        }
    }
    package func removeHandoffRuntimeDirectory() throws {
        try withParentDescriptor(of: BrewCommandPathShimRuntime.directoryRelativePath) {
            parent, leaf in
            try removeRuntimeDirectory(parent: parent, leaf: leaf)
        }
    }
    package func isInactiveAfterUninstall() throws -> Bool {
        for path in ["private/etc/paths.d/00-brewmdm", BrewCommandPathShimRuntime.directoryRelativePath] {
            do {
                let missing = try withParentDescriptor(of: path) { parent, leaf in
                    var metadata = stat()
                    if fstatat(parent, leaf, &metadata, AT_SYMLINK_NOFOLLOW) == 0 { return false }
                    guard errno == ENOENT else { throw Self.posixError() }
                    return true
                }
                if !missing { return false }
            } catch let error as POSIXError where error.code == .ENOENT {
                continue
            }
        }
        return (try? shellHookOwnership()) != .managed
    }

    package func atomicallyActivatePath(_ bytes: Data) throws { try atomic(bytes, at: "private/etc/paths.d/00-brewmdm", mode: 0o644) }
    package func uninstallToForwardingTombstone() throws { try atomic(Data("#!/bin/sh\nexec /opt/homebrew/bin/brew \"$@\"\n".utf8), at: "opt/brewmdm/bin/brew", mode: 0o755) }

    private enum ShellHookOwnership: Equatable {
        case absent
        case managed
        case foreign
    }

    /// A file that is not exactly a root-owned 0644 regular file carrying the
    /// managed marker is foreign: it is never replaced or removed.
    private func shellHookOwnership() throws -> ShellHookOwnership {
        do {
            let existing = try validatedBytes(at: BrewCommandShellHook.relativePath, mode: 0o644)
            return BrewCommandShellHook.isManaged(existing) ? .managed : .foreign
        } catch let error as POSIXError where error.code == .ENOENT {
            return .absent
        } catch is BrewCommandPathShimFileSystemError {
            return .foreign
        }
    }

    package func atomicallyInstallShellHook(_ bytes: Data) throws {
        guard try shellHookOwnership() != .foreign else {
            throw BrewCommandPathShimFileSystemError.unsafePath
        }
        try atomic(bytes, at: BrewCommandShellHook.relativePath, mode: 0o644)
    }

    package func removeShellHook() throws {
        // Anything unreadable or not ours is left alone: an administrator's
        // own file, or a symlink to one, must never fail an uninstall.
        guard (try? shellHookOwnership()) == .managed else { return }
        try remove(BrewCommandShellHook.relativePath)
    }

    /// Reads the lifecycle's fixed state only after validating every asset
    /// required for an active user-origin handoff. A marker is never enough to
    /// declare availability: missing, substituted, or mispermissioned assets
    /// make the stream explicitly unavailable instead of binding a socket.
    package func userOriginStatus() -> BrewCommandUserOriginStatus {
        let marker: Data
        do {
            marker = try validatedBytes(
                at: "Library/Application Support/BrewMDM/brew-command-path-shim-state.v1",
                mode: 0o644
            )
        } catch let error as POSIXError where error.code == .ENOENT {
            return .shimAbsent
        } catch {
            return .shimInvalid
        }
        if marker == BrewCommandPathShimStatus.externalManagerPresent.markerBytes {
            return .externalManagerPresent
        }
        if marker == BrewCommandPathShimStatus.collisionCheckUnavailable.markerBytes {
            return .collisionCheckUnavailable
        }
        guard marker == BrewCommandPathShimStatus.available.markerBytes else {
            return .shimInvalid
        }
        do {
            try validateMetadata(
                at: "Library/Application Support/BrewMDM/brewmdm-command-observer",
                mode: 0o755
            )
            let template = try validatedBytes(
                at: "Library/Application Support/BrewMDM/brew-command-launcher",
                mode: 0o755
            )
            let installed = try validatedBytes(at: "opt/brewmdm/bin/brew", mode: 0o755)
            guard installed == template else { return .shimInvalid }
            let activation = try validatedBytes(at: "private/etc/paths.d/00-brewmdm", mode: 0o644)
            guard activation == BrewCommandPathShimActivation.bytes else { return .shimInvalid }
            try validateHandoffRuntimeDirectory()
            return .available
        } catch {
            return .shimInvalid
        }
    }

    /// The fixed paths `reconcile()` walks during a package install, relative
    /// to the injected root: the activation it may have to remove, the marker
    /// it writes, and the assets it reads first.
    ///
    /// The dedicated handoff directory is included so the production-root
    /// check walks its actual fixed `/private/var/db` ancestor chain. The leaf
    /// is allowed to be absent because only an available collision probe may
    /// provision it; an unavailable probe keeps the shim inert.
    package static let installPathRelativePaths = [
        "Library/Application Support/BrewMDM/brewmdm-command-observer",
        "Library/Application Support/BrewMDM/brew-command-launcher",
        "Library/Application Support/BrewMDM/brew-command-path-shim-state.v1",
        "private/etc/paths.d/00-brewmdm",
        "opt/brewmdm/bin/brew",
        BrewCommandPathShimRuntime.directoryRelativePath,
    ]

    /// Walks the parent directories of every path above and throws on the
    /// first that fails the safety invariant, ignoring parents that are merely
    /// absent -- those are created on demand.
    ///
    /// This exists so the invariant can be asserted against a REAL filesystem
    /// without also asserting anything about the shim assets themselves.
    /// Reading it through `userOriginStatus()` conflates the two, so that test
    /// could pass or fail for reasons unrelated to the walk -- the same
    /// blindness that let this ship: every other fixture injects a temporary
    /// root it built itself, where every parent matches by construction.
    package func validateInstallPathParents() throws {
        for relative in Self.installPathRelativePaths {
            do {
                try withParentDescriptor(of: relative) { _, _ in }
            } catch let error as POSIXError where error.code == .ENOENT {
                continue
            }
        }
    }

    /// Exercises the production runtime parent independently of shim assets or
    /// the service account's presence. This reaches `/private/var/db` even when
    /// the dedicated runtime leaf has not been provisioned.
    package func validateHandoffRuntimeParent() throws {
        try withParentDescriptor(of: BrewCommandPathShimRuntime.directoryRelativePath) {
            _, _ in
        }
    }

    private func validatedBytes(at relative: String, mode: mode_t) throws -> Data {
        try withParentDescriptor(of: relative) { parent, leaf in
            let descriptor = openat(parent, leaf, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
            guard descriptor >= 0 else { throw Self.posixError() }
            defer { Darwin.close(descriptor) }
            var metadata = stat()
            guard fstat(descriptor, &metadata) == 0 else { throw Self.posixError() }
            try validate(metadata, mode: mode)
            return try readAll(from: descriptor)
        }
    }

    private func validateMetadata(at relative: String, mode: mode_t) throws {
        try withParentDescriptor(of: relative) { parent, leaf in
            let descriptor = openat(parent, leaf, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
            guard descriptor >= 0 else { throw Self.posixError() }
            defer { Darwin.close(descriptor) }
            var metadata = stat()
            guard fstat(descriptor, &metadata) == 0 else { throw Self.posixError() }
            try validate(metadata, mode: mode)
        }
    }

    private func validate(_ metadata: stat, mode: mode_t) throws {
        guard (metadata.st_mode & S_IFMT) == S_IFREG,
              metadata.st_uid == expectedUserID,
              metadata.st_gid == expectedGroupID,
              (metadata.st_mode & 0o6000) == 0,
              (metadata.st_mode & 0o777) == mode
        else { throw BrewCommandPathShimFileSystemError.invalidMetadata }
    }

    private func validateHandoffRuntimeDirectory() throws {
        try withParentDescriptor(of: BrewCommandPathShimRuntime.directoryRelativePath) {
            parent, leaf in
            let directory = openat(parent, leaf, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
            guard directory >= 0 else { throw Self.posixError() }
            defer { Darwin.close(directory) }
            var metadata = stat()
            guard fstat(directory, &metadata) == 0,
                  (metadata.st_mode & S_IFMT) == S_IFDIR,
                  metadata.st_uid == expectedUserID,
                  metadata.st_gid == runtimeGroupID,
                  (metadata.st_mode & 0o7000) == 0,
                  (metadata.st_mode & 0o777) == 0o771
            else { throw BrewCommandPathShimFileSystemError.invalidMetadata }
        }
    }

    /// The historical parent is writable by the `daemon` group, so deleting
    /// its `brewmdm` entry by pathname would retain an unavoidable substitution
    /// race. Retire only the exact opened directory: remove the exact socket by
    /// descriptor, revoke all service/unprivileged access, and leave the inert
    /// root-only leaf in place. Repeated upgrades accept that retired state.
    private func retireLegacyRuntimeDirectory(parent: Int32, leaf: String) throws {
        var linkedMetadata = stat()
        if fstatat(parent, leaf, &linkedMetadata, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return }
            throw Self.posixError()
        }
        guard (linkedMetadata.st_mode & S_IFMT) == S_IFDIR else {
            throw BrewCommandPathShimFileSystemError.unsafePath
        }
        let directory = openat(
            parent,
            leaf,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
        )
        guard directory >= 0 else { throw Self.posixError() }
        defer { Darwin.close(directory) }
        var openedMetadata = stat()
        guard fstat(directory, &openedMetadata) == 0,
              openedMetadata.st_dev == linkedMetadata.st_dev,
              openedMetadata.st_ino == linkedMetadata.st_ino,
              openedMetadata.st_uid == expectedUserID,
              openedMetadata.st_gid == runtimeGroupID,
              (openedMetadata.st_mode & 0o7000) == 0,
              [mode_t(0o771), mode_t(0o700)].contains(openedMetadata.st_mode & 0o777)
        else { throw BrewCommandPathShimFileSystemError.invalidMetadata }

        try removeRuntimeSocketIfPresent(from: directory)
        guard fchmod(directory, 0o700) == 0,
              fsync(directory) == 0,
              fstat(directory, &openedMetadata) == 0,
              openedMetadata.st_uid == expectedUserID,
              openedMetadata.st_gid == runtimeGroupID,
              (openedMetadata.st_mode & 0o7777) == 0o700
        else { throw BrewCommandPathShimFileSystemError.readbackFailed }
        try legacyRetirementBeforeFinalReadback()
        var finalLinkedMetadata = stat()
        guard fstatat(parent, leaf, &finalLinkedMetadata, AT_SYMLINK_NOFOLLOW) == 0,
              finalLinkedMetadata.st_dev == openedMetadata.st_dev,
              finalLinkedMetadata.st_ino == openedMetadata.st_ino,
              (finalLinkedMetadata.st_mode & S_IFMT) == S_IFDIR,
              finalLinkedMetadata.st_uid == expectedUserID,
              finalLinkedMetadata.st_gid == runtimeGroupID,
              (finalLinkedMetadata.st_mode & 0o7777) == 0o700
        else { throw BrewCommandPathShimFileSystemError.readbackFailed }
    }

    /// Removes only the exact runtime directory and exact service-owned socket.
    /// All opens are descriptor-relative and no-follow. Unexpected children or
    /// metadata are left in place and reported as unsafe.
    private func removeRuntimeDirectory(parent: Int32, leaf: String) throws {
        var linkedMetadata = stat()
        if fstatat(parent, leaf, &linkedMetadata, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return }
            throw Self.posixError()
        }
        guard (linkedMetadata.st_mode & S_IFMT) == S_IFDIR else {
            throw BrewCommandPathShimFileSystemError.unsafePath
        }
        let directory = openat(
            parent,
            leaf,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
        )
        guard directory >= 0 else { throw Self.posixError() }
        defer { Darwin.close(directory) }

        var openedMetadata = stat()
        guard fstat(directory, &openedMetadata) == 0,
              openedMetadata.st_dev == linkedMetadata.st_dev,
              openedMetadata.st_ino == linkedMetadata.st_ino,
              (openedMetadata.st_mode & S_IFMT) == S_IFDIR,
              openedMetadata.st_uid == expectedUserID,
              openedMetadata.st_gid == runtimeGroupID,
              (openedMetadata.st_mode & 0o7000) == 0,
              (openedMetadata.st_mode & 0o777) == 0o771
        else { throw BrewCommandPathShimFileSystemError.invalidMetadata }

        try removeRuntimeSocketIfPresent(from: directory)

        guard fstatat(parent, leaf, &linkedMetadata, AT_SYMLINK_NOFOLLOW) == 0,
              linkedMetadata.st_dev == openedMetadata.st_dev,
              linkedMetadata.st_ino == openedMetadata.st_ino,
              unlinkat(parent, leaf, AT_REMOVEDIR) == 0,
              fsync(parent) == 0
        else { throw BrewCommandPathShimFileSystemError.readbackFailed }
        if fstatat(parent, leaf, &linkedMetadata, AT_SYMLINK_NOFOLLOW) == 0 || errno != ENOENT {
            throw BrewCommandPathShimFileSystemError.readbackFailed
        }
    }

    private func removeRuntimeSocketIfPresent(from directory: Int32) throws {
        var socketMetadata = stat()
        if fstatat(
            directory,
            BrewCommandPathShimRuntime.socketLeaf,
            &socketMetadata,
            AT_SYMLINK_NOFOLLOW
        ) == 0 {
            guard (socketMetadata.st_mode & S_IFMT) == S_IFSOCK,
                  socketMetadata.st_uid == runtimeUserID,
                  socketMetadata.st_gid == runtimeGroupID,
                  (socketMetadata.st_mode & 0o7000) == 0,
                  (socketMetadata.st_mode & 0o777) == 0o666,
                  unlinkat(directory, BrewCommandPathShimRuntime.socketLeaf, 0) == 0
            else { throw BrewCommandPathShimFileSystemError.invalidMetadata }
            if fstatat(
                directory,
                BrewCommandPathShimRuntime.socketLeaf,
                &socketMetadata,
                AT_SYMLINK_NOFOLLOW
            ) == 0 || errno != ENOENT {
                throw BrewCommandPathShimFileSystemError.readbackFailed
            }
        } else if errno != ENOENT {
            throw Self.posixError()
        }
    }

    /// The historical parent is intentionally not accepted by the general
    /// safe-path walker: stock macOS makes `/private/var/run` root:daemon 0775.
    /// This one-purpose bridge opens it from the already-validated
    /// `/private/var` descriptor, requires that exact historical metadata, and
    /// exposes only the held descriptor to legacy cleanup.
    private func withLegacyRuntimeParentDescriptor<T>(
        _ body: (Int32) throws -> T
    ) throws -> T {
        try withParentDescriptor(of: "private/var/run") { parent, leaf in
            let directory = openat(
                parent,
                leaf,
                O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
            )
            guard directory >= 0 else { throw Self.posixError() }
            defer { Darwin.close(directory) }
            var metadata = stat()
            guard fstat(directory, &metadata) == 0,
                  (metadata.st_mode & S_IFMT) == S_IFDIR,
                  metadata.st_uid == expectedUserID,
                  metadata.st_gid == legacyRuntimeParentGroupID,
                  (metadata.st_mode & 0o6000) == 0,
                  (metadata.st_mode & 0o777) == 0o775
            else { throw BrewCommandPathShimFileSystemError.invalidMetadata }
            return try body(directory)
        }
    }

    private func atomic(_ bytes: Data, at relative: String, mode: mode_t) throws {
        guard bytes.count <= Self.maximumAssetBytes else {
            throw BrewCommandPathShimFileSystemError.invalidMetadata
        }
        try withParentDescriptor(
            of: relative,
            createMissingDirectories: relative.utf8.starts(with: "opt/brewmdm/bin/".utf8)
        ) { parent, leaf in
            let temporary = ".brewmdm-\(UUID().uuidString)"
            var temporaryExists = true
            var descriptor = openat(
                parent,
                temporary,
                O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,
                mode
            )
            guard descriptor >= 0 else { throw Self.posixError() }
            defer {
                if descriptor >= 0 { Darwin.close(descriptor) }
                if temporaryExists { _ = unlinkat(parent, temporary, 0) }
            }
            guard fchmod(descriptor, mode) == 0,
                  fchown(descriptor, expectedUserID, expectedGroupID) == 0
            else { throw Self.posixError() }
            try writeAll(bytes, to: descriptor)
            guard fsync(descriptor) == 0 else { throw Self.posixError() }
            var writtenMetadata = stat()
            guard fstat(descriptor, &writtenMetadata) == 0 else { throw Self.posixError() }
            try validate(writtenMetadata, mode: mode)
            guard Darwin.close(descriptor) == 0 else { throw Self.posixError() }
            descriptor = -1
            guard renameat(parent, temporary, parent, leaf) == 0 else { throw Self.posixError() }
            temporaryExists = false
            guard fsync(parent) == 0 else { throw Self.posixError() }

            let installed = openat(parent, leaf, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
            guard installed >= 0 else { throw Self.posixError() }
            defer { Darwin.close(installed) }
            var installedMetadata = stat()
            guard fstat(installed, &installedMetadata) == 0 else { throw Self.posixError() }
            try validate(installedMetadata, mode: mode)
            guard installedMetadata.st_dev == writtenMetadata.st_dev,
                  installedMetadata.st_ino == writtenMetadata.st_ino,
                  try readAll(from: installed) == bytes
            else { throw BrewCommandPathShimFileSystemError.readbackFailed }
        }
    }

    private func remove(_ relative: String) throws {
        try withParentDescriptor(of: relative) { parent, leaf in
            var metadata = stat()
            if fstatat(parent, leaf, &metadata, AT_SYMLINK_NOFOLLOW) != 0 {
                if errno == ENOENT { return }
                throw Self.posixError()
            }
            guard (metadata.st_mode & S_IFMT) == S_IFREG else {
                throw BrewCommandPathShimFileSystemError.unsafePath
            }
            guard unlinkat(parent, leaf, 0) == 0,
                  fsync(parent) == 0
            else { throw Self.posixError() }
            if fstatat(parent, leaf, &metadata, AT_SYMLINK_NOFOLLOW) == 0 || errno != ENOENT {
                throw BrewCommandPathShimFileSystemError.readbackFailed
            }
        }
    }

    private func withParentDescriptor<T>(
        of relative: String,
        createMissingDirectories: Bool = false,
        _ body: (Int32, String) throws -> T
    ) throws -> T {
        let components = relative.unicodeScalars.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard components.count >= 2,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })
        else { throw BrewCommandPathShimFileSystemError.unsafePath }
        var descriptor = dup(rootDescriptor)
        guard descriptor >= 0 else { throw Self.posixError() }
        defer { Darwin.close(descriptor) }
        for component in components.dropLast() {
            var next = openat(descriptor, component, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
            if next < 0, errno == ENOENT, createMissingDirectories {
                guard mkdirat(descriptor, component, 0o755) == 0 else { throw Self.posixError() }
                next = openat(descriptor, component, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
                guard next >= 0,
                      fchmod(next, 0o755) == 0,
                      fchown(next, expectedUserID, expectedGroupID) == 0,
                      fsync(descriptor) == 0
                else {
                    if next >= 0 { Darwin.close(next) }
                    throw Self.posixError()
                }
            }
            guard next >= 0 else { throw Self.posixError() }
            var metadata = stat()
            // The invariant is that no principal other than `expectedUserID`
            // can modify any component of the path, so the group and other
            // write bits are what matter and the owning GROUP does not.
            // Demanding `st_gid == expectedGroupID` here asserts something
            // stronger and wrong: `/Library/Application Support` is
            // `root:admin` on stock macOS, which rejected every shim asset one
            // level above its target and meant the shim could never activate
            // on any Mac. Leaf files stay strict -- the shim creates those and
            // chowns them itself.
            guard fstat(next, &metadata) == 0,
                  (metadata.st_mode & S_IFMT) == S_IFDIR,
                  metadata.st_uid == expectedUserID,
                  (metadata.st_mode & 0o6000) == 0,
                  (metadata.st_mode & 0o022) == 0
            else {
                Darwin.close(next)
                throw BrewCommandPathShimFileSystemError.invalidMetadata
            }
            Darwin.close(descriptor)
            descriptor = next
        }
        return try body(descriptor, components.last!)
    }

    private func writeAll(_ bytes: Data, to descriptor: Int32) throws {
        try bytes.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(
                    descriptor,
                    raw.baseAddress?.advanced(by: offset),
                    raw.count - offset
                )
                if written < 0, errno == EINTR { continue }
                guard written > 0 else { throw Self.posixError() }
                offset += written
            }
        }
    }

    private func readAll(from descriptor: Int32) throws -> Data {
        guard lseek(descriptor, 0, SEEK_SET) >= 0 else { throw Self.posixError() }
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = buffer.withUnsafeMutableBytes {
                Darwin.read(descriptor, $0.baseAddress, $0.count)
            }
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw Self.posixError() }
            if count == 0 { return result }
            guard result.count + count <= Self.maximumAssetBytes else {
                throw BrewCommandPathShimFileSystemError.invalidMetadata
            }
            result.append(contentsOf: buffer.prefix(count))
        }
    }

    private static func posixError() -> POSIXError {
        POSIXError(.init(rawValue: errno) ?? .EIO)
    }

    private static func serviceUserID(lookup: RuntimeIdentityLookup, allowMissing: Bool) throws -> uid_t {
        guard let userID = lookup.userID() else {
            if allowMissing { return uid_t.max }
            throw BrewCommandPathShimFileSystemError.serviceAccountUnavailable
        }
        return userID
    }

    private static func serviceGroupID(lookup: RuntimeIdentityLookup, allowMissing: Bool) throws -> gid_t {
        guard let groupID = lookup.groupID() else {
            if allowMissing { return gid_t.max }
            throw BrewCommandPathShimFileSystemError.serviceAccountUnavailable
        }
        return groupID
    }

    private static func legacyRuntimeParentGroupID() throws -> gid_t {
        guard let group = getgrnam("daemon") else { throw posixError() }
        return group.pointee.gr_gid
    }
}

package struct BrewCommandPathShimLifecycle: BrewCommandPathShimReconciling, Sendable {
    private let probe: any BrewCommandPathShimProbe
    private let files: any BrewCommandPathShimFileSystem

    package init(
        probe: any BrewCommandPathShimProbe,
        files: any BrewCommandPathShimFileSystem
    ) {
        self.probe = probe
        self.files = files
    }

    package func reconcile(
        recordFailure: (BrewCommandPathShimFailure) -> Void = { _ in }
    ) throws -> BrewCommandPathShimStatus {
        // Legacy retirement is independent. A hostile obsolete entry cannot
        // deny a safe fixed-runtime activation, and this optional reconciliation
        // runs only after the core install transaction has committed.
        try? files.retireLegacyHandoffRuntimeDirectory()

        let status: BrewCommandPathShimStatus
        do {
            switch try probe.collision() {
            case .absent: status = .available
            case .externalManagerPresent: status = .externalManagerPresent
            case .unavailable(let reason):
                recordFailure(reason)
                status = .collisionCheckUnavailable
            }
        } catch {
            recordFailure(.collisionProbeUnavailable)
            status = .collisionCheckUnavailable
        }

        guard status == .available else {
            // Deactivation, marker publication, and BMA-0045's fixed runtime
            // provisioning are independent. Any failure stays failure-open for
            // PackageKit, while a known collision still prevents activation.
            var degraded = false
            do { try files.deactivateActivation() } catch {
                recordFailure(.deactivationFailed)
                degraded = true
            }
            try? files.removeShellHook()
            do { try files.atomicallyWriteMarker(status.markerBytes) } catch {
                recordFailure(.statusPublicationFailed)
                degraded = true
            }
            try? files.reconcileHandoffRuntimeDirectory()
            return degraded ? .collisionCheckUnavailable : status
        }

        do {
            let launcher = try files.validateObserverAndTemplate()
            try files.atomicallyInstallLauncher(launcher)
            try files.atomicallyWriteMarker(status.markerBytes)
            // The fixed directory method performs exact metadata and linked
            // descriptor readback. paths.d activation is deliberately last.
            try files.reconcileHandoffRuntimeDirectory()
            try files.atomicallyActivatePath(BrewCommandPathShimActivation.bytes)
        } catch {
            recordFailure(.activationReconciliationFailed)
            try? files.deactivateActivation()
            try? files.removeShellHook()
            try? files.atomicallyWriteMarker(
                BrewCommandPathShimStatus.collisionCheckUnavailable.markerBytes
            )
            return .collisionCheckUnavailable
        }
        // PATH order alone cannot keep the launcher first once a user's own
        // profile runs Homebrew's shell setup, so the zsh hook follows
        // activation. It is optional: a failure leaves the shim active.
        do { try files.atomicallyInstallShellHook(BrewCommandShellHook.bytes) } catch {
            recordFailure(.shellHookUnavailable)
        }
        return .available
    }

    package func isInactiveAfterUninstall() throws -> Bool {
        try files.isInactiveAfterUninstall()
    }

    package func uninstallToTombstone() throws {
        var firstError: (any Error)?
        do { try files.deactivateActivation() } catch { firstError = error }
        do { try files.removeShellHook() } catch {
            if firstError == nil { firstError = error }
        }
        do { try files.uninstallToForwardingTombstone() } catch {
            if firstError == nil { firstError = error }
        }
        do { try files.removeHandoffRuntimeDirectory() } catch {
            if firstError == nil { firstError = error }
        }
        // The old parent is group-writable by design. A substituted legacy
        // entry is ignored after the no-follow cleanup rejects it, so it cannot
        // turn an otherwise valid uninstall into an attacker-controlled DoS.
        try? files.retireLegacyHandoffRuntimeDirectory()
        if let firstError { throw firstError }
    }
}

private struct BrewMDMNoopCommandPathShimLifecycle: BrewCommandPathShimReconciling {
    func reconcile(recordFailure: (BrewCommandPathShimFailure) -> Void) throws -> BrewCommandPathShimStatus {
        .collisionCheckUnavailable
    }
    func uninstallToTombstone() throws {}
}

package protocol BrewMDMDeviceIdentityKeyRemoving: Sendable {
    func removeDeviceIdentityKeyIfPresent() throws
}

package struct BrewMDMSystemKeychainDeviceIdentityKeyRemovalQuery: Equatable, Sendable {
    package static let applicationTag =
        "\(BrewMDMAgentBuild.variant.productIdentifierPrefix).root-helper.device-identity.v1"
    package static let systemKeychainPath = "/Library/Keychains/System.keychain"

    package let applicationTag: String
    package let systemKeychainPath: String

    package init(
        applicationTag: String = Self.applicationTag,
        systemKeychainPath: String = Self.systemKeychainPath
    ) {
        self.applicationTag = applicationTag
        self.systemKeychainPath = systemKeychainPath
    }
}

package enum BrewMDMSystemKeychainDeviceIdentityKeyRemoval {
    package static func remove<Keychain>(
        query: BrewMDMSystemKeychainDeviceIdentityKeyRemovalQuery = .init(),
        openKeychain: (String) throws -> Keychain,
        delete: (Keychain, Data) throws -> OSStatus
    ) throws {
        let keychain = try openKeychain(query.systemKeychainPath)
        let status = try delete(keychain, Data(query.applicationTag.utf8))
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw BrewMDMSystemKeychainDeviceIdentityKeyRemovalError.deletionFailed(status)
        }
    }
}

package enum BrewMDMSystemKeychainDeviceIdentityKeyRemovalError: Error, Equatable, Sendable {
    case deletionFailed(OSStatus)
}

package final class DarwinBrewMDMSystemKeychainDeviceIdentityKeyRemover:
    BrewMDMDeviceIdentityKeyRemoving,
    Sendable
{
    package init() {}

    package func removeDeviceIdentityKeyIfPresent() throws {
        try BrewMDMSystemKeychainDeviceIdentityKeyRemoval.remove(
            openKeychain: { path in
                var keychain: SecKeychain?
                guard SecKeychainOpen(path, &keychain) == errSecSuccess,
                      let keychain
                else {
                    throw BrewMDMSystemKeychainDeviceIdentityKeyRemovalError.deletionFailed(
                        errSecNoSuchKeychain
                    )
                }
                return keychain
            },
            delete: { keychain, applicationTag in
                let query: [CFString: Any] = [
                    kSecClass: kSecClassKey,
                    kSecAttrApplicationTag: applicationTag,
                    kSecMatchSearchList: [keychain] as CFArray,
                ]
                return SecItemDelete(query as CFDictionary)
            }
        )
    }
}

package protocol BrewMDMInstallLifecycleStageRecording: Sendable {
    func record(_ stage: BrewMDMInstallLifecycleStage)
}

package final class BrewMDMInstallLifecycleStageRecorder:
    BrewMDMInstallLifecycleStageRecording,
    Sendable
{
    private let storedStage: Mutex<BrewMDMInstallLifecycleStage>

    package init(initialStage: BrewMDMInstallLifecycleStage = .admission) {
        storedStage = Mutex(initialStage)
    }

    package var stage: BrewMDMInstallLifecycleStage {
        storedStage.withLock { $0 }
    }

    package func record(_ stage: BrewMDMInstallLifecycleStage) {
        storedStage.withLock { $0 = stage }
    }
}

private struct BrewMDMDiscardingInstallLifecycleStageRecorder:
    BrewMDMInstallLifecycleStageRecording,
    Sendable
{
    func record(_: BrewMDMInstallLifecycleStage) {}
}

private struct BrewMDMDiscardingDeviceIdentityKeyRemover:
    BrewMDMDeviceIdentityKeyRemoving,
    Sendable
{
    func removeDeviceIdentityKeyIfPresent() throws {}
}

package enum BrewMDMHomebrewOwnershipRestorationPlanError: Error, Equatable, Sendable {
    case unsafeSnapshot
}

/// Produces the complete uninstall ownership target from the installation
/// snapshot and the current fixed-prefix tree. Entries created after migration
/// inherit the original prefix-root owner/group. Replaced entries do too; only
/// a stable identity present in both snapshots retains its original owner, and
/// a hard link added since to such an inode restores to that same owner.
package enum BrewMDMHomebrewOwnershipRestorationPlan {
    private static let prefix = "/opt/homebrew"
    private static let brewExecutable = "/opt/homebrew/bin/brew"
    private static let serviceAccount = "brewmdm"

    package static func make(
        original: HomebrewOwnershipSnapshot,
        current: HomebrewOwnershipSnapshot,
        recordedPrefixVolumeUUID: UUID,
        currentPrefixVolumeUUID: UUID
    ) throws -> HomebrewOwnershipSnapshot {
        let originalByPath = try index(original)
        let currentByPath = try index(current)
        guard let originalRoot = originalByPath[Data(prefix.utf8)],
              let currentRoot = currentByPath[Data(prefix.utf8)],
              originalRoot.kind == .directory,
              currentRoot.kind == .directory,
              let originalRootIdentity = originalRoot.stableIdentity,
              let currentRootIdentity = currentRoot.stableIdentity,
              recordedPrefixVolumeUUID == currentPrefixVolumeUUID,
              originalRootIdentity.inode == currentRootIdentity.inode,
              currentByPath[Data(brewExecutable.utf8)]?.kind == .regularFile,
              let fallbackOwnerID = originalRoot.ownerID,
              let fallbackGroupID = originalRoot.groupID
        else {
            throw BrewMDMHomebrewOwnershipRestorationPlanError.unsafeSnapshot
        }

        let serviceOwnerIDs = Set(current.entries.compactMap { entry in
            entry.owner == serviceAccount ? entry.ownerID : nil
        })
        let serviceGroupIDs = Set(current.entries.compactMap { entry in
            entry.group == serviceAccount ? entry.groupID : nil
        })
        guard identityIsSafe(
            name: originalRoot.owner,
            identifier: fallbackOwnerID,
            serviceIdentifiers: serviceOwnerIDs
        ), identityIsSafe(
            name: originalRoot.group,
            identifier: fallbackGroupID,
            serviceIdentifiers: serviceGroupIDs
        ) else {
            throw BrewMDMHomebrewOwnershipRestorationPlanError.unsafeSnapshot
        }

        // A volume may change a name's normalisation. Only use a spelling
        // match on the verified volume when the recorded inode also matches.
        let spellings = Dictionary(grouping: original.entries, by: \.path)
        func recordedOwner(for entry: HomebrewOwnershipEntry) -> HomebrewOwnershipEntry? {
            guard let inode = entry.stableIdentity?.inode else { return nil }
            if let exact = originalByPath[entry.pathBytes], exact.stableIdentity?.inode == inode { return exact }
            return spellings[entry.path]?.first { $0.stableIdentity?.inode == inode && $0.kind == entry.kind }
        }

        // A regular file's hard links share one owner. When any current link
        // of an inode is a path the original snapshot recorded for it, every
        // link of that inode, including one added since, restores to that
        // recorded owner.
        var sharedInodeOwners: [HomebrewOwnershipStableIdentity: HomebrewOwnershipEntry] = [:]
        for currentEntry in current.entries where currentEntry.kind == .regularFile {
            guard let identity = currentEntry.stableIdentity,
                  sharedInodeOwners[identity] == nil,
                  let originalEntry = recordedOwner(for: currentEntry),
                  originalEntry.kind == currentEntry.kind,
                  originalEntry.stableIdentity?.inode == identity.inode
            else {
                continue
            }
            sharedInodeOwners[identity] = originalEntry
        }

        let entries = try current.entries.map { currentEntry in
            let originalEntry = recordedOwner(for: currentEntry)
            let retainsOriginalIdentity = originalEntry?.kind == currentEntry.kind
                && originalEntry?.stableIdentity?.inode == currentEntry.stableIdentity?.inode
            let sharedInodeOwner = currentEntry.kind == .regularFile
                ? currentEntry.stableIdentity.flatMap { sharedInodeOwners[$0] }
                : nil
            let ownerSource = if retainsOriginalIdentity, let originalEntry {
                originalEntry
            } else if let sharedInodeOwner {
                sharedInodeOwner
            } else {
                originalRoot
            }
            guard let sourceOwnerID = ownerSource.ownerID,
                  let sourceGroupID = ownerSource.groupID
            else {
                throw BrewMDMHomebrewOwnershipRestorationPlanError.unsafeSnapshot
            }

            let targetOwner: (name: String, identifier: UInt32)
            if identityIsSafe(
                name: ownerSource.owner,
                identifier: sourceOwnerID,
                serviceIdentifiers: serviceOwnerIDs
            ) {
                targetOwner = (ownerSource.owner, sourceOwnerID)
            } else {
                targetOwner = (originalRoot.owner, fallbackOwnerID)
            }
            let targetGroup: (name: String, identifier: UInt32)
            if identityIsSafe(
                name: ownerSource.group,
                identifier: sourceGroupID,
                serviceIdentifiers: serviceGroupIDs
            ) {
                targetGroup = (ownerSource.group, sourceGroupID)
            } else {
                targetGroup = (originalRoot.group, fallbackGroupID)
            }
            guard identityIsSafe(
                name: targetOwner.name,
                identifier: targetOwner.identifier,
                serviceIdentifiers: serviceOwnerIDs
            ), identityIsSafe(
                name: targetGroup.name,
                identifier: targetGroup.identifier,
                serviceIdentifiers: serviceGroupIDs
            ) else {
                throw BrewMDMHomebrewOwnershipRestorationPlanError.unsafeSnapshot
            }

            return HomebrewOwnershipEntry(
                path: currentEntry.path,
                kind: currentEntry.kind,
                owner: targetOwner.name,
                group: targetGroup.name,
                ownerID: targetOwner.identifier,
                groupID: targetGroup.identifier,
                stableIdentity: currentEntry.stableIdentity
            )
        }
        return HomebrewOwnershipSnapshot(entries: entries)
    }

    package static func matchesExactReadback(
        expected: HomebrewOwnershipSnapshot,
        observed: HomebrewOwnershipSnapshot
    ) -> Bool {
        guard !expected.entries.isEmpty,
              expected.entries.count == observed.entries.count,
              let expectedByPath = try? index(expected),
              let observedByPath = try? index(observed)
        else {
            return false
        }
        return expectedByPath.allSatisfy { path, expectedEntry in
            guard let observedEntry = observedByPath[path] else { return false }
            return expectedEntry.kind == observedEntry.kind
                && expectedEntry.ownerID == observedEntry.ownerID
                && expectedEntry.groupID == observedEntry.groupID
                && expectedEntry.stableIdentity == observedEntry.stableIdentity
        }
    }

    private static func index(
        _ snapshot: HomebrewOwnershipSnapshot
    ) throws -> [Data: HomebrewOwnershipEntry] {
        guard !snapshot.entries.isEmpty else {
            throw BrewMDMHomebrewOwnershipRestorationPlanError.unsafeSnapshot
        }
        var entries: [Data: HomebrewOwnershipEntry] = [:]
        for entry in snapshot.entries {
            guard isWithinPrefix(entry.path),
                  entry.kind != .other,
                  entry.ownerID != nil,
                  entry.groupID != nil,
                  entry.stableIdentity != nil,
                  entries.updateValue(entry, forKey: entry.pathBytes) == nil
            else {
                throw BrewMDMHomebrewOwnershipRestorationPlanError.unsafeSnapshot
            }
        }
        return entries
    }

    private static func identityIsSafe(
        name: String,
        identifier: UInt32,
        serviceIdentifiers: Set<UInt32>
    ) -> Bool {
        if name == serviceAccount { return false }
        return !name.isEmpty || !serviceIdentifiers.contains(identifier)
    }

    private static func isWithinPrefix(_ path: String) -> Bool {
        HomebrewOwnershipEntry.relativeComponents(of: path, under: prefix) != nil
    }
}

/// Composition root for the two fixed installation operations.
///
/// No path, account, group, command, or argv enters this type. The account
/// lifecycle must reach an independently read-back exact state before the
/// descriptor-relative Homebrew migration is allowed to start.
package struct BrewMDMInstallLifecycle: Sendable {
    private static let prefix = "/opt/homebrew"
    private static let brewExecutable = "/opt/homebrew/bin/brew"
    private static let serviceAccount = "brewmdm"

    private let serviceSystem: any BrewMDMServiceAccountSystem
    private let ownershipSystem: any HomebrewOwnershipMigrationSystem
    private let stateStore: any BrewMDMInstallStateStoring
    private let deviceIdentityKeyRemover: any BrewMDMDeviceIdentityKeyRemoving
    private let endpointLogStatusArtifactRemover: any BrewMDMEndpointLogStatusArtifactRemoving
    private let stageRecorder: any BrewMDMInstallLifecycleStageRecording
    private let commandPathShimFactory:
        @Sendable () throws -> any BrewCommandPathShimReconciling
    private let commandPathShimFailureRecorder: @Sendable (String) -> Void

    package init(
        serviceSystem: any BrewMDMServiceAccountSystem,
        ownershipSystem: any HomebrewOwnershipMigrationSystem,
        stateStore: any BrewMDMInstallStateStoring,
        deviceIdentityKeyRemover: any BrewMDMDeviceIdentityKeyRemoving =
            BrewMDMDiscardingDeviceIdentityKeyRemover(),
        endpointLogStatusArtifactRemover: any BrewMDMEndpointLogStatusArtifactRemoving =
            BrewMDMDiscardingEndpointLogStatusArtifactRemover(),
        commandPathShim: any BrewCommandPathShimReconciling = BrewMDMNoopCommandPathShimLifecycle(),
        commandPathShimFailureRecorder: @escaping @Sendable (String) -> Void = { _ in },
        stageRecorder: any BrewMDMInstallLifecycleStageRecording =
            BrewMDMDiscardingInstallLifecycleStageRecorder()
    ) {
        self.serviceSystem = serviceSystem
        self.ownershipSystem = ownershipSystem
        self.stateStore = stateStore
        self.deviceIdentityKeyRemover = deviceIdentityKeyRemover
        self.endpointLogStatusArtifactRemover = endpointLogStatusArtifactRemover
        self.stageRecorder = stageRecorder
        self.commandPathShimFailureRecorder = commandPathShimFailureRecorder
        commandPathShimFactory = { commandPathShim }
    }

    package init(
        serviceSystem: any BrewMDMServiceAccountSystem,
        ownershipSystem: any HomebrewOwnershipMigrationSystem,
        stateStore: any BrewMDMInstallStateStoring,
        deviceIdentityKeyRemover: any BrewMDMDeviceIdentityKeyRemoving =
            BrewMDMDiscardingDeviceIdentityKeyRemover(),
        endpointLogStatusArtifactRemover: any BrewMDMEndpointLogStatusArtifactRemoving =
            BrewMDMDiscardingEndpointLogStatusArtifactRemover(),
        commandPathShimFactory: @escaping @Sendable () throws -> any BrewCommandPathShimReconciling,
        commandPathShimFailureRecorder: @escaping @Sendable (String) -> Void = { _ in },
        stageRecorder: any BrewMDMInstallLifecycleStageRecording =
            BrewMDMDiscardingInstallLifecycleStageRecorder()
    ) {
        self.serviceSystem = serviceSystem
        self.ownershipSystem = ownershipSystem
        self.stateStore = stateStore
        self.deviceIdentityKeyRemover = deviceIdentityKeyRemover
        self.endpointLogStatusArtifactRemover = endpointLogStatusArtifactRemover
        self.stageRecorder = stageRecorder
        self.commandPathShimFailureRecorder = commandPathShimFailureRecorder
        self.commandPathShimFactory = commandPathShimFactory
    }

    package func install(preparePreauthorisation: () throws -> Void = {}) throws {
        stageRecorder.record(.operationLock)
        try stateStore.withExclusiveOperation {
            try installLocked()
            try preparePreauthorisation()
        }
    }

    package func uninstall(retirePreauthorisation: () throws -> Void = {}) throws {
        stageRecorder.record(.operationLock)
        try stateStore.withExclusiveOperation {
            try uninstallLocked(retirePreauthorisation: retirePreauthorisation)
        }
    }

    private func installLocked() throws {
        stageRecorder.record(.stateRead)
        let existingState: BrewMDMInstallState?
        do {
            existingState = try stateStore.read()
        } catch BrewMDMInstallStateError.absent {
            existingState = nil
        }
        if let existingState {
            try reconcileRecordedInstall(existingState)
            stageRecorder.record(.commandPathShimReconciliation)
            reconcileOptionalCommandPathShim()
            return
        }

        // Bind the full ownership traversal and all three identity values
        // through one descriptor before any installer mutation.
        stageRecorder.record(.homebrewOwnershipInspection)
        let original = try ownershipSystem.inspectBoundHomebrewOwnership()
        try validateCurrentPrefixIdentity(original)
        try HomebrewOwnershipMigration.requireExactTarget(original.snapshot)
        stageRecorder.record(.serviceAccountEnsure)
        let accountReceipt = try BrewMDMServiceAccountLifecycle(system: serviceSystem).ensure()
        try migrateOwnership(expectedPrefixIdentity: original.prefixIdentity, accountReceipt: accountReceipt)
        do {
            stageRecorder.record(.stateWrite)
            try stateStore.write(.init(
                createdAccount: accountReceipt?.ownsWholeAccount == true,
                ownership: original.snapshot,
                prefixVolumeUUID: original.prefixIdentity.volumeUUID
            ))
        } catch let operationError {
            stageRecorder.record(.installRollback)
            do {
                try ownershipSystem.restoreHomebrewOwnership(
                    original.snapshot,
                    expectedPrefixIdentity: original.prefixIdentity
                )
                try rollbackAccount(accountReceipt)
            } catch let rollbackError {
                throw BrewMDMInstallRollbackFailure(
                    originatingError: operationError,
                    rollbackError: rollbackError
                )
            }
            throw operationError
        }
        // The PATH shim is optional. Commit the core account, ownership, and
        // durable install-state transaction before reconciliation so a shim
        // failure remains resumable and can never enter the core rollback.
        stageRecorder.record(.commandPathShimReconciliation)
        reconcileOptionalCommandPathShim()
    }

    private func migrateOwnership(
        expectedPrefixIdentity: HomebrewOwnershipPrefixIdentity,
        accountReceipt: BrewMDMServiceAccountCreationReceipt?
    ) throws {
        stageRecorder.record(.homebrewOwnershipMigration)
        do {
            _ = try HomebrewOwnershipMigration(system: ownershipSystem).migrate(
                expectedPrefixIdentity: expectedPrefixIdentity
            )
        } catch let operationError {
            if (operationError as? HomebrewOwnershipMigrationError) != .rollbackFailed {
                do {
                    try rollbackAccount(accountReceipt)
                } catch let rollbackError {
                    throw BrewMDMInstallRollbackFailure(
                        originatingError: operationError,
                        rollbackError: rollbackError
                    )
                }
            }
            throw operationError
        }
    }

    private func rollbackAccount(_ receipt: BrewMDMServiceAccountCreationReceipt?) throws {
        guard let receipt else { return }
        stageRecorder.record(.serviceAccountRemoval)
        try receipt.rollback()
    }

    private func reconcileOptionalCommandPathShim() {
        func recordFailure(_ reason: BrewCommandPathShimFailure) {
            commandPathShimFailureRecorder(
                "event=command-path-shim-reconciliation-failed \(reason.logFields)"
            )
        }
        // The optional shim can refuse during construction, before it runs the probe.
        do {
            _ = try commandPathShimFactory().reconcile(recordFailure: recordFailure)
        } catch BrewCommandPathShimFileSystemError.serviceAccountUnavailable {
            recordFailure(.serviceAccountUnavailable)
        } catch {
            commandPathShimFailureRecorder(
                "event=command-path-shim-reconciliation-failed error-type=\(String(describing: type(of: error)))"
            )
        }
    }

    private func reconcileRecordedInstall(_ state: BrewMDMInstallState) throws {
        stageRecorder.record(.homebrewOwnershipInspection)
        let current = try ownershipSystem.inspectBoundHomebrewOwnership()
        try HomebrewOwnershipMigration.requireExactTarget(current.snapshot)
        let verifiedPrefix = try validateRecordedPrefixIdentity(state, current: current)
        let recordedState = verifiedPrefix.state
        stageRecorder.record(.serviceAccountInspection)
        let accountState = try serviceSystem.inspectBrewMDMServiceAccount()
        if accountState == .exact {
            if installationIsConverged(current.snapshot) { return }
        }
        if accountState == .teardownInProgress {
            guard recordedState.createdAccount else {
                throw BrewMDMServiceAccountLifecycleError.conflictingAccount
            }
            stageRecorder.record(.serviceAccountRemoval)
            try serviceSystem.removeBrewMDMServiceAccountIfExact()
        }

        stageRecorder.record(.serviceAccountEnsure)
        let accountReceipt = try BrewMDMServiceAccountLifecycle(system: serviceSystem).ensure()
        if accountReceipt?.ownsWholeAccount == true, !recordedState.createdAccount {
            stageRecorder.record(.stateWrite)
            do {
                try stateStore.write(.init(
                    createdAccount: true,
                    ownership: recordedState.ownership,
                    prefixVolumeUUID: recordedState.prefixVolumeUUID
                ))
            } catch let operationError {
                // A failed sync can follow a successful rename. Undo creation
                // only when the old record still disclaims account ownership.
                if (try? stateStore.read()) == recordedState {
                    do {
                        try rollbackAccount(accountReceipt)
                    } catch let rollbackError {
                        throw BrewMDMInstallRollbackFailure(
                            originatingError: operationError, rollbackError: rollbackError
                        )
                    }
                }
                throw operationError
            }
        }
        // Keep a freshly recreated, recorded account in place for retry, as
        // before. Recovery grants no new durable custody; undo only this
        // attempt's changes to it if ownership rollback succeeds.
        try migrateOwnership(
            expectedPrefixIdentity: verifiedPrefix.currentIdentity,
            accountReceipt: accountReceipt?.ownsWholeAccount == false ? accountReceipt : nil
        )
    }

    private func uninstallLocked(retirePreauthorisation: () throws -> Void) throws {
        stageRecorder.record(.stateRead)
        let state: BrewMDMInstallState
        do {
            state = try stateStore.read()
        } catch BrewMDMInstallStateError.absent {
            // The shell can be interrupted after the lifecycle deletes the
            // state but before it removes the payload. Nothing may be restored
            // without the snapshot; only prove the earlier teardown is done.
            try requireCompletedUninstall()
            return
        }
        stageRecorder.record(.homebrewOwnershipInspection)
        let current = try ownershipSystem.inspectBoundHomebrewOwnership()
        let verifiedPrefix = try validateRecordedPrefixIdentity(state, current: current)
        stageRecorder.record(.homebrewOwnershipRestorationPlanning)
        let restoration = try BrewMDMHomebrewOwnershipRestorationPlan.make(
            original: verifiedPrefix.state.ownership,
            current: current.snapshot,
            recordedPrefixVolumeUUID: verifiedPrefix.state.prefixVolumeUUID!,
            currentPrefixVolumeUUID: verifiedPrefix.currentIdentity.volumeUUID
        )
        stageRecorder.record(.commandPathShimUninstall)
        try commandPathShimFactory().uninstallToTombstone()
        stageRecorder.record(.homebrewOwnershipRestoration)
        try ownershipSystem.restoreHomebrewOwnership(
            restoration,
            expectedPrefixIdentity: verifiedPrefix.currentIdentity
        )
        stageRecorder.record(.homebrewOwnershipRestorationReadback)
        let restoredOwnership: HomebrewOwnershipSnapshot
        do {
            restoredOwnership = try ownershipSystem.inspectHomebrewOwnership()
        } catch {
            throw HomebrewOwnershipMigrationError.readbackFailed
        }
        guard BrewMDMHomebrewOwnershipRestorationPlan.matchesExactReadback(
            expected: restoration,
            observed: restoredOwnership
        ) else {
            throw HomebrewOwnershipMigrationError.readbackFailed
        }
        stageRecorder.record(.endpointLogStatusRemoval)
        try endpointLogStatusArtifactRemover.removeEndpointLogStatusArtifacts()
        // The fixed service group still exists while custody is retired.
        try retirePreauthorisation()
        if state.createdAccount {
            stageRecorder.record(.serviceAccountRemoval)
            try serviceSystem.removeBrewMDMServiceAccountIfExact()
        }
        stageRecorder.record(.deviceIdentityKeyRemoval)
        try deviceIdentityKeyRemover.removeDeviceIdentityKeyIfPresent()
        stageRecorder.record(.stateRemoval)
        try stateStore.remove()
    }

    private func requireCompletedUninstall() throws {
        guard try serviceSystem.inspectBrewMDMServiceAccount() == .absent,
              try commandPathShimFactory().isInactiveAfterUninstall()
        else { throw BrewMDMInstallStateError.absent }

        let current = try ownershipSystem.inspectBoundHomebrewOwnership()
        try validateCurrentPrefixIdentity(current)
        guard let root = current.snapshot.entries.first(where: { $0.path == Self.prefix }),
              !root.owner.isEmpty, root.owner != Self.serviceAccount
        else { throw BrewMDMInstallStateError.absent }
    }

    private func validateRecordedPrefixIdentity(
        _ state: BrewMDMInstallState,
        current: HomebrewOwnershipInspection
    ) throws -> (state: BrewMDMInstallState, currentIdentity: HomebrewOwnershipPrefixIdentity) {
        try state.validateFixedPrefixSnapshot()
        let recordedRoot = state.ownership.entries.first { $0.path == Self.prefix }
        guard recordedRoot?.kind == .directory,
              let recordedInode = recordedRoot?.stableIdentity?.inode,
              recordedInode == current.prefixIdentity.stableIdentity.inode
        else {
            throw BrewMDMInstallLifecycleError.recordedPrefixIdentityMismatch
        }

        try validateCurrentPrefixIdentity(current)
        if let recordedVolumeUUID = state.prefixVolumeUUID {
            guard recordedVolumeUUID == current.prefixIdentity.volumeUUID else {
                throw BrewMDMInstallLifecycleError.recordedPrefixIdentityMismatch
            }
            return (state, current.prefixIdentity)
        }

        let upgraded = BrewMDMInstallState(
            createdAccount: state.createdAccount,
            ownership: state.ownership,
            prefixVolumeUUID: current.prefixIdentity.volumeUUID
        )
        stageRecorder.record(.stateWrite)
        try stateStore.write(upgraded)
        return (upgraded, current.prefixIdentity)
    }

    private func validateCurrentPrefixIdentity(
        _ inspection: HomebrewOwnershipInspection
    ) throws {
        guard let root = inspection.snapshot.entries.first(where: { $0.path == Self.prefix }),
              root.kind == .directory,
              root.stableIdentity == inspection.prefixIdentity.stableIdentity
        else {
            throw BrewMDMInstallLifecycleError.recordedPrefixIdentityMismatch
        }
    }

    private func installationIsConverged(_ snapshot: HomebrewOwnershipSnapshot) -> Bool {
        guard !snapshot.entries.isEmpty else { return false }
        var paths = Set<Data>()
        var hasPrefix = false
        var hasBrew = false
        for entry in snapshot.entries {
            guard paths.insert(entry.pathBytes).inserted,
                  HomebrewOwnershipEntry.relativeComponents(of: entry.path, under: Self.prefix) != nil,
                  entry.stableIdentity != nil,
                  entry.owner == Self.serviceAccount,
                  entry.group == Self.serviceAccount
            else { return false }
            if entry.path == Self.prefix {
                guard entry.kind == .directory else { return false }
                hasPrefix = true
            }
            if entry.path == Self.brewExecutable {
                guard entry.kind == .regularFile else { return false }
                hasBrew = true
            }
        }
        return hasPrefix && hasBrew
    }
}
