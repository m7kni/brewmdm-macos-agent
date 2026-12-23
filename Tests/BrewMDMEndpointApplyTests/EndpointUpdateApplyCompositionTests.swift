import BrewMDMEndpointUpdate
import BrewMDMProtocol
import CryptoKit
import Darwin
import Foundation
import Testing
@testable import BrewMDMEndpointApply

@Suite("Endpoint update apply composition")
struct EndpointUpdateApplyCompositionTests {
    @Test("the root reader uses the exact packaged release identity")
    func rootReaderUsesExactPackagedReleaseIdentity() throws {
        let directory = try ApplyTestDirectory()
        let infoPath = directory.path + "/Info.plist"
        try writeDaemonInfo(
            to: infoPath,
            values: [
                "CFBundleShortVersionString": "0.3.14",
                "BrewMDMEndpointUpdateReleaseVersion": "0.3.14-wave7.abcdef0-test",
            ]
        )
        let system = DarwinEndpointUpdateApplySystem(
            testDirectory: directory.path,
            daemonInfoPath: infoPath,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )

        #expect(try system.installedReleaseVersion() == "0.3.14-wave7.abcdef0-test")
    }

    @Test("a second hard link on the daemon Info.plist is accepted, and its owner and mode still count")
    func rootReaderAcceptsSecondHardLinkOnDaemonInfo() throws {
        let directory = try ApplyTestDirectory()
        let infoPath = directory.path + "/Info.plist"
        try writeDaemonInfo(
            to: infoPath,
            values: ["BrewMDMEndpointUpdateReleaseVersion": "0.3.14-wave7.abcdef0-test"]
        )
        let linked = link(infoPath, directory.path + "/Info-second.plist")
        try #require(linked == 0)
        let system = DarwinEndpointUpdateApplySystem(
            testDirectory: directory.path,
            daemonInfoPath: infoPath,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )
        let otherOwner = DarwinEndpointUpdateApplySystem(
            testDirectory: directory.path,
            daemonInfoPath: infoPath,
            expectedOwnerID: geteuid() + 1,
            expectedGroupID: getegid()
        )

        #expect(throws: EndpointUpdateApplyError.persistence) {
            try otherOwner.installedReleaseVersion()
        }
        let version = try? system.installedReleaseVersion()
        #expect(version == "0.3.14-wave7.abcdef0-test")

