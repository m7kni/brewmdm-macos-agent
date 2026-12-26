import BrewMDMMacOSProcess
import BrewMDMDaemon
import BrewMDMEndpointUpdate
import Darwin
import Foundation

// This development-only executable is deliberately absent from packaging. It
// accepts no configuration: a conformance run always addresses production
// roots on an allowlisted host.
@main
struct BrewMDMConformanceProbe {
    static func main() {
        guard CommandLine.arguments.count == 1 else {
            emit("probe", "misuse", "arguments-not-supported")
            Darwin.exit(EX_USAGE)
        }

        do {
            if geteuid() == 0 {
                try exerciseInstallerStores()
                try exerciseServiceFailureStoreCorruption()
                emit("bma-0054-ac2", "pass", "typed-root-store-fixtures")
                emit("bma-0054-ac3", "pass", "owner-and-mode-corruption-fails-closed")
                emit("bma-0054-ac4", "pass", "exact-fixture-restoration")
                emit("bma-0052-ac4", "pass", "service-failure-store-mode-corruption-fails-closed-and-restored")
                return
            }
            guard currentAccountName() == "brewmdm" else {
                emit("probe", "misuse", "requires-root-or-brewmdm")
                Darwin.exit(EX_USAGE)
            }
            try inspectServiceStoreArtifacts()
            try exercisePresentServiceStoreTypedReads()
            try exerciseExecutionHomes()
            emit("bma-0052-ac3", "pass", "arguments-rejected")
            emit("bma-0053-ac1", "pass", "default-initializers")
            emit("bma-0053-ac2", "pass", "pre-spawn-readback-and-native-brew")
            emit("bma-0053-ac3", "pass", "child-cleanup")
            emit("bma-0053-ac4", "pass", "parent-replacement-fails-closed-and-restored")
        } catch {
            emit("probe", "failed", String(describing: error))
            Darwin.exit(EX_SOFTWARE)
        }
    }

    private static func exerciseExecutionHomes() throws {
        try exercisePackageHome()
        try exerciseTapHome()
    }

    /// This inventory is intentionally metadata-only: the probe never maps or
    /// prints durable-record bytes. It covers each source-defined service-root
    /// record or lock so a later typed exercise cannot silently omit a store.
    /// An absent record is reported, rather than treated as acceptance proof.
    private static func inspectServiceStoreArtifacts() throws {
        for artifact in serviceStoreArtifacts {
            try artifact.inspect()
        }
        emit("service-store-inventory", "pass", "metadata-only-not-bma-0052-ac2")
    }

    /// A present record is exercised through its production typed reader. An
    /// absent record is deliberately not counted: a later fixture must create
    /// it through the corresponding writer before AC2 can pass.
    private static func exercisePresentServiceStoreTypedReads() throws {
        try typedReadIfPresent("endpoint-log-status.v1") {
            try BrewMDMEndpointLogStatusStore().read()
        }
        try typedReadIfPresent("endpoint-update-stage-v1.json", requiredPeers: ["endpoint-update-stage-v1.pkg"]) {
            try DarwinEndpointUpdateStore().read()
        }
        try typedReadIfPresent("endpoint-update-receipt-v1.json") {
            try DarwinEndpointUpdateReceiptStore().read()
        }
        try typedReadIfPresent("endpoint-update-apply-failure-v1.json") {
            try DarwinEndpointUpdateApplyFailureStore().read()
        }
        try typedReadIfPresent("brew-configuration.v1.json") {
            try DarwinHomebrewConfigurationStore().effective()
        }
        try typedReadIfPresent("homebrew-containment-report.v1.pending") {
            try DarwinHomebrewContainmentReportLatch().pendingReport()
        }
        try typedReadIfPresent("homebrew-remote-operation.v1") {
            try DarwinHomebrewRemoteOperationJournal().read()
        }
        try typedReadIfPresent("tap-operation.v1") {
            try DarwinTapOperationJournal().read()
        }
        emit("service-store-typed-subset", "pass", "present-records-only-not-bma-0052-ac2")
    }

    private static func typedReadIfPresent<Value>(
        _ name: String,
        requiredPeers: [String] = [],
        operation: () throws -> Value?
    ) throws {
        let names = [name] + requiredPeers
        guard try names.allSatisfy(serviceArtifactExists) else {
            emit("store=\(name)", "absent", "not-exercised")
            return
        }
        let value = try operation()
        emit("store=\(name)", "typed-read", value == nil ? "nil" : "present")
    }

