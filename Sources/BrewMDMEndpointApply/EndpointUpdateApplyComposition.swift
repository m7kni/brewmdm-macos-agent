import BrewMDMEndpointUpdate
import BrewMDMProtocol
import CryptoKit
import Darwin
import Foundation

package enum EndpointUpdateApplyError: Error, Equatable, Sendable {
    case notRoot
    case rejected
    case expired
    case persistence
}

package enum EndpointUpdateApplyRunOutcome: Equatable, Sendable {
    case noStagedPackage
    case alreadyInstalled
    case installed
    case retryableFailure
    case failed
}

package enum EndpointUpdateApplyPaths {
    package static let rootDirectory = "/private/var/db/brewmdm-installer"
    package static let fixedPackage = rootDirectory + "/endpoint-update-apply-v1.pkg"
    package static let daemonInfo = "/Library/Application Support/BrewMDM/BrewMDMDaemon.app/Contents/Info.plist"
}

package protocol EndpointUpdateApplyLockHandle: AnyObject, Sendable {}

package struct EndpointUpdateInstallerInvocation: Equatable, Sendable {
    package let executablePath: String
    package let arguments: [String]
    package let environment: [String]

    package init(executablePath: String, arguments: [String], environment: [String]) {
        self.executablePath = executablePath
        self.arguments = arguments
        self.environment = environment
    }
}

package protocol EndpointUpdateApplySystem: Sendable {
    func effectiveUserID() -> uid_t
    func acquireExclusiveLock() throws -> any EndpointUpdateApplyLockHandle
    func installedReleaseVersion() throws -> String
    func copyVerifiedPackage(_ data: Data, to path: String) throws -> EndpointUpdatePackageFile
    func spawn(_ invocation: EndpointUpdateInstallerInvocation) throws -> Int32
}

package struct EndpointUpdateApplyComposition<
    Reader: EndpointUpdateStagedPackageReading,
    Verifier: EndpointUpdateSignatureVerifier,
    Assessor: EndpointUpdatePackageAssessing,
    Floor: EndpointUpdateRollbackFloorStore,
    Attempts: EndpointUpdateApplyAttemptStoring,
    FailureStore: EndpointUpdateApplyFailureStoring,
    System: EndpointUpdateApplySystem