        let changed = chmod(infoPath, S_IRUSR | S_IWUSR | S_IRGRP | S_IWGRP | S_IROTH)
        try #require(changed == 0)
        #expect(throws: EndpointUpdateApplyError.persistence) {
            try system.installedReleaseVersion()
        }
    }

    @Test("the root reader fails closed when the exact packaged release identity is absent")
    func rootReaderRefusesCompatibilityVersionFallback() throws {
        let directory = try ApplyTestDirectory()
        let infoPath = directory.path + "/Info.plist"
        try writeDaemonInfo(
            to: infoPath,
            values: ["CFBundleShortVersionString": "0.3.14"]
        )
        let system = DarwinEndpointUpdateApplySystem(
            testDirectory: directory.path,
            daemonInfoPath: infoPath,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )

        #expect(throws: EndpointUpdateApplyError.persistence) {
            try system.installedReleaseVersion()
        }
    }

    @Test("FIFO substitutions fail promptly at every root apply read boundary")
    func fifoSubstitutionsFailPromptly() async throws {
        for boundary in ApplyFIFOReadBoundary.allCases {
            let directory = try ApplyTestDirectory()
            let fifoPath = directory.path + "/" + boundary.fileName
            #expect(mkfifo(fifoPath, S_IRUSR | S_IWUSR) == 0)
            let operation: @Sendable () throws -> Void
            switch boundary {
            case .daemonInfo:
                let system = DarwinEndpointUpdateApplySystem(
                    testDirectory: directory.path,
                    daemonInfoPath: fifoPath,
                    expectedOwnerID: geteuid(),
                    expectedGroupID: getegid()
                )
                operation = { _ = try system.installedReleaseVersion() }
            case .fixedPackage:
                let system = DarwinEndpointUpdateApplySystem(
                    testDirectory: directory.path,
                    daemonInfoPath: directory.path + "/Info.plist",
                    expectedOwnerID: geteuid(),
                    expectedGroupID: getegid()
                )
                operation = {
                    _ = try system.copyVerifiedPackage(Data([0x01]), to: fifoPath)
                }
            case .attemptRecord, .attemptTemporary:
                let store = DarwinEndpointUpdateApplyAttemptStore(
                    testDirectory: directory.path,
                    expectedOwnerID: geteuid(),
                    expectedGroupID: getegid()
                )
                operation = {
                    _ = try store.consumeAttempt(
                        manifestID: "00000000-0000-4000-8000-000000000001",
                        maximumAttempts: 2
                    )
                }
            }

            let rejection = await runFIFOOperation(path: fifoPath, operation: operation)
            #expect(rejection.completedPromptly, "\(boundary) blocked before file validation")
            #expect(rejection.result == .persistence)
            var status = stat()
            #expect(lstat(fifoPath, &status) == 0)
            #expect((status.st_mode & S_IFMT) == S_IFIFO)
        }
    }

    @Test("a permissive pre-existing root apply lock fails closed without mutation")
    func permissiveRootApplyLockFailsClosedWithoutMutation() throws {
        let directory = try ApplyTestDirectory()
        let lockPath = directory.path + "/.endpoint-update-apply-v1.lock"
        let unsafeMode = mode_t(S_IRUSR | S_IWUSR | S_IRGRP | S_IWGRP)
        #expect(FileManager.default.createFile(atPath: lockPath, contents: Data()))
        #expect(chown(lockPath, geteuid(), getegid()) == 0)
        #expect(chmod(lockPath, unsafeMode) == 0)
        let system = DarwinEndpointUpdateApplySystem(
            testDirectory: directory.path,
            daemonInfoPath: directory.path + "/Info.plist",
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )

        #expect(throws: EndpointUpdateApplyError.persistence) {
            _ = try system.acquireExclusiveLock()
        }

        var status = stat()
        #expect(lstat(lockPath, &status) == 0)
        #expect((status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == unsafeMode)
    }

    @Test("a hard-linked root apply lock fails closed without mutating either link")
    func hardLinkedRootApplyLockFailsClosedWithoutMutation() throws {
        let directory = try ApplyTestDirectory()
        let lockPath = directory.path + "/.endpoint-update-apply-v1.lock"
        let linkedPath = directory.path + "/linked-root-apply-lock"
        let original = Data("do-not-change".utf8)
        let originalMode = mode_t(S_IRUSR | S_IWUSR | S_IRGRP)
        #expect(FileManager.default.createFile(atPath: linkedPath, contents: original))
        #expect(chown(linkedPath, geteuid(), getegid()) == 0)
        #expect(chmod(linkedPath, originalMode) == 0)
        #expect(link(linkedPath, lockPath) == 0)
        let system = DarwinEndpointUpdateApplySystem(
            testDirectory: directory.path,
            daemonInfoPath: directory.path + "/Info.plist",
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )

        #expect(throws: EndpointUpdateApplyError.persistence) {
            _ = try system.acquireExclusiveLock()
        }

        var lockStatus = stat()
        var linkedStatus = stat()
        #expect(lstat(lockPath, &lockStatus) == 0)
        #expect(lstat(linkedPath, &linkedStatus) == 0)
        #expect(lockStatus.st_ino == linkedStatus.st_ino)
        #expect(lockStatus.st_nlink == 2)
        #expect((lockStatus.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == originalMode)
        #expect(try Data(contentsOf: URL(fileURLWithPath: linkedPath)) == original)
    }

    @Test("a symlinked root apply lock fails closed without mutating its target")
    func symlinkedRootApplyLockFailsClosedWithoutMutation() throws {
        let directory = try ApplyTestDirectory()
        let lockPath = directory.path + "/.endpoint-update-apply-v1.lock"
        let targetPath = directory.path + "/root-apply-lock-target"
        let original = Data("do-not-change".utf8)
        #expect(FileManager.default.createFile(atPath: targetPath, contents: original))
        #expect(symlink(targetPath, lockPath) == 0)
        let system = DarwinEndpointUpdateApplySystem(
            testDirectory: directory.path,
            daemonInfoPath: directory.path + "/Info.plist",
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )

        #expect(throws: EndpointUpdateApplyError.persistence) {
            _ = try system.acquireExclusiveLock()
        }

        #expect(try Data(contentsOf: URL(fileURLWithPath: targetPath)) == original)
    }

    @Test("the concrete root copy creates only the fixed private package file")
    func concreteRootCopyCreatesFixedPrivateFile() throws {
        let directory = try ApplyTestDirectory()
        let infoPath = directory.path + "/Info.plist"
        let system = DarwinEndpointUpdateApplySystem(
            testDirectory: directory.path,
            daemonInfoPath: infoPath,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )
        let data = Data([0x01, 0x02, 0x03, 0x04])
        let path = directory.path + "/endpoint-update-apply-v1.pkg"

        let package = try system.copyVerifiedPackage(data, to: path)

        #expect(package.url.path == path)
        #expect(package.size == UInt64(data.count))
        #expect(try Data(contentsOf: package.url) == data)
        var status = stat()
        #expect(lstat(path, &status) == 0)
        #expect((status.st_mode & S_IFMT) == S_IFREG)
        #expect((status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRUSR | S_IWUSR)
        #expect(status.st_uid == geteuid())
        #expect(status.st_gid == getegid())
        #expect(status.st_nlink == 1)
    }

    @Test("the concrete root copy refuses a symlink at the fixed package path")
    func concreteRootCopyRefusesSymlink() throws {
        let directory = try ApplyTestDirectory()
        let infoPath = directory.path + "/Info.plist"
        let system = DarwinEndpointUpdateApplySystem(
            testDirectory: directory.path,
            daemonInfoPath: infoPath,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )
        let target = directory.path + "/target"
        let path = directory.path + "/endpoint-update-apply-v1.pkg"
        let original = Data([0xAA])
        try original.write(to: URL(fileURLWithPath: target))
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: target)

        #expect(throws: EndpointUpdateApplyError.persistence) {
            try system.copyVerifiedPackage(Data([0xBB]), to: path)
        }
        #expect(try Data(contentsOf: URL(fileURLWithPath: target)) == original)
    }

    @Test("the concrete root copy refuses a non-private root directory")
    func concreteRootCopyRefusesNonPrivateDirectory() throws {
        let directory = try ApplyTestDirectory()
        guard chmod(directory.path, S_IRWXU | S_IRGRP | S_IXGRP) == 0 else {
            throw EndpointUpdateApplyError.persistence
        }
        let system = DarwinEndpointUpdateApplySystem(
            testDirectory: directory.path,
            daemonInfoPath: directory.path + "/Info.plist",
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )

        #expect(throws: EndpointUpdateApplyError.persistence) {
            try system.copyVerifiedPackage(
                Data([0x01]),
                to: directory.path + "/endpoint-update-apply-v1.pkg"
            )
        }
    }

    @Test("non-root execution is refused before any privileged boundary")
    func refusesNonRootBeforeBoundaries() throws {
        let boundaries = ApplyBoundaryRecorder()
        let composition = applyComposition(
            system: RecordingApplySystem(
                userID: 501,
                boundaries: boundaries
            )
        )

        #expect(throws: EndpointUpdateApplyError.notRoot) {
            try composition.runOnce()
        }
        #expect(boundaries.events == [])
    }

    @Test("root execution reads the staged slot while holding the exclusive apply lock")
    func rootReadIsExclusivelyLocked() throws {
        let boundaries = ApplyBoundaryRecorder()
        let composition = applyComposition(
            system: RecordingApplySystem(userID: 0, boundaries: boundaries),
            reader: RecordingApplyReader(boundaries: boundaries)
        )

        #expect(try composition.runOnce() == .noStagedPackage)
        #expect(boundaries.events == ["lock", "read", "unlock"])
    }

    @Test("an independently unverifiable staged manifest is rejected before privileged mutation")
    func rejectsUnverifiableManifestBeforeMutation() throws {
        let boundaries = ApplyBoundaryRecorder()
        let fixture = try applyFixture()
        let failureStore = InMemoryEndpointUpdateApplyFailureStore()
        let composition = applyComposition(
            system: RecordingApplySystem(userID: 0, boundaries: boundaries),
            reader: RecordingApplyReader(
                boundaries: boundaries,
                staged: fixture.staged
            ),
            verifier: RecordingApplyVerifier(boundaries: boundaries, accepted: nil),
            failureStore: failureStore
        )

        #expect(try composition.runOnce() == .failed)
        #expect(try failureStore.read() == EndpointUpdateApplyFailureDrop(
            manifestID: fixture.manifest.manifestId,
            stage: .apply,
            cause: .signatureMismatch
        ))
        #expect(boundaries.events == ["lock", "read", "verify", "unlock"])
    }

    @Test("an expired independently verified manifest is rejected before privileged mutation")
    func rejectsExpiredManifestBeforeMutation() throws {
        let boundaries = ApplyBoundaryRecorder()
        let fixture = try applyFixture()
        let failureStore = InMemoryEndpointUpdateApplyFailureStore()
        let composition = applyComposition(
            system: RecordingApplySystem(userID: 0, boundaries: boundaries),
            reader: RecordingApplyReader(boundaries: boundaries, staged: fixture.staged),
            verifier: RecordingApplyVerifier(
                boundaries: boundaries,
                accepted: fixture.manifest
            ),
            failureStore: failureStore,
            now: fixture.manifest.expiresAt
        )

        #expect(try composition.runOnce() == .failed)
        #expect(try failureStore.read() == EndpointUpdateApplyFailureDrop(
            manifestID: fixture.manifest.manifestId,
            stage: .apply,
            cause: .manifestExpired
        ))
        // The release read decides whether the install had already completed.
        #expect(boundaries.events == ["lock", "read", "verify", "version", "unlock"])
    }

    @Test("expiry after a completed install keeps the success and writes no expiry drop")
    func expiryAfterCompletedInstallIsNotAFailure() throws {
        let boundaries = ApplyBoundaryRecorder()
        let fixture = try applyFixture()
        let failureStore = InMemoryEndpointUpdateApplyFailureStore()
        let composition = applyComposition(
            system: RecordingApplySystem(
                userID: 0,
                boundaries: boundaries,
                installedVersion: fixture.manifest.releaseVersion
            ),
            reader: RecordingApplyReader(boundaries: boundaries, staged: fixture.staged),
            verifier: RecordingApplyVerifier(boundaries: boundaries, accepted: fixture.manifest),
            failureStore: failureStore,
            now: fixture.manifest.expiresAt
        )

        #expect(try composition.runOnce() == .alreadyInstalled)
        #expect(try failureStore.read() == nil)
    }

    @Test("expiry reached during assessment is rechecked before installer spawn")
    func rechecksExpiryImmediatelyBeforeSpawn() throws {
        let boundaries = ApplyBoundaryRecorder()
        let fixture = try applyFixture()
        let failureStore = InMemoryEndpointUpdateApplyFailureStore()
        let clock = ApplySequenceClock([
            fixture.manifest.issuedAt,
            fixture.manifest.expiresAt,
        ])
        let composition = applyComposition(
            system: RecordingApplySystem(userID: 0, boundaries: boundaries),
            reader: RecordingApplyReader(boundaries: boundaries, staged: fixture.staged),
            verifier: RecordingApplyVerifier(
                boundaries: boundaries,
                accepted: fixture.manifest
            ),
            assessor: RecordingApplyAssessor(
                boundaries: boundaries,
                assessment: EndpointUpdatePackageAssessment(
                    packageIdentifier: fixture.manifest.packageIdentifier,
                    developerTeamIdentifier: fixture.manifest.developerTeamIdentifier,
                    releaseVersion: fixture.manifest.releaseVersion
                )
            ),
            failureStore: failureStore,
            clock: { clock.read() }
        )

        #expect(try composition.runOnce() == .failed)
        #expect(try failureStore.read() == EndpointUpdateApplyFailureDrop(
            manifestID: fixture.manifest.manifestId,
            stage: .apply,
            cause: .manifestExpired
        ))
        #expect(boundaries.events == [
            "lock", "read", "verify", "copy", "assess", "version", "unlock",
        ])
    }

    @Test("a staged package with a different size is rejected before privileged mutation")
    func rejectsPackageSizeMismatchBeforeMutation() throws {
        let boundaries = ApplyBoundaryRecorder()
        let fixture = try applyFixture()
        let failureStore = InMemoryEndpointUpdateApplyFailureStore()
        let staged = EndpointUpdateStagedPackage(
            manifest: fixture.manifest,
            packageData: Data(fixture.staged.packageData.dropLast())
        )
        let composition = applyComposition(
            system: RecordingApplySystem(userID: 0, boundaries: boundaries),
            reader: RecordingApplyReader(boundaries: boundaries, staged: staged),
            verifier: RecordingApplyVerifier(
                boundaries: boundaries,
                accepted: fixture.manifest
            ),
            failureStore: failureStore,
            now: fixture.manifest.issuedAt
        )

        #expect(try composition.runOnce() == .failed)
        #expect(try failureStore.read() == EndpointUpdateApplyFailureDrop(
            manifestID: fixture.manifest.manifestId,
            stage: .apply,
            cause: .packageRejected
        ))
        #expect(boundaries.events == ["lock", "read", "verify", "unlock"])
    }

    @Test("a staged package with a different SHA-256 is rejected before privileged mutation")
    func rejectsPackageDigestMismatchBeforeMutation() throws {
        let boundaries = ApplyBoundaryRecorder()
        let fixture = try applyFixture()
        let failureStore = InMemoryEndpointUpdateApplyFailureStore()
        var packageData = fixture.staged.packageData
        packageData[packageData.startIndex] ^= 0xFF
        let staged = EndpointUpdateStagedPackage(
            manifest: fixture.manifest,
            packageData: packageData
        )
        let composition = applyComposition(
            system: RecordingApplySystem(userID: 0, boundaries: boundaries),
            reader: RecordingApplyReader(boundaries: boundaries, staged: staged),
            verifier: RecordingApplyVerifier(
                boundaries: boundaries,
                accepted: fixture.manifest
            ),
            failureStore: failureStore,
            now: fixture.manifest.issuedAt
        )

        #expect(try composition.runOnce() == .failed)
        #expect(try failureStore.read() == EndpointUpdateApplyFailureDrop(
            manifestID: fixture.manifest.manifestId,
            stage: .apply,
            cause: .packageRejected
        ))
        #expect(boundaries.events == ["lock", "read", "verify", "unlock"])
    }

    @Test("verified bytes are copied to the fixed root path before package assessment")
    func copiesVerifiedBytesBeforeAssessment() throws {
        let boundaries = ApplyBoundaryRecorder()
        let fixture = try applyFixture()
        let composition = applyComposition(
            system: RecordingApplySystem(userID: 0, boundaries: boundaries),
            reader: RecordingApplyReader(boundaries: boundaries, staged: fixture.staged),
            verifier: RecordingApplyVerifier(
                boundaries: boundaries,
                accepted: fixture.manifest
            ),
            assessor: RecordingApplyAssessor(
                boundaries: boundaries,
                assessment: EndpointUpdatePackageAssessment(
                    packageIdentifier: fixture.manifest.packageIdentifier,
                    developerTeamIdentifier: fixture.manifest.developerTeamIdentifier,
                    releaseVersion: fixture.manifest.releaseVersion
                )
            ),
            now: fixture.manifest.issuedAt
        )

        #expect(try composition.runOnce() == .installed)
        #expect(boundaries.copies == [RecordedApplyCopy(
            data: fixture.staged.packageData,
            path: EndpointUpdateApplyComposition<
                RecordingApplyReader,
                RecordingApplyVerifier,
                RecordingApplyAssessor,
                InMemoryEndpointUpdateRollbackFloorStore,
                RecordingAttemptStore,
                InMemoryEndpointUpdateApplyFailureStore,
                RecordingApplySystem
            >.fixedPackagePath
        )])
        #expect(boundaries.events == [
            "lock", "read", "verify", "copy", "assess", "version", "attempt", "spawn", "unlock",
        ])
    }

    @Test("an assessor refusal records its assessment-stage terminal failure")
    func assessorRefusalRecordsAssessmentFailure() throws {
        let boundaries = ApplyBoundaryRecorder()
        let fixture = try applyFixture()
        let failureStore = InMemoryEndpointUpdateApplyFailureStore()
        let composition = applyComposition(
            system: RecordingApplySystem(userID: 0, boundaries: boundaries),
            reader: RecordingApplyReader(boundaries: boundaries, staged: fixture.staged),
            verifier: RecordingApplyVerifier(boundaries: boundaries, accepted: fixture.manifest),
            assessor: RecordingApplyAssessor(boundaries: boundaries, assessment: nil),
            failureStore: failureStore,
            now: fixture.manifest.issuedAt
        )

        #expect(try composition.runOnce() == .failed)
        #expect(try failureStore.read() == EndpointUpdateApplyFailureDrop(
            manifestID: fixture.manifest.manifestId,
            stage: .assessment,
            cause: .assessmentRejected
        ))
    }

    @Test("an already installed release is a no-op recovery without consuming an attempt")
    func equalInstalledReleaseIsNoOpRecovery() throws {
        let boundaries = ApplyBoundaryRecorder()
        let fixture = try applyFixture()
        let composition = applyComposition(
            system: RecordingApplySystem(
                userID: 0,
                boundaries: boundaries,
                installedVersion: fixture.manifest.releaseVersion
            ),
            reader: RecordingApplyReader(boundaries: boundaries, staged: fixture.staged),
            verifier: RecordingApplyVerifier(
                boundaries: boundaries,
                accepted: fixture.manifest
            ),
            assessor: RecordingApplyAssessor(
                boundaries: boundaries,
                assessment: EndpointUpdatePackageAssessment(
                    packageIdentifier: fixture.manifest.packageIdentifier,
                    developerTeamIdentifier: fixture.manifest.developerTeamIdentifier,
                    releaseVersion: fixture.manifest.releaseVersion
                )
            ),
            now: fixture.manifest.issuedAt
        )

        #expect(try composition.runOnce() == .alreadyInstalled)
        #expect(boundaries.events == [
            "lock", "read", "verify", "copy", "assess", "version", "unlock",
        ])
    }

    @Test("a failed attempt with a matching bundle version is retried, then fails terminally")
    func failedAttemptWithMatchingBundleVersionIsRetried() throws {
        let fixture = try applyFixture()
        let maximumAttempts = EndpointUpdateApplyLimitsV1.maximumApplyAttemptsPerManifest

        func run(
            acceptance: EndpointUpdateApplyAttemptAcceptance,
            spawnStatus: Int32,
            failureStore: InMemoryEndpointUpdateApplyFailureStore
        ) throws -> (EndpointUpdateApplyRunOutcome, ApplyBoundaryRecorder) {
            let boundaries = ApplyBoundaryRecorder()
            let composition = applyComposition(
                system: RecordingApplySystem(
                    userID: 0,
                    boundaries: boundaries,
                    installedVersion: fixture.manifest.releaseVersion,
                    spawnStatus: spawnStatus
                ),
                reader: RecordingApplyReader(boundaries: boundaries, staged: fixture.staged),
                verifier: RecordingApplyVerifier(boundaries: boundaries, accepted: fixture.manifest),
                assessor: RecordingApplyAssessor(
                    boundaries: boundaries,
                    assessment: EndpointUpdatePackageAssessment(
                        packageIdentifier: fixture.manifest.packageIdentifier,
                        developerTeamIdentifier: fixture.manifest.developerTeamIdentifier,
                        releaseVersion: fixture.manifest.releaseVersion
                    )
                ),
                attempts: RecordingAttemptStore(
                    boundaries: boundaries,
                    acceptance: acceptance,
                    failedManifestIDs: [fixture.manifest.manifestId]
                ),
                failureStore: failureStore,
                now: fixture.manifest.issuedAt
            )
            return (try composition.runOnce(), boundaries)
        }

        let retryStore = InMemoryEndpointUpdateApplyFailureStore()
        let (retried, retryBoundaries) = try run(
            acceptance: .allowed(attempt: 2),
            spawnStatus: 0,
            failureStore: retryStore
        )
        #expect(retried == .installed)
        #expect(retryBoundaries.invocations.count == 1)
        #expect(retryBoundaries.successes == [fixture.manifest.manifestId])
        #expect(try retryStore.read() == nil)

        let stillFailing = InMemoryEndpointUpdateApplyFailureStore()
        let (failedAgain, failedBoundaries) = try run(
            acceptance: .allowed(attempt: maximumAttempts),
            spawnStatus: 1,
            failureStore: stillFailing
        )
        #expect(failedAgain == .failed)
        #expect(failedBoundaries.invocations.count == 1)
        #expect(failedBoundaries.successes.isEmpty)
        #expect(try stillFailing.read() == EndpointUpdateApplyFailureDrop(
            manifestID: fixture.manifest.manifestId,
            stage: .apply,
            cause: .installerFailed
        ))

        let exhaustedStore = InMemoryEndpointUpdateApplyFailureStore()
        let (exhausted, exhaustedBoundaries) = try run(
            acceptance: .exhausted,
            spawnStatus: 0,
            failureStore: exhaustedStore
        )
        #expect(exhausted == .failed)
        #expect(exhaustedBoundaries.invocations.isEmpty)
        #expect(try exhaustedStore.read() == EndpointUpdateApplyFailureDrop(
            manifestID: fixture.manifest.manifestId,
            stage: .apply,
            cause: .applyAttemptsExhausted
        ))
    }

    @Test("the attempt store reports a failed attempt until a clean installer run retires it")
    func attemptStoreRetiresCounterOnSuccess() throws {
        let directory = try ApplyTestDirectory()
        let manifestID = "00000000-0000-4000-8000-000000000001"
        let otherID = "00000000-0000-4000-8000-000000000002"
        let store = DarwinEndpointUpdateApplyAttemptStore(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )
        let recordPath = directory.path + "/endpoint-update-apply-attempts-v1.json"

        #expect(try store.hasFailedAttempt(manifestID: manifestID) == false)
        #expect(try store.consumeAttempt(manifestID: manifestID, maximumAttempts: 2) == .allowed(attempt: 1))
        #expect(try store.hasFailedAttempt(manifestID: manifestID))
        #expect(try store.hasFailedAttempt(manifestID: otherID) == false)

        try store.recordSuccess(manifestID: otherID)
        #expect(try store.hasFailedAttempt(manifestID: manifestID))

        try store.recordSuccess(manifestID: manifestID)
        #expect(try store.hasFailedAttempt(manifestID: manifestID) == false)
        #expect(!FileManager.default.fileExists(atPath: recordPath))
        #expect(try store.consumeAttempt(manifestID: manifestID, maximumAttempts: 2) == .allowed(attempt: 1))
    }

    @Test("a failed install that replaced the bundle leaves a hold the daemon honours until the install completes")
    func failedInstallThatReplacedTheBundleHoldsForRetry() throws {
        let fixture = try applyFixture()
        let manifestID = fixture.manifest.manifestId
        let hold = EndpointUpdateApplyFailureDrop(
            manifestID: manifestID,
            stage: .apply,
            cause: .installerFailed,
            retryPending: true
        )
        let maximumAttempts = EndpointUpdateApplyLimitsV1.maximumApplyAttemptsPerManifest

        func run(
            installedVersion: String,
            installedVersionAfterSpawn: String? = nil,
            spawnStatus: Int32,
            acceptance: EndpointUpdateApplyAttemptAcceptance,
            failedAttempt: Bool,
            failureStore: InMemoryEndpointUpdateApplyFailureStore
        ) throws -> EndpointUpdateApplyRunOutcome {
            let boundaries = ApplyBoundaryRecorder()
            return try applyComposition(
                system: RecordingApplySystem(
                    userID: 0,
                    boundaries: boundaries,
                    installedVersion: installedVersion,
                    installedVersionAfterSpawn: installedVersionAfterSpawn,
                    spawnStatus: spawnStatus
                ),
                reader: RecordingApplyReader(boundaries: boundaries, staged: fixture.staged),
                verifier: RecordingApplyVerifier(boundaries: boundaries, accepted: fixture.manifest),
                assessor: RecordingApplyAssessor(
                    boundaries: boundaries,
                    assessment: EndpointUpdatePackageAssessment(
                        packageIdentifier: fixture.manifest.packageIdentifier,
                        developerTeamIdentifier: fixture.manifest.developerTeamIdentifier,
                        releaseVersion: fixture.manifest.releaseVersion
                    )
                ),
                attempts: RecordingAttemptStore(
                    boundaries: boundaries,
                    acceptance: acceptance,
                    failedManifestIDs: failedAttempt ? [manifestID] : []
                ),
                failureStore: failureStore,
                now: fixture.manifest.issuedAt
            ).runOnce()
        }

        // First attempt: the payload is replaced, then the installer fails.
        let held = InMemoryEndpointUpdateApplyFailureStore()
        #expect(try run(
            installedVersion: "1.0.0",
            installedVersionAfterSpawn: fixture.manifest.releaseVersion,
            spawnStatus: 1,
            acceptance: .allowed(attempt: 1),
            failedAttempt: false,
            failureStore: held
        ) == .retryableFailure)
        #expect(try held.read() == hold)

        // The retry succeeds: the hold lifts so the daemon can report applied.
        #expect(try run(
            installedVersion: fixture.manifest.releaseVersion,
            spawnStatus: 0,
            acceptance: .allowed(attempt: 2),
            failedAttempt: true,
            failureStore: held
        ) == .installed)
        #expect(try held.read() == nil)

        // The retry fails again within budget: the hold stays.
        let stillHeld = InMemoryEndpointUpdateApplyFailureStore(hold)
        #expect(try run(
            installedVersion: fixture.manifest.releaseVersion,
            spawnStatus: 1,
            acceptance: .allowed(attempt: maximumAttempts - 1),
            failedAttempt: true,
            failureStore: stillHeld
        ) == .retryableFailure)
        #expect(try stillHeld.read() == hold)

        // The budget runs out: the terminal drop replaces the hold.
        let exhausted = InMemoryEndpointUpdateApplyFailureStore(hold)
        #expect(try run(
            installedVersion: fixture.manifest.releaseVersion,
            spawnStatus: 1,
            acceptance: .allowed(attempt: maximumAttempts),
            failedAttempt: true,
            failureStore: exhausted
        ) == .failed)
        #expect(try exhausted.read() == EndpointUpdateApplyFailureDrop(
            manifestID: manifestID,
            stage: .apply,
            cause: .installerFailed
        ))

        // A failure before the bundle changes leaves the same hold: the hold is
        // written before the installer starts, so it cannot depend on what the
        // installer did. A hold with the old bundle version reports nothing.
        let untouched = InMemoryEndpointUpdateApplyFailureStore()
        #expect(try run(
            installedVersion: "1.0.0",
            spawnStatus: 1,
            acceptance: .allowed(attempt: 1),
            failedAttempt: false,
            failureStore: untouched
        ) == .retryableFailure)
        #expect(try untouched.read() == hold)

        // A completed install with no failed attempt clears a leftover hold for
        // this manifest and never touches a hold or refusal for another one.
        let leftover = InMemoryEndpointUpdateApplyFailureStore(hold)
        #expect(try run(
            installedVersion: fixture.manifest.releaseVersion,
            spawnStatus: 0,
            acceptance: .allowed(attempt: 1),
            failedAttempt: false,
            failureStore: leftover
        ) == .alreadyInstalled)
        #expect(try leftover.read() == nil)

        let otherHold = EndpointUpdateApplyFailureDrop(
            manifestID: "ffffffff-ffff-4fff-8fff-ffffffffffff",
            stage: .apply,
            cause: .installerFailed,
            retryPending: true
        )
        let other = InMemoryEndpointUpdateApplyFailureStore(otherHold)
        #expect(try run(
            installedVersion: fixture.manifest.releaseVersion,
            spawnStatus: 0,
            acceptance: .allowed(attempt: 1),
            failedAttempt: false,
            failureStore: other
        ) == .alreadyInstalled)
        #expect(try other.read() == otherHold)
    }

    @Test("an ordering-equivalent release with a different identity is not forward")
    func rejectsOrderingEquivalentDifferentReleaseIdentity() throws {
        let boundaries = ApplyBoundaryRecorder()
        let fixture = try applyFixture()
        let failureStore = InMemoryEndpointUpdateApplyFailureStore()
        var manifest = fixture.manifest
        manifest.releaseVersion = "2.0.0.0"
        let staged = EndpointUpdateStagedPackage(
            manifest: manifest,
            packageData: fixture.staged.packageData
        )
        let composition = applyComposition(
            system: RecordingApplySystem(
                userID: 0,
                boundaries: boundaries,
                installedVersion: "2.0.0"
            ),
            reader: RecordingApplyReader(boundaries: boundaries, staged: staged),
            verifier: RecordingApplyVerifier(
                boundaries: boundaries,
                accepted: manifest
            ),
            assessor: RecordingApplyAssessor(
                boundaries: boundaries,
                assessment: EndpointUpdatePackageAssessment(
                    packageIdentifier: manifest.packageIdentifier,
                    developerTeamIdentifier: manifest.developerTeamIdentifier,
                    releaseVersion: manifest.releaseVersion
                )
            ),
            failureStore: failureStore,
            now: manifest.issuedAt
        )

        #expect(try composition.runOnce() == .failed)
        #expect(try failureStore.read() == EndpointUpdateApplyFailureDrop(
            manifestID: manifest.manifestId,
            stage: .rollbackAuthorization,
            cause: .rollbackFloor
        ))
        #expect(boundaries.events == [
            "lock", "read", "verify", "copy", "assess", "version", "unlock",
        ])
        #expect(boundaries.attempts.isEmpty)
        #expect(boundaries.invocations.isEmpty)
    }

    @Test("a non-forward release is rejected before consuming an attempt")
    func rejectsNonForwardRelease() throws {
        let boundaries = ApplyBoundaryRecorder()
        let fixture = try applyFixture()
        let failureStore = InMemoryEndpointUpdateApplyFailureStore()
        let composition = applyComposition(
            system: RecordingApplySystem(
                userID: 0,
                boundaries: boundaries,
                installedVersion: "3.0.0"
            ),
            reader: RecordingApplyReader(boundaries: boundaries, staged: fixture.staged),
            verifier: RecordingApplyVerifier(
                boundaries: boundaries,
                accepted: fixture.manifest
            ),
            assessor: RecordingApplyAssessor(
                boundaries: boundaries,
                assessment: EndpointUpdatePackageAssessment(
                    packageIdentifier: fixture.manifest.packageIdentifier,
                    developerTeamIdentifier: fixture.manifest.developerTeamIdentifier,
                    releaseVersion: fixture.manifest.releaseVersion
                )
            ),
            failureStore: failureStore,
            now: fixture.manifest.issuedAt
        )

        #expect(try composition.runOnce() == .failed)
        #expect(try failureStore.read() == EndpointUpdateApplyFailureDrop(
            manifestID: fixture.manifest.manifestId,
            stage: .rollbackAuthorization,
            cause: .rollbackFloor
        ))
        #expect(boundaries.events == [
            "lock", "read", "verify", "copy", "assess", "version", "unlock",
        ])
    }

    @Test("a forward release consumes an attempt using only the generated per-manifest limit")
    func forwardReleaseUsesGeneratedAttemptLimit() throws {
        let boundaries = ApplyBoundaryRecorder()
        let fixture = try applyFixture()
        let attempts = RecordingAttemptStore(
            boundaries: boundaries,
            acceptance: .allowed(attempt: 1)
        )
        let composition = applyComposition(
            system: RecordingApplySystem(userID: 0, boundaries: boundaries),
            reader: RecordingApplyReader(boundaries: boundaries, staged: fixture.staged),
            verifier: RecordingApplyVerifier(
                boundaries: boundaries,
                accepted: fixture.manifest
            ),
            assessor: RecordingApplyAssessor(
                boundaries: boundaries,
                assessment: EndpointUpdatePackageAssessment(
                    packageIdentifier: fixture.manifest.packageIdentifier,
                    developerTeamIdentifier: fixture.manifest.developerTeamIdentifier,
                    releaseVersion: fixture.manifest.releaseVersion
                )
            ),
            attempts: attempts,
            now: fixture.manifest.issuedAt
        )

        #expect(try composition.runOnce() == .installed)
        #expect(boundaries.attempts == [RecordedApplyAttempt(
            manifestID: fixture.manifest.manifestId,
            maximumAttempts: EndpointUpdateApplyLimitsV1.maximumApplyAttemptsPerManifest
        )])
        #expect(boundaries.events == [
            "lock", "read", "verify", "copy", "assess", "version", "attempt", "spawn", "unlock",
        ])
    }

    @Test("attempt-store persistence failure records an apply-stage terminal failure")
    func attemptStorePersistenceFailureRecordsTerminalFailure() throws {
        let boundaries = ApplyBoundaryRecorder()
        let fixture = try applyFixture()
        let failureStore = InMemoryEndpointUpdateApplyFailureStore()
        let composition = applyComposition(
            system: RecordingApplySystem(userID: 0, boundaries: boundaries),
            reader: RecordingApplyReader(boundaries: boundaries, staged: fixture.staged),
            verifier: RecordingApplyVerifier(boundaries: boundaries, accepted: fixture.manifest),
            assessor: RecordingApplyAssessor(
                boundaries: boundaries,
                assessment: EndpointUpdatePackageAssessment(
                    packageIdentifier: fixture.manifest.packageIdentifier,
                    developerTeamIdentifier: fixture.manifest.developerTeamIdentifier,
                    releaseVersion: fixture.manifest.releaseVersion
                )
            ),
            attempts: RecordingAttemptStore(
                boundaries: boundaries,
                acceptance: .allowed(attempt: 1),
                error: EndpointUpdateApplyError.persistence
            ),
            failureStore: failureStore,
            now: fixture.manifest.issuedAt
        )

        #expect(try composition.runOnce() == .failed)
        #expect(try failureStore.read() == EndpointUpdateApplyFailureDrop(
            manifestID: fixture.manifest.manifestId,
            stage: .apply,
            cause: .persistence
        ))
        #expect(!boundaries.events.contains("spawn"))
    }

    @Test("an exhausted manifest records a durable failed result without spawning installer")
    func exhaustedManifestRecordsFailure() throws {
        let boundaries = ApplyBoundaryRecorder()
        let fixture = try applyFixture()
        let failureStore = InMemoryEndpointUpdateApplyFailureStore()
        let composition = applyComposition(
            system: RecordingApplySystem(userID: 0, boundaries: boundaries),
            reader: RecordingApplyReader(boundaries: boundaries, staged: fixture.staged),
            verifier: RecordingApplyVerifier(
                boundaries: boundaries,
                accepted: fixture.manifest
            ),
            assessor: RecordingApplyAssessor(
                boundaries: boundaries,
                assessment: EndpointUpdatePackageAssessment(
                    packageIdentifier: fixture.manifest.packageIdentifier,
                    developerTeamIdentifier: fixture.manifest.developerTeamIdentifier,
                    releaseVersion: fixture.manifest.releaseVersion
                )
            ),
            attempts: RecordingAttemptStore(
                boundaries: boundaries,
                acceptance: .exhausted
            ),
            failureStore: failureStore,
            now: fixture.manifest.issuedAt
        )

        #expect(try composition.runOnce() == .failed)
        // Exhausted before the installer ever ran, which is a different fleet
        // answer from an installer that ran and exited non-zero -- the whole
        // point of control-plane#57's reason code.
        #expect(try failureStore.read() == EndpointUpdateApplyFailureDrop(
            manifestID: fixture.manifest.manifestId,
            stage: .apply,
            cause: .applyAttemptsExhausted
        ))
        #expect(!boundaries.events.contains("spawn"))
    }

    @Test("attempt exhaustion remains for the current manifest across process restart")
    func attemptsPersistForCurrentManifest() throws {
        let directory = try ApplyTestDirectory()
        let firstManifestID = "00000000-0000-4000-8000-000000000001"
        let first = DarwinEndpointUpdateApplyAttemptStore(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )
        #expect(try first.consumeAttempt(manifestID: firstManifestID, maximumAttempts: 2) == .allowed(attempt: 1))

        let restarted = DarwinEndpointUpdateApplyAttemptStore(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )
        #expect(try restarted.consumeAttempt(manifestID: firstManifestID, maximumAttempts: 2) == .allowed(attempt: 2))
        #expect(try restarted.consumeAttempt(manifestID: firstManifestID, maximumAttempts: 2) == .exhausted)
    }

    @Test("a newly staged manifest retires the obsolete attempt counter")
    func attemptStoreRetainsOnlyCurrentManifest() throws {
        let directory = try ApplyTestDirectory()
        let firstManifestID = "00000000-0000-4000-8000-000000000001"
        let secondManifestID = "00000000-0000-4000-8000-000000000002"
        let store = DarwinEndpointUpdateApplyAttemptStore(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )

        #expect(try store.consumeAttempt(manifestID: firstManifestID, maximumAttempts: 2) == .allowed(attempt: 1))
        #expect(try store.consumeAttempt(manifestID: secondManifestID, maximumAttempts: 2) == .allowed(attempt: 1))
        #expect(try store.consumeAttempt(manifestID: firstManifestID, maximumAttempts: 2) == .allowed(attempt: 1))

        let record = try JSONSerialization.jsonObject(
            with: Data(contentsOf: URL(fileURLWithPath: directory.path + "/endpoint-update-apply-attempts-v1.json"))
        ) as? [String: [String: Int]]
        #expect(record == ["attemptsByManifest": [firstManifestID: 1]])
    }

    @Test("a permissive pre-existing attempt lock fails closed without mutation")
    func permissiveAttemptLockFailsClosedWithoutMutation() throws {
        let directory = try ApplyTestDirectory()
        let lockPath = directory.path + "/.endpoint-update-apply-attempts-v1.lock"
        let recordPath = directory.path + "/endpoint-update-apply-attempts-v1.json"
        let unsafeMode = mode_t(S_IRUSR | S_IWUSR | S_IRGRP | S_IWGRP)
        #expect(FileManager.default.createFile(atPath: lockPath, contents: Data()))
        #expect(chown(lockPath, geteuid(), getegid()) == 0)
        #expect(chmod(lockPath, unsafeMode) == 0)
        let store = DarwinEndpointUpdateApplyAttemptStore(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )

        #expect(throws: EndpointUpdateApplyAttemptStoreError.persistence) {
            try store.consumeAttempt(
                manifestID: "00000000-0000-4000-8000-000000000001",
                maximumAttempts: 2
            )
        }

        var status = stat()
        #expect(lstat(lockPath, &status) == 0)
        #expect((status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == unsafeMode)
        #expect(!FileManager.default.fileExists(atPath: recordPath))
    }

    @Test("a hard-linked attempt lock fails closed without mutating either link")
    func hardLinkedAttemptLockFailsClosedWithoutMutation() throws {
        let directory = try ApplyTestDirectory()
        let lockPath = directory.path + "/.endpoint-update-apply-attempts-v1.lock"
        let linkedPath = directory.path + "/linked-attempt-lock"
        let recordPath = directory.path + "/endpoint-update-apply-attempts-v1.json"
        let original = Data("do-not-change".utf8)
        let originalMode = mode_t(S_IRUSR | S_IWUSR | S_IRGRP)
        #expect(FileManager.default.createFile(atPath: linkedPath, contents: original))
        #expect(chown(linkedPath, geteuid(), getegid()) == 0)
        #expect(chmod(linkedPath, originalMode) == 0)
        #expect(link(linkedPath, lockPath) == 0)
        let store = DarwinEndpointUpdateApplyAttemptStore(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )

        #expect(throws: EndpointUpdateApplyAttemptStoreError.persistence) {
            try store.consumeAttempt(
                manifestID: "00000000-0000-4000-8000-000000000001",
                maximumAttempts: 2
            )
        }

        var lockStatus = stat()
        var linkedStatus = stat()
        #expect(lstat(lockPath, &lockStatus) == 0)
        #expect(lstat(linkedPath, &linkedStatus) == 0)
        #expect(lockStatus.st_ino == linkedStatus.st_ino)
        #expect(lockStatus.st_nlink == 2)
        #expect((lockStatus.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == originalMode)
        #expect(try Data(contentsOf: URL(fileURLWithPath: linkedPath)) == original)
        #expect(!FileManager.default.fileExists(atPath: recordPath))
    }

    @Test("a symlinked attempt lock fails closed without mutating its target")
    func symlinkedAttemptLockFailsClosedWithoutMutation() throws {
        let directory = try ApplyTestDirectory()
        let lockPath = directory.path + "/.endpoint-update-apply-attempts-v1.lock"
        let targetPath = directory.path + "/attempt-lock-target"
        let recordPath = directory.path + "/endpoint-update-apply-attempts-v1.json"
        let original = Data("do-not-change".utf8)
        #expect(FileManager.default.createFile(atPath: targetPath, contents: original))
        #expect(symlink(targetPath, lockPath) == 0)
        let store = DarwinEndpointUpdateApplyAttemptStore(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )

        #expect(throws: EndpointUpdateApplyAttemptStoreError.persistence) {
            try store.consumeAttempt(
                manifestID: "00000000-0000-4000-8000-000000000001",
                maximumAttempts: 2
            )
        }

        #expect(try Data(contentsOf: URL(fileURLWithPath: targetPath)) == original)
        #expect(!FileManager.default.fileExists(atPath: recordPath))
    }

    @Test("a nonempty pre-existing attempt lock fails closed without mutation")
    func nonemptyAttemptLockFailsClosedWithoutMutation() throws {
        let directory = try ApplyTestDirectory()
        let lockPath = directory.path + "/.endpoint-update-apply-attempts-v1.lock"
        let recordPath = directory.path + "/endpoint-update-apply-attempts-v1.json"
        let original = Data("unexpected-lock-content".utf8)
        #expect(FileManager.default.createFile(atPath: lockPath, contents: original))
        #expect(chown(lockPath, geteuid(), getegid()) == 0)
        #expect(chmod(lockPath, S_IRUSR | S_IWUSR) == 0)
        let store = DarwinEndpointUpdateApplyAttemptStore(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )

        #expect(throws: EndpointUpdateApplyAttemptStoreError.persistence) {
            try store.consumeAttempt(
                manifestID: "00000000-0000-4000-8000-000000000001",
                maximumAttempts: 2
            )
        }

        #expect(try Data(contentsOf: URL(fileURLWithPath: lockPath)) == original)
        #expect(!FileManager.default.fileExists(atPath: recordPath))
    }

    @Test("installer receives only the fixed root package path and closed arguments")
    func spawnsInstallerWithFixedInvocation() throws {
        let boundaries = ApplyBoundaryRecorder()
        let fixture = try applyFixture()
        let composition = applyComposition(
            system: RecordingApplySystem(userID: 0, boundaries: boundaries),
            reader: RecordingApplyReader(boundaries: boundaries, staged: fixture.staged),
            verifier: RecordingApplyVerifier(
                boundaries: boundaries,
                accepted: fixture.manifest
            ),
            assessor: RecordingApplyAssessor(
                boundaries: boundaries,
                assessment: EndpointUpdatePackageAssessment(
                    packageIdentifier: fixture.manifest.packageIdentifier,
                    developerTeamIdentifier: fixture.manifest.developerTeamIdentifier,
                    releaseVersion: fixture.manifest.releaseVersion
                )
            ),
            now: fixture.manifest.issuedAt
        )

        #expect(try composition.runOnce() == .installed)
        #expect(boundaries.invocations == [EndpointUpdateInstallerInvocation(
            executablePath: "/usr/sbin/installer",
            arguments: [
                "-pkg",
                "/private/var/db/brewmdm-installer/endpoint-update-apply-v1.pkg",
                "-target",
                "/",
            ],
            environment: ["PATH=/usr/bin:/bin:/usr/sbin:/sbin"]
        )])
    }

    @Test("the final failed installer attempt records the durable failed result")
    func finalInstallerFailureRecordsResult() throws {
        let boundaries = ApplyBoundaryRecorder()
        let fixture = try applyFixture()
        let failureStore = InMemoryEndpointUpdateApplyFailureStore()
        let composition = applyComposition(
            system: RecordingApplySystem(
                userID: 0,
                boundaries: boundaries,
                spawnStatus: 1
            ),
            reader: RecordingApplyReader(boundaries: boundaries, staged: fixture.staged),
            verifier: RecordingApplyVerifier(
                boundaries: boundaries,
                accepted: fixture.manifest
            ),
            assessor: RecordingApplyAssessor(
                boundaries: boundaries,
                assessment: EndpointUpdatePackageAssessment(
                    packageIdentifier: fixture.manifest.packageIdentifier,
                    developerTeamIdentifier: fixture.manifest.developerTeamIdentifier,
                    releaseVersion: fixture.manifest.releaseVersion
                )
            ),
            attempts: RecordingAttemptStore(
                boundaries: boundaries,
                acceptance: .allowed(
                    attempt: EndpointUpdateApplyLimitsV1.maximumApplyAttemptsPerManifest
                )
            ),
            failureStore: failureStore,
            now: fixture.manifest.issuedAt
        )

        #expect(try composition.runOnce() == .failed)
        #expect(try failureStore.read() == EndpointUpdateApplyFailureDrop(
            manifestID: fixture.manifest.manifestId,
            stage: .apply,
            cause: .installerFailed
        ))
    }

    @Test("a nonfinal failed installer attempt remains retryable with a hold and no terminal drop")
    func nonfinalInstallerFailureRemainsRetryable() throws {
        let boundaries = ApplyBoundaryRecorder()
        let fixture = try applyFixture()
        let failureStore = InMemoryEndpointUpdateApplyFailureStore()
        let maximumAttempts = EndpointUpdateApplyLimitsV1.maximumApplyAttemptsPerManifest
        let nonfinalAttempt = maximumAttempts - 1
        #expect(nonfinalAttempt > 0)
        let composition = applyComposition(
            system: RecordingApplySystem(
                userID: 0,
                boundaries: boundaries,
                spawnStatus: 1
            ),
            reader: RecordingApplyReader(boundaries: boundaries, staged: fixture.staged),
            verifier: RecordingApplyVerifier(
                boundaries: boundaries,
                accepted: fixture.manifest
            ),
            assessor: RecordingApplyAssessor(
                boundaries: boundaries,
                assessment: EndpointUpdatePackageAssessment(
                    packageIdentifier: fixture.manifest.packageIdentifier,
                    developerTeamIdentifier: fixture.manifest.developerTeamIdentifier,
                    releaseVersion: fixture.manifest.releaseVersion
                )
            ),
            attempts: RecordingAttemptStore(
                boundaries: boundaries,
                acceptance: .allowed(attempt: nonfinalAttempt)
            ),
            failureStore: failureStore,
            now: fixture.manifest.issuedAt
        )

        #expect(try composition.runOnce() == .retryableFailure)
        #expect(boundaries.invocations.count == 1)
        #expect(try failureStore.read() == EndpointUpdateApplyFailureDrop(
            manifestID: fixture.manifest.manifestId,
            stage: .apply,
            cause: .installerFailed,
            retryPending: true
        ))
    }

    @Test("the retry hold is durable before the installer starts, so a postinstall daemon restart sees it")
    func retryHoldIsWrittenBeforeTheInstallerStarts() throws {
        let fixture = try applyFixture()
        let manifestID = fixture.manifest.manifestId
        let hold = EndpointUpdateApplyFailureDrop(
            manifestID: manifestID,
            stage: .apply,
            cause: .installerFailed,
            retryPending: true
        )

        struct Run {
            let outcome: EndpointUpdateApplyRunOutcome
            let seenAtSpawn: EndpointUpdateApplyFailureDrop?
            let store: InMemoryEndpointUpdateApplyFailureStore
        }

        func run(spawnStatus: Int32) throws -> Run {
            let boundaries = ApplyBoundaryRecorder()
            let store = InMemoryEndpointUpdateApplyFailureStore()
            let seenAtSpawn = SpawnTimeFailureObservation()
            let outcome = try applyComposition(
                system: RecordingApplySystem(
                    userID: 0,
                    boundaries: boundaries,
                    spawnStatus: spawnStatus,
                    onSpawn: { seenAtSpawn.record(try? store.read()) }
                ),
                reader: RecordingApplyReader(boundaries: boundaries, staged: fixture.staged),
                verifier: RecordingApplyVerifier(boundaries: boundaries, accepted: fixture.manifest),
                assessor: RecordingApplyAssessor(
                    boundaries: boundaries,
                    assessment: EndpointUpdatePackageAssessment(
                        packageIdentifier: fixture.manifest.packageIdentifier,
                        developerTeamIdentifier: fixture.manifest.developerTeamIdentifier,
                        releaseVersion: fixture.manifest.releaseVersion
                    )
                ),
                attempts: RecordingAttemptStore(
                    boundaries: boundaries,
                    acceptance: .allowed(attempt: 1)
                ),
                failureStore: store,
                now: fixture.manifest.issuedAt
            ).runOnce()
            return Run(outcome: outcome, seenAtSpawn: seenAtSpawn.value, store: store)
        }

        // A clean first run: the hold is already in place while the installer
        // runs, and is gone once it completes.
        let installed = try run(spawnStatus: 0)
        #expect(installed.outcome == .installed)
        #expect(installed.seenAtSpawn == hold)
        #expect(try installed.store.read() == nil)

        // A failed first run leaves the hold for the retry.
        let failed = try run(spawnStatus: 1)
        #expect(failed.outcome == .retryableFailure)
        #expect(failed.seenAtSpawn == hold)
        #expect(try failed.store.read() == hold)
    }
}