    private static func serviceArtifactExists(_ name: String) throws -> Bool {
        var status = stat()
        let path = "/private/var/db/brewmdm/\(name)"
        guard lstat(path, &status) == 0 else {
            guard errno == ENOENT else { throw ProbeError.serviceStoreMetadata }
            return false
        }
        return true
    }

    private static func exerciseInstallerStores() throws {
        let installState = DarwinBrewMDMInstallStateStore()
        let state = try installState.read()
        try withRestoredInstallerPaths(["install-state.v1", ".install-state.v1.tmp", ".install-state.v1.lock"]) {
            try installState.write(state)
            guard try installState.read() == state else { throw ProbeError.typedReadback }
            try corruptAndRequireFailure(
                path: installerPath("install-state.v1"),
                expected: BrewMDMInstallStateError.unsafePath
            ) {
                _ = try installState.read()
            }
            emit("store=install-state", "pass", "typed-write-read-corrupt-restore")
        }

        let rollbackFloor = DarwinEndpointUpdateRollbackFloorStore()
        try withRestoredInstallerPaths(["endpoint-update-rollback-floor-v1", ".endpoint-update-rollback-floor-v1.tmp", ".endpoint-update-rollback-floor-v1.lock"]) {
            guard try rollbackFloor.advance(to: 1) == .advanced,
                  try rollbackFloor.current() == 1
            else { throw ProbeError.typedReadback }
            try corruptAndRequireFailure(
                path: installerPath("endpoint-update-rollback-floor-v1"),
                expected: EndpointUpdateStoreError.persistence
            ) {
                _ = try rollbackFloor.current()
            }
            emit("store=rollback-floor", "pass", "typed-write-read-corrupt-restore")
        }

        let attempts = DarwinEndpointUpdateApplyAttemptStore()
        let manifestID = "00000000-0000-4000-8000-000000000001"
        try withRestoredInstallerPaths(["endpoint-update-apply-attempts-v1.json", ".endpoint-update-apply-attempts-v1.json.tmp", ".endpoint-update-apply-attempts-v1.lock"]) {
            guard try attempts.consumeAttempt(manifestID: manifestID, maximumAttempts: 2) == .allowed(attempt: 1)
            else { throw ProbeError.typedReadback }
            try corruptAndRequireFailure(
                path: installerPath("endpoint-update-apply-attempts-v1.json"),
                expected: EndpointUpdateApplyAttemptStoreError.persistence
            ) {
                _ = try attempts.consumeAttempt(manifestID: manifestID, maximumAttempts: 2)
            }
            emit("store=apply-attempt", "pass", "typed-write-read-corrupt-restore")
        }
    }

    /// This is the AC4 fixture. It never reads an existing service record:
    /// existing record and lock pathnames are renamed aside, a closed-vocabulary
    /// fixture is written through the production root-writer path, then its
    /// mode alone is made unsafe. The original names are restored by rename.
    private static func exerciseServiceFailureStoreCorruption() throws {
        let store = try DarwinEndpointUpdateApplyFailureStore(rootWriterForServiceAccount: ())
        let fixture = EndpointUpdateApplyFailureDrop(
            manifestID: "00000000-0000-4000-8000-000000000001",
            stage: .assessment,
            cause: .assessmentRejected
        )
        try withRestoredServicePaths([
            "endpoint-update-apply-failure-v1.json",
            ".endpoint-update-apply-failure-v1.json.tmp",
            ".endpoint-update-apply-failure-v1.lock",
        ]) {
            try store.write(fixture)
            guard try store.read() != nil else { throw ProbeError.typedReadback }
            try corruptModeAndRequireFailure(
                path: servicePath("endpoint-update-apply-failure-v1.json"),
                expected: EndpointUpdateStoreError.persistence
            ) {
                _ = try store.read()
            }
            emit("store=endpoint-update-apply-failure-v1.json", "pass", "typed-fixture-mode-fail-closed-restored")
        }
    }

    private static func installerPath(_ name: String) -> String {
        "/private/var/db/brewmdm-installer/\(name)"
    }

    private static func servicePath(_ name: String) -> String {
        "/private/var/db/brewmdm/\(name)"
    }

