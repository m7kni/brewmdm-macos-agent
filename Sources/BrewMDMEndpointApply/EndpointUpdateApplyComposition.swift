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

package enum EndpointUpdateApplyAttemptAcceptance: Equatable, Sendable {
    case allowed(attempt: Int)
    case exhausted
}

package protocol EndpointUpdateApplyAttemptStoring: Sendable {
    func consumeAttempt(
        manifestID: String,
        maximumAttempts: Int
    ) throws -> EndpointUpdateApplyAttemptAcceptance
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
            guard staged.manifest.expiresAt > now() else {
                return try recordFailure(for: staged, stage: .apply, cause: .manifestExpired)
            }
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
            if installedReleaseVersion == staged.manifest.releaseVersion {
                return .alreadyInstalled
            }
            guard staged.manifest.expiresAt > now() else {
                return try recordFailure(for: staged, stage: .apply, cause: .manifestExpired)
            }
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
            return .installed
        }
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