private func applyComposition(
    system: RecordingApplySystem,
    reader: RecordingApplyReader? = nil,
    verifier: RecordingApplyVerifier? = nil,
    assessor: RecordingApplyAssessor? = nil,
    attempts: RecordingAttemptStore? = nil,
    failureStore: InMemoryEndpointUpdateApplyFailureStore? = nil,
    now: UInt64 = 0,
    clock: (@Sendable () -> UInt64)? = nil
) -> EndpointUpdateApplyComposition<
    RecordingApplyReader,
    RecordingApplyVerifier,
    RecordingApplyAssessor,
    InMemoryEndpointUpdateRollbackFloorStore,
    RecordingAttemptStore,
    InMemoryEndpointUpdateApplyFailureStore,
    RecordingApplySystem
> {
    EndpointUpdateApplyComposition(
        reader: reader ?? RecordingApplyReader(boundaries: system.boundaries),
        verifier: verifier ?? RecordingApplyVerifier(
            boundaries: system.boundaries,
            accepted: nil
        ),
        assessor: assessor ?? RecordingApplyAssessor(
            boundaries: system.boundaries,
            assessment: nil
        ),
        floorStore: InMemoryEndpointUpdateRollbackFloorStore(),
        attempts: attempts ?? RecordingAttemptStore(
            boundaries: system.boundaries,
            acceptance: .allowed(attempt: 1)
        ),
        failureStore: failureStore ?? InMemoryEndpointUpdateApplyFailureStore(),
        system: system,
        now: clock ?? { now }
    )
}