    private static func withRestoredInstallerPaths(_ names: [String], body: () throws -> Void) throws {
        let snapshots = try Dictionary(uniqueKeysWithValues: names.map { name in
            (name, try FileSnapshot.capture(path: installerPath(name)))
        })
        let token = UUID().uuidString.lowercased()
        var moved: [String: String] = [:]
        do {
            for name in names where snapshots[name]?.exists == true {
                let original = installerPath(name)
                let backup = installerPath(".conformance-\(token)-\(name)")
                guard rename(original, backup) == 0 else { throw ProbeError.restore }
                moved[name] = backup
            }
            try body()
        } catch {
            let bodyError = error
            try restoreInstallerPaths(names, snapshots: snapshots, moved: moved)
            throw bodyError
        }
        try restoreInstallerPaths(names, snapshots: snapshots, moved: moved)
    }

    private static func restoreInstallerPaths(_ names: [String], snapshots: [String: FileSnapshot], moved: [String: String]) throws {
        for name in names {
            let path = installerPath(name)
            var status = stat()
            if lstat(path, &status) == 0 {
                guard (status.st_mode & S_IFMT) == S_IFREG, unlink(path) == 0 else { throw ProbeError.restore }
            } else if errno != ENOENT {
                throw ProbeError.restore
            }
        }
        for name in names {
            if let backup = moved[name] {
                guard rename(backup, installerPath(name)) == 0 else { throw ProbeError.restore }
            }
            guard try FileSnapshot.capture(path: installerPath(name)) == snapshots[name] else { throw ProbeError.restore }
        }
    }

    private static func withRestoredServicePaths(_ names: [String], body: () throws -> Void) throws {
        let snapshots = try Dictionary(uniqueKeysWithValues: names.map { name in
            (name, try FileSnapshot.capture(path: servicePath(name)))
        })
        let token = UUID().uuidString.lowercased()
        var moved: [String: String] = [:]
        do {
            for name in names where snapshots[name]?.exists == true {
                let original = servicePath(name)
                let backup = servicePath(".conformance-\(token)-\(name)")
                guard rename(original, backup) == 0 else { throw ProbeError.restore }
                moved[name] = backup
            }
            try body()
        } catch {
            let bodyError = error
            try restoreServicePaths(names, snapshots: snapshots, moved: moved)
            throw bodyError
        }
        try restoreServicePaths(names, snapshots: snapshots, moved: moved)
    }

    private static func restoreServicePaths(_ names: [String], snapshots: [String: FileSnapshot], moved: [String: String]) throws {
        for name in names {
            let path = servicePath(name)
            var status = stat()
            if lstat(path, &status) == 0 {
                guard (status.st_mode & S_IFMT) == S_IFREG, unlink(path) == 0 else { throw ProbeError.restore }
            } else if errno != ENOENT {
                throw ProbeError.restore
            }
        }
        for name in names {
            if let backup = moved[name] {
                guard rename(backup, servicePath(name)) == 0 else { throw ProbeError.restore }
            }
            guard try FileSnapshot.capture(path: servicePath(name)) == snapshots[name] else { throw ProbeError.restore }
        }
    }

    private static func corruptAndRequireFailure<Failure: Error & Equatable>(
        path: String,
        expected: Failure,
        operation: () throws -> Void
    ) throws {
        let fixture = try FileSnapshot.capture(path: path)
        guard fixture.exists, chmod(path, S_IRUSR | S_IWUSR | S_IRGRP) == 0 else { throw ProbeError.corruption }
        let modeCorruption = try FileSnapshot.capture(path: path)
        try requireFailure(expected: expected, operation: operation)
        guard try FileSnapshot.capture(path: path) == modeCorruption,
              chmod(path, fixture.mode) == 0
        else { throw ProbeError.corruption }

        guard chown(path, 1, fixture.gid) == 0 else { throw ProbeError.corruption }
        let ownerCorruption = try FileSnapshot.capture(path: path)
        try requireFailure(expected: expected, operation: operation)
        guard try FileSnapshot.capture(path: path) == ownerCorruption,
              chown(path, fixture.uid, fixture.gid) == 0,
              chmod(path, fixture.mode) == 0,
              try FileSnapshot.capture(path: path) == fixture
        else { throw ProbeError.corruption }
    }