>: Sendable {
    package static var fixedPackagePath: String {
        EndpointUpdateApplyPaths.fixedPackage
    }

    private let reader: Reader
    private let verifier: Verifier
    private let assessor: Assessor
    private let floorStore: Floor
    private let attempts: Attempts
    private let failureStore: FailureStore
    private let system: System
    private let now: @Sendable () -> UInt64

    package init(
        reader: Reader,
        verifier: Verifier,
        assessor: Assessor,
        floorStore: Floor,
        attempts: Attempts,
        failureStore: FailureStore,
        system: System,
        now: @escaping @Sendable () -> UInt64
    ) {
        self.reader = reader
        self.verifier = verifier
        self.assessor = assessor
        self.floorStore = floorStore
        self.attempts = attempts
        self.failureStore = failureStore
        self.system = system
        self.now = now
    }

    package func runOnce() throws -> EndpointUpdateApplyRunOutcome {
        guard system.effectiveUserID() == 0 else {
            throw EndpointUpdateApplyError.notRoot
        }
        let lock = try system.acquireExclusiveLock()
        return try withExtendedLifetime(lock) {
            guard let staged = try reader.read() else { return .noStagedPackage }
            guard verifier.verifyManifest(staged.manifest) else {
                return try recordFailure(
                    for: staged,
                    stage: .apply,
                    cause: .signatureMismatch
                )
            }
            guard staged.manifest.expiresAt > now() else { return try recordExpiry(for: staged) }
            guard staged.packageData.count <= EndpointUpdateLimitsV1.maximumPackageSizeBytes,
                  UInt64(staged.packageData.count) == staged.manifest.packageSizeBytes,
                  DeviceAuthenticationProtocolV1.encodeCanonicalBase64URL(
                    Data(SHA256.hash(data: staged.packageData))
                  ) == staged.manifest.packageSha256
            else {
                return try recordFailure(for: staged, stage: .apply, cause: .packageRejected)
            }
            let packageFile: EndpointUpdatePackageFile
            do {
                packageFile = try system.copyVerifiedPackage(staged.packageData, to: Self.fixedPackagePath)
            } catch {
                return try recordFailure(for: staged, stage: .apply, cause: .persistence)
            }
            do {
                _ = try assessor.assess(
                    packageFile: packageFile,
                    manifest: staged.manifest
                )
            } catch {
                return try recordFailure(for: staged, stage: .assessment, cause: .assessmentRejected)
            }
            let installedReleaseVersion: String
            do {
                installedReleaseVersion = try system.installedReleaseVersion()
            } catch {
                return try recordFailure(for: staged, stage: .apply, cause: .persistence)
            }
            let installedMatchesStaged = installedReleaseVersion == staged.manifest.releaseVersion
            if installedMatchesStaged {
                // The bundle version alone cannot prove a completed install: the
                // installer replaces the payload before postinstall runs, so a
                // failed postinstall leaves the new version on disk. A manifest
                // with a consumed attempt that never recorded success is retried.
                let failedInstallPending: Bool
                do {
                    failedInstallPending = try attempts.hasFailedAttempt(manifestID: staged.manifest.manifestId)
                } catch {
                    return try recordFailure(for: staged, stage: .apply, cause: .persistence)
                }
                guard failedInstallPending else {
                    releaseHeldInstall(for: staged)
                    return .alreadyInstalled
                }
            }
            guard staged.manifest.expiresAt > now() else {
                return try recordFailure(for: staged, stage: .apply, cause: .manifestExpired)
            }
            if !installedMatchesStaged {
                let forwardDecision: EndpointUpdateForwardApplyDecision
                do {
                    forwardDecision = try EndpointUpdateForwardApplyGate(floorStore: floorStore).decide(
                        manifest: staged.manifest,
                        installedReleaseVersion: installedReleaseVersion
                    )
                } catch let error as EndpointUpdateForwardApplyGateError {
                    let cause: EndpointUpdateFailureCauseV1 = switch error {
                    case .notForward, .rollbackFloor: .rollbackFloor
                    case .persistence: .persistence
                    case .invalidVersion: .unclassified
                    }
                    return try recordFailure(for: staged, stage: .rollbackAuthorization, cause: cause)
                } catch {
                    return try recordFailure(for: staged, stage: .rollbackAuthorization, cause: .persistence)
                }
                guard forwardDecision == .apply else {
                    return try recordFailure(for: staged, stage: .rollbackAuthorization, cause: .rollbackFloor)
                }
            }
            let attempt: EndpointUpdateApplyAttemptAcceptance
            do {
                attempt = try attempts.consumeAttempt(
                    manifestID: staged.manifest.manifestId,
                    maximumAttempts: EndpointUpdateApplyLimitsV1.maximumApplyAttemptsPerManifest
                )
            } catch {
                return try recordFailure(for: staged, stage: .apply, cause: .persistence)
            }
            if attempt == .exhausted {
                return try recordFailure(for: staged, stage: .apply, cause: .applyAttemptsExhausted)
            }
            guard case .allowed(let attemptNumber) = attempt else {
                return try recordFailure(for: staged, stage: .apply, cause: .persistence)
            }
            // The installer restarts the daemon (postinstall) before this job
            // sees its exit status, and that daemon reads the replaced bundle
            // as applied and clears the staged package. The hold has to be
            // durable before the installer starts, not after it fails.
            holdForInstall(staged)
            let status: Int32
            do {
                status = try system.spawn(EndpointUpdateInstallerInvocation(
                    executablePath: "/usr/sbin/installer",
                    arguments: ["-pkg", Self.fixedPackagePath, "-target", "/"],
                    environment: ["PATH=/usr/bin:/bin:/usr/sbin:/sbin"]
                ))
            } catch {
                return try recordFailure(for: staged, stage: .apply, cause: .persistence)
            }
            guard status == 0 else {
                guard attemptNumber < EndpointUpdateApplyLimitsV1.maximumApplyAttemptsPerManifest else {
                    return try recordFailure(for: staged, stage: .apply, cause: .installerFailed)
                }
                return .retryableFailure
            }
            // A failed write only costs a repeat installer run on the next
            // interval, so it must not turn a completed install into a failure.
            try? attempts.recordSuccess(manifestID: staged.manifest.manifestId)
            releaseHeldInstall(for: staged)
            return .installed
        }
    }

    /// An installer run can lay the new bundle down and restart the daemon
    /// before it exits, and that daemon reads the replaced version after any
    /// restart as "applied" and clears the staged package this job needs for a
    /// retry. The root-owned attempt store is unreadable to the daemon, so
    /// leave it a hold in the failure store it already reads, before the
    /// installer starts. A clean run lifts it, a final failure replaces it
    /// with the terminal drop, and a non-final failure leaves it for the
    /// retry. Best effort: without the hold the retry still runs.
    private func holdForInstall(_ staged: EndpointUpdateStagedPackage) {
        try? failureStore.write(EndpointUpdateApplyFailureDrop(
            manifestID: staged.manifest.manifestId,
            stage: .apply,
            cause: .installerFailed,
            retryPending: true
        ))
    }

    /// Lifts this manifest's hold once its install is complete. A terminal
    /// refusal, or a hold for another manifest, is not this job's to clear.
    /// Expiry ends an unfinished install, never a completed one: when the daemon
    /// stayed offline after a successful install, the staged package is still
    /// here and the release already matches. An expiry drop would turn that
    /// success into a failure.
    private func recordExpiry(
        for staged: EndpointUpdateStagedPackage
    ) throws -> EndpointUpdateApplyRunOutcome {
        if installCompleted(for: staged) {
            releaseHeldInstall(for: staged)
            return .alreadyInstalled
        }
        return try recordFailure(for: staged, stage: .apply, cause: .manifestExpired)
    }

    /// True only when the installed release equals the staged one and no
    /// consumed attempt is waiting for a retry. Any read error counts as not
    /// completed, so the caller keeps its failure path.
    private func installCompleted(for staged: EndpointUpdateStagedPackage) -> Bool {
        guard let installed = try? system.installedReleaseVersion(),
              installed == staged.manifest.releaseVersion,
              let failedPending = try? attempts.hasFailedAttempt(manifestID: staged.manifest.manifestId)
        else { return false }
        return !failedPending
    }

    private func releaseHeldInstall(for staged: EndpointUpdateStagedPackage) {
        guard let held = try? failureStore.read(),
              held.retryPending,
              held.manifestID == staged.manifest.manifestId
        else { return }
        try? failureStore.clear()
    }

    private func recordFailure(
        for staged: EndpointUpdateStagedPackage,
        stage: EndpointUpdateFailureStageV1,
        cause: EndpointUpdateFailureCauseV1
    ) throws -> EndpointUpdateApplyRunOutcome {
        try failureStore.write(EndpointUpdateApplyFailureDrop(
            manifestID: staged.manifest.manifestId,
            stage: stage,
            cause: cause
        ))
        return .failed
    }
}