private final class SpawnTimeFailureObservation: @unchecked Sendable {
    private let lock = NSLock()
    private var observed: EndpointUpdateApplyFailureDrop?

    var value: EndpointUpdateApplyFailureDrop? { lock.withLock { observed } }

    func record(_ drop: EndpointUpdateApplyFailureDrop?) {
        lock.withLock { observed = drop }
    }
}

private final class ApplyBoundaryRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    private var copyStorage: [RecordedApplyCopy] = []
    private var attemptStorage: [RecordedApplyAttempt] = []
    private var invocationStorage: [EndpointUpdateInstallerInvocation] = []
    private var successStorage: [String] = []

    var events: [String] { lock.withLock { storage } }
    var copies: [RecordedApplyCopy] { lock.withLock { copyStorage } }
    var attempts: [RecordedApplyAttempt] { lock.withLock { attemptStorage } }
    var invocations: [EndpointUpdateInstallerInvocation] { lock.withLock { invocationStorage } }
    var successes: [String] { lock.withLock { successStorage } }

    func recordSuccess(manifestID: String) {
        lock.withLock { successStorage.append(manifestID) }
    }

    func record(_ event: String) {
        lock.withLock { storage.append(event) }
    }

    func recordCopy(data: Data, path: String) {
        lock.withLock {
            storage.append("copy")
            copyStorage.append(RecordedApplyCopy(data: data, path: path))
        }
    }

    func recordAttempt(manifestID: String, maximumAttempts: Int) {
        lock.withLock {
            storage.append("attempt")
            attemptStorage.append(RecordedApplyAttempt(
                manifestID: manifestID,
                maximumAttempts: maximumAttempts
            ))
        }
    }

    func recordInvocation(_ invocation: EndpointUpdateInstallerInvocation) {
        lock.withLock {
            storage.append("spawn")
            invocationStorage.append(invocation)
        }
    }
}