    private static func corruptModeAndRequireFailure<Failure: Error & Equatable>(
        path: String,
        expected: Failure,
        operation: () throws -> Void
    ) throws {
        let fixture = try FileSnapshot.capture(path: path)
        guard fixture.exists, chmod(path, S_IRUSR | S_IWUSR | S_IRGRP) == 0 else { throw ProbeError.corruption }
        let modeCorruption = try FileSnapshot.capture(path: path)
        try requireFailure(expected: expected, operation: operation)
        guard try FileSnapshot.capture(path: path) == modeCorruption,
              chmod(path, fixture.mode) == 0,
              try FileSnapshot.capture(path: path) == fixture
        else { throw ProbeError.corruption }
    }

    private static func requireFailure<Failure: Error & Equatable>(
        expected: Failure,
        operation: () throws -> Void
    ) throws {
        do {
            try operation()
        } catch let error as Failure {
            guard error == expected else { throw ProbeError.unexpectedCorruptionFailure }
            return
        } catch {
            throw ProbeError.unexpectedCorruptionFailure
        }
        throw ProbeError.corruptionAccepted
    }

    private static func exercisePackageHome() throws {
        try exercise(
            parent: "/private/var/db/brewmdm/package-homes",
            makeHome: { try HomebrewPackageExecutionHome() },
            validate: { try $0.validateImmediatelyBeforeSpawn() },
            path: { $0.path }
        )
        try exerciseWithAbsentParent(
            parent: "/private/var/db/brewmdm/package-homes",
            makeHome: { try HomebrewPackageExecutionHome() },
            path: { $0.path }
        )
        emit("store=package-homes", "pass", "initializer-pre-spawn-brew-cleanup-replacement")
    }

    private static func exerciseTapHome() throws {
        try exercise(
            parent: "/private/var/db/brewmdm/tap-homes",
            makeHome: { try TapExecutionHome() },
            validate: { try $0.validateImmediatelyBeforeSpawn() },
            path: { $0.path }
        )
        try exerciseWithAbsentParent(
            parent: "/private/var/db/brewmdm/tap-homes",
            makeHome: { try TapExecutionHome() },
            path: { $0.path }
        )
        emit("store=tap-homes", "pass", "initializer-pre-spawn-brew-cleanup-replacement")
    }

    private static func exercise<Home>(
        parent: String,
        makeHome: () throws -> Home,
        validate: (Home) throws -> Void,
        path: (Home) -> String
    ) throws {
        var childPath: String?
        do {
            let home = try makeHome()
            childPath = path(home)
            try verifyInitialExecutionHome(parent: parent, child: path(home))
            try validate(home)
            try nativeBrew(home: path(home))
            try replaceParentAndRequireFailure(parent: parent, home: home, validate: validate)
        }
        guard let childPath else { throw ProbeError.cleanup }
        var status = stat()
        guard lstat(childPath, &status) != 0, errno == ENOENT else { throw ProbeError.cleanup }
    }

    private static func exerciseWithAbsentParent<Home>(
        parent: String,
        makeHome: () throws -> Home,
        path: (Home) -> String
    ) throws {
        let original = try DirectorySnapshot.capture(path: parent)
        guard try directoryIsEmpty(parent) else { throw ProbeError.absentParentNotEmpty }
        let backup = parent + ".conformance-absent-parent-" + UUID().uuidString.lowercased()
        guard rename(parent, backup) == 0 else { throw ProbeError.restore }
        var restored = false
        defer {
            if !restored {
                restoreParentBestEffort(parent: parent, backup: backup)
            }
        }
        var childPath: String?
        do {
            let home = try makeHome()
            childPath = path(home)
        }
        guard let childPath else { throw ProbeError.cleanup }
        var child = stat()
        guard lstat(childPath, &child) != 0, errno == ENOENT,
              try directoryIsEmpty(parent), rmdir(parent) == 0,
              rename(backup, parent) == 0,
              try DirectorySnapshot.capture(path: parent) == original
        else { throw ProbeError.restore }
        restored = true
    }

    private static func directoryIsEmpty(_ path: String) throws -> Bool {
        try FileManager.default.contentsOfDirectory(atPath: path).isEmpty
    }

    private static func nativeBrew(home: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/brew")
        process.arguments = ["--version"]
        // SSH sessions inherit a caller working directory the service account
        // cannot traverse; Homebrew deliberately rejects that state.
        process.currentDirectoryURL = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
        process.environment = ["HOME": home, "HOMEBREW_USER_CONFIG_HOME": home, "PATH": "/opt/homebrew/bin:/usr/bin:/bin"]
        let sink = Pipe()
        process.standardOutput = sink
        process.standardError = sink
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw ProbeError.nativeBrew }
    }

    private static func replaceParentAndRequireFailure<Home>(parent: String, home: Home, validate: (Home) throws -> Void) throws {
        let backup = parent + ".conformance-backup-" + UUID().uuidString.lowercased()
        var original = stat()
        guard lstat(parent, &original) == 0 else { throw ProbeError.replacement }
        guard rename(parent, backup) == 0 else { throw ProbeError.replacement }
        var restored = false
        defer {
            if !restored {
                restoreParentBestEffort(parent: parent, backup: backup)
            }
        }
        guard mkdir(parent, S_IRWXU) == 0,
              chown(parent, geteuid(), getegid()) == 0,
              chmod(parent, S_IRWXU) == 0
        else { throw ProbeError.replacement }
        do {
            try validate(home)
            throw ProbeError.replacementAccepted
        } catch ProbeError.replacementAccepted {
            throw ProbeError.replacementAccepted
        } catch {
            // The production pathname now names a different inode. Refusal is required.
        }
        guard rmdir(parent) == 0, rename(backup, parent) == 0 else { throw ProbeError.restore }
        restored = true
        var restoredStatus = stat()
        guard lstat(parent, &restoredStatus) == 0,
              restoredStatus.st_dev == original.st_dev,
              restoredStatus.st_ino == original.st_ino,
              restoredStatus.st_uid == original.st_uid,
              restoredStatus.st_gid == original.st_gid,
              (restoredStatus.st_mode & 0o7777) == (original.st_mode & 0o7777)
        else { throw ProbeError.restore }
    }

    private static func verifyInitialExecutionHome(parent: String, child: String) throws {
        let parentSnapshot = try DirectorySnapshot.capture(path: parent)
        let childSnapshot = try DirectorySnapshot.capture(path: child)
        guard parentSnapshot.uid == geteuid(), parentSnapshot.gid == getegid(), parentSnapshot.mode == 0o700,
              childSnapshot.uid == geteuid(), childSnapshot.gid == getegid(), childSnapshot.mode == 0o700,
              try directoryIsEmpty(child)
        else { throw ProbeError.initialExecutionHomeMetadata }
    }

    private static func restoreParentBestEffort(parent: String, backup: String) {
        let removed = rmdir(parent) == 0 || errno == ENOENT
        guard removed, rename(backup, parent) == 0 else {
            emit("parent-restore", "failed", "backup=\(backup)")
            return
        }
    }

    private static let serviceStoreArtifacts: [ServiceStoreArtifact] = [
        .regular("diagnostics-levels.json"),
        .regular("policy-trust-state.v2"), .regular(".policy-trust-state.v2.lock"),
        .regular("enrollment-binding.v1"), .regular("enrollment-binding.v2"), .regular("enrollment-binding.v3"),
        .regular("enrollment-binding.v4"), .regular("enrollment-binding.v5"), .regular(".enrollment-binding.v4.lock"),
        .regular("version-lock-application-receipts.v1"), .regular(".version-lock-application-receipts.v1.lock"),
        .regular("runtime-surface-status.v1"), .regular(".runtime-surface-status.v1.lock"),
        .regular("policy-application-acknowledgements.v1"), .regular(".policy-application-acknowledgements.v1.lock"),
        .regular("endpoint-log-status.v1"), .regular(".endpoint-log-status.v1.lock"),
        .regular("endpoint-log-stream.v1.json"), .regular(".endpoint-log-stream.v1.json.lock"),
        .regular("endpoint-update-stage-v1.json"), .regular("endpoint-update-stage-v1.pkg"), .regular(".endpoint-update-stage-v1.lock"),
        .regular("endpoint-update-receipt-v1.json"), .regular(".endpoint-update-receipt-v1.lock"),
        .regular("endpoint-update-apply-failure-v1.json"), .regular(".endpoint-update-apply-failure-v1.lock"),
        .regular(".endpoint-update-assessment-v1.lock"),
        .regular("homebrew-containment-report.v1.pending"), .regular(".homebrew-containment-report.v1.pending.lock"),
        .regular(".homebrew-containment.v1.lock"),
        .regular("brew-configuration.v1.json"),
        .regular("brew-command-telemetry.v1.json"), .regular("brew-command-user-origin-telemetry.v1.json", mode: 0o644),
        .regular("homebrew-remote-operation.v1"), .regular("operation-presentation-history.v1"), .regular(".operation-presentation-history.pending.v1"),
        .regular("tap-operation.v1"), .regular("homebrew-read-only-command.v1"),
        .regular("homebrew-remote-operation.given-up"), .regular("homebrew-read-only-command.given-up"),
        .regular(".command-observation.v1.sock.lock"),
        .regular("managed-tap-trust.v1.json"), .regular("tap-trust-report.v1.json"),
        .directory("package-homes"), .directory("tap-homes"), .directory("homebrew-trust"),
    ]

    private struct ServiceStoreArtifact {
        enum Kind { case regular, directory }

        let name: String
        let kind: Kind
        let mode: mode_t

        static func regular(_ name: String, mode: mode_t = 0o600) -> Self {
            Self(name: name, kind: .regular, mode: mode)
        }

        static func directory(_ name: String) -> Self {
            Self(name: name, kind: .directory, mode: 0o700)
        }

        func inspect() throws {
            let path = "/private/var/db/brewmdm/\(name)"
            var named = stat()
            guard lstat(path, &named) == 0 else {
                guard errno == ENOENT else { throw ProbeError.serviceStoreMetadata }
                emit("store=\(name)", "absent", "metadata-only")
                return
            }
            let expectedType: mode_t = switch kind {
            case .regular: S_IFREG
            case .directory: S_IFDIR
            }
            let flags: Int32 = O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW
                | (kind == .directory ? O_DIRECTORY : 0)
            let descriptor = open(path, flags)
            guard descriptor >= 0 else { throw ProbeError.serviceStoreMetadata }
            defer { _ = close(descriptor) }
            var opened = stat()
            guard fstat(descriptor, &opened) == 0,
                  (named.st_mode & S_IFMT) == expectedType,
                  (opened.st_mode & S_IFMT) == expectedType,
                  named.st_dev == opened.st_dev,
                  named.st_ino == opened.st_ino,
                  named.st_uid == geteuid(), named.st_gid == getegid(),
                  (named.st_mode & 0o7777) == mode
            else { throw ProbeError.serviceStoreMetadata }
            emit("store=\(name)", "pass", "metadata-only")
        }
    }

    private static func currentAccountName() -> String? {
        guard let account = getpwuid(geteuid()) else { return nil }
        return String(cString: account.pointee.pw_name)
    }

    private static func emit(_ check: String, _ status: String, _ evidence: String) {
        print("check=\(check) status=\(status) evidence=\(evidence)")
    }
}