private final class ApplySequenceClock: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UInt64]

    init(_ values: [UInt64]) {
        self.values = values
    }

    func read() -> UInt64 {
        lock.withLock {
            guard !values.isEmpty else { return 0 }
            return values.removeFirst()
        }
    }
}

private struct RecordedApplyCopy: Equatable {
    let data: Data
    let path: String
}

private struct RecordedApplyAttempt: Equatable {
    let manifestID: String
    let maximumAttempts: Int
}

private final class RecordingApplyLock: EndpointUpdateApplyLockHandle, @unchecked Sendable {
    private let boundaries: ApplyBoundaryRecorder

    init(boundaries: ApplyBoundaryRecorder) {
        self.boundaries = boundaries
    }

    deinit {
        boundaries.record("unlock")
    }
}

private struct RecordingApplySystem: EndpointUpdateApplySystem {
    let userID: uid_t
    let boundaries: ApplyBoundaryRecorder
    var installedVersion = "1.0.0"
    /// What the bundle reads once an installer run has started, for a payload
    /// that is laid down before a failing postinstall.
    var installedVersionAfterSpawn: String?
    var spawnStatus: Int32 = 0
    /// Runs as the installer starts, before it reports a status.
    var onSpawn: (@Sendable () -> Void)?

    func effectiveUserID() -> uid_t { userID }

    func acquireExclusiveLock() throws -> any EndpointUpdateApplyLockHandle {
        boundaries.record("lock")
        return RecordingApplyLock(boundaries: boundaries)
    }

    func installedReleaseVersion() throws -> String {
        boundaries.record("version")
        if let installedVersionAfterSpawn, !boundaries.invocations.isEmpty {
            return installedVersionAfterSpawn
        }
        return installedVersion
    }

    func copyVerifiedPackage(_ data: Data, to path: String) throws -> EndpointUpdatePackageFile {
        boundaries.recordCopy(data: data, path: path)
        return EndpointUpdatePackageFile(url: URL(fileURLWithPath: path), size: UInt64(data.count))
    }

    func spawn(_ invocation: EndpointUpdateInstallerInvocation) throws -> Int32 {
        boundaries.recordInvocation(invocation)
        onSpawn?()
        return spawnStatus
    }
}

private struct RecordingApplyReader: EndpointUpdateStagedPackageReading {
    let boundaries: ApplyBoundaryRecorder
    var staged: EndpointUpdateStagedPackage? = nil

    func read() throws -> EndpointUpdateStagedPackage? {
        boundaries.record("read")
        return staged
    }
}

private struct RecordingApplyVerifier: EndpointUpdateSignatureVerifier {
    let boundaries: ApplyBoundaryRecorder
    let accepted: EndpointUpdateManifestV1?