private enum ProbeError: Error {
    case absentParentNotEmpty
    case cleanup
    case corruption
    case corruptionAccepted
    case initialExecutionHomeMetadata
    case nativeBrew
    case replacement
    case replacementAccepted
    case restore
    case serviceStoreMetadata
    case typedReadback
    case unexpectedCorruptionFailure
}

private struct DirectorySnapshot: Equatable {
    let device: dev_t
    let inode: ino_t
    let mode: mode_t
    let uid: uid_t
    let gid: gid_t
    let links: nlink_t

    static func capture(path: String) throws -> Self {
        var status = stat()
        guard lstat(path, &status) == 0, (status.st_mode & S_IFMT) == S_IFDIR else { throw ProbeError.restore }
        return Self(
            device: status.st_dev,
            inode: status.st_ino,
            mode: status.st_mode & 0o7777,
            uid: status.st_uid,
            gid: status.st_gid,
            links: status.st_nlink
        )
    }
}

private struct FileSnapshot: Equatable {
    let exists: Bool
    let device: dev_t
    let inode: ino_t
    let mode: mode_t
    let uid: uid_t
    let gid: gid_t
    let links: nlink_t
    let size: off_t
    let flags: UInt32

    static func capture(path: String) throws -> Self {
        var status = stat()
        guard lstat(path, &status) == 0 else {
            if errno == ENOENT {
                return Self(exists: false, device: 0, inode: 0, mode: 0, uid: 0, gid: 0, links: 0, size: 0, flags: 0)
            }
            throw ProbeError.restore
        }
        guard (status.st_mode & S_IFMT) == S_IFREG else { throw ProbeError.restore }
        return Self(
            exists: true,
            device: status.st_dev,
            inode: status.st_ino,
            mode: status.st_mode & 0o7777,
            uid: status.st_uid,
            gid: status.st_gid,
            links: status.st_nlink,
            size: status.st_size,
            flags: status.st_flags
        )
    }
}