    func verifyManifest(_ manifest: EndpointUpdateManifestV1) -> Bool {
        boundaries.record("verify")
        return accepted == manifest
    }

    func verifyRollbackDirective(_: RollbackDirectiveV1) -> Bool { false }
    func carriesProjectReleaseRoot(_: String) -> Bool { true }
    var trustLineage: EndpointUpdateTrustLineage { .testOnly }
}

private struct RecordingApplyAssessor: EndpointUpdatePackageAssessing {
    let boundaries: ApplyBoundaryRecorder
    let assessment: EndpointUpdatePackageAssessment?

    func assess(
        packageFile: EndpointUpdatePackageFile,
        manifest: EndpointUpdateManifestV1
    ) throws -> EndpointUpdatePackageAssessment {
        boundaries.record("assess")
        guard let assessment else { throw EndpointUpdateApplyError.rejected }
        return assessment
    }
}

private struct RecordingAttemptStore: EndpointUpdateApplyAttemptStoring {
    let boundaries: ApplyBoundaryRecorder
    let acceptance: EndpointUpdateApplyAttemptAcceptance
    var error: (any Error)? = nil
    var failedManifestIDs: Set<String> = []

    func consumeAttempt(
        manifestID: String,
        maximumAttempts: Int
    ) throws -> EndpointUpdateApplyAttemptAcceptance {
        boundaries.recordAttempt(
            manifestID: manifestID,
            maximumAttempts: maximumAttempts
        )
        if let error { throw error }
        return acceptance
    }

    func hasFailedAttempt(manifestID: String) throws -> Bool {
        failedManifestIDs.contains(manifestID)
    }

    func recordSuccess(manifestID: String) throws {
        boundaries.recordSuccess(manifestID: manifestID)
    }
}

private func applyFixture() throws -> ApplyFixture {
    var manifest = try JSONDecoder().decode(EndpointUpdateManifestV1.self, from: Data("""
    {
      "schemaId":"urn:brewmdm:protocol:endpoint-update-manifest:v1",
      "protocolVersion":1,
      "manifestId":"00000000-0000-4000-8000-000000000001",
      "projectTrustRootId":"brewmdm-project-release-v1",
      "packageIdentifier":"io.brewmdm.agent",
      "developerTeamIdentifier":"ABCDE12345",
      "releaseVersion":"2.0.0",
      "packageSizeBytes":4,
      "packageSha256":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
      "compatibility":{
        "minimumAgentVersion":"1.0.0",
        "maximumAgentVersion":"1.9.9",
        "minimumMacOSVersion":"26.0",
        "maximumMacOSVersion":"27.99"
      },
      "channel":"stable",
      "rolloutRing":"canary",
      "rollbackFloor":2,
      "issuedAt":100,
      "expiresAt":200,
      "signature":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
    }
    """.utf8))
    let packageData = Data([0x01, 0x02, 0x03, 0x04])
    manifest.packageSha256 = DeviceAuthenticationProtocolV1.encodeCanonicalBase64URL(
        Data(SHA256.hash(data: packageData))
    )
    return ApplyFixture(
        manifest: manifest,
        staged: EndpointUpdateStagedPackage(
            manifest: manifest,
            packageData: packageData
        )
    )
}

private struct ApplyFixture {
    let manifest: EndpointUpdateManifestV1
    let staged: EndpointUpdateStagedPackage
}

private enum ApplyFIFOReadBoundary: String, CaseIterable, Sendable {
    case daemonInfo
    case fixedPackage
    case attemptRecord
    case attemptTemporary

    var fileName: String {
        switch self {
        case .daemonInfo:
            "Info.plist"
        case .fixedPackage:
            "endpoint-update-apply-v1.pkg"
        case .attemptRecord:
            "endpoint-update-apply-attempts-v1.json"
        case .attemptTemporary:
            ".endpoint-update-apply-attempts-v1.json.tmp"
        }
    }
}

private enum ApplyFIFOOperationResult: Equatable, Sendable {
    case persistence
    case unexpectedFailure
    case success
    case timeout
}

private struct ApplyFIFORejection: Sendable {
    let completedPromptly: Bool
    let result: ApplyFIFOOperationResult
}

private actor ApplyFIFOOperationStart {
    private var hasStarted = false
    private var waiter: CheckedContinuation<Void, Never>?

    func signal() {
        hasStarted = true
        waiter?.resume()
        waiter = nil
    }

    func wait() async {
        guard !hasStarted else { return }
        await withCheckedContinuation { continuation in
            waiter = continuation
        }
    }
}

private func runFIFOOperation(
    path: String,
    operation: @escaping @Sendable () throws -> Void
) async -> ApplyFIFORejection {
    await withTaskGroup(of: ApplyFIFOOperationResult.self) { group in
        let started = ApplyFIFOOperationStart()
        group.addTask {
            await started.signal()
            do {
                try operation()
                return .success
            } catch EndpointUpdateApplyError.persistence {
                return .persistence
            } catch EndpointUpdateApplyAttemptStoreError.persistence {
                return .persistence
            } catch {
                return .unexpectedFailure
            }
        }
        group.addTask {
            await started.wait()
            try? await Task.sleep(for: .milliseconds(100))
            return .timeout
        }
        guard let first = await group.next() else {
            return ApplyFIFORejection(completedPromptly: false, result: .unexpectedFailure)
        }
        guard first == .timeout else {
            group.cancelAll()
            return ApplyFIFORejection(completedPromptly: true, result: first)
        }
        let writer = open(path, O_WRONLY | O_NONBLOCK | O_CLOEXEC)
        if writer >= 0 { _ = close(writer) }
        while let result = await group.next() {
            if result != .timeout {
                return ApplyFIFORejection(completedPromptly: false, result: result)
            }
        }
        return ApplyFIFORejection(completedPromptly: false, result: .unexpectedFailure)
    }
}

private func writeDaemonInfo(to path: String, values: [String: String]) throws {
    let data = try PropertyListSerialization.data(
        fromPropertyList: values,
        format: .xml,
        options: 0
    )
    try data.write(to: URL(fileURLWithPath: path), options: .atomic)
    guard chown(path, geteuid(), getegid()) == 0,
          chmod(path, S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH) == 0
    else {
        throw EndpointUpdateApplyError.persistence
    }
}

private final class ApplyTestDirectory {
    let path: String

    init() throws {
        let url = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        guard chown(url.path, geteuid(), getegid()) == 0,
              chmod(url.path, S_IRWXU) == 0
        else {
            throw EndpointUpdateApplyError.persistence
        }
        path = url.path
    }

    deinit {
        try? FileManager.default.removeItem(atPath: path)
    }
}
