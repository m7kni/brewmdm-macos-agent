import BrewMDMPolicy
import BrewMDMProtocol
import CryptoKit
import Darwin
import Foundation
import os
import Testing

@testable import BrewMDMMacOSProcess

@Suite("Greedy cask binary upgrade")
struct GreedyCaskBinaryUpgradeTests {
    @Test("binary-only cask upgrade succeeds when the installed binary changes on disk")
    func binaryOnlyCaskUpgradeSucceedsWhenInstalledBinaryChanges() async throws {
        let target = HomebrewPackageReferenceV1(kind: .cask, identity: "homebrew/cask/expose")
        let fixture = try BinaryCaskFixture(
            cask: "expose",
            version: "4.6.0",
            binaries: [.init(source: "expose", target: nil, contents: "expose-4.6.0")],
            includeZap: true
        )
        defer { fixture.remove() }

        let policy = try await makeOpenPolicyContext()
        let before = try makeAuthoritativeState(target: target, marker: 0x11, isOutdatedGreedy: true)
        let after = try makeAuthoritativeState(target: target, marker: 0x22, isOutdatedGreedy: false)
        let script = fixture.upgradeScript(
            newVersion: "4.7.0",
            binaryName: "expose",
            newContents: "expose-4.7.0"
        )
        let executor = LaunchBoundShellExecutor(command: script)
        let committer = BinaryUpgradeCommitter()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: StaticPolicyProvider(context: policy),
            predictor: StaticPlanPredictor(plan: HomebrewDependencyPlanV2(
                operation: .upgrade, target: target, references: [target]
            )),
            stateCollector: SequencedStateCollector(states: [before, before, before, before, after]),
            executor: executor,
            greedyCaskArtifactObserver: DarwinHomebrewGreedyCaskArtifactObserver(prefix: fixture.root),
            reportSink: NullReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
        )

        let result = try await coordinator.executeRemote(
            try makeRemoteUpgradeOperation(
                id: "10000000-0000-4000-8000-000000000891",
                target: target,
                policy: policy
            ),
            committer: committer
        )

        #expect(result.outcome == .executedContained)
        #expect(result.greedyCaskArtifactWitness.nativeDiagnostic.status == .changed)
        #expect(await executor.launchCount == 1)
        #expect(await committer.startCount == 1)
    }

    @Test("binary-only cask observer handles explicit target names, nested sources, and multiple binaries")
    func binaryOnlyCaskObserverHandlesExplicitTargetAndMultipleBinaries() throws {
        let target = HomebrewPackageReferenceV1(kind: .cask, identity: "homebrew/cask/toolsuite")
        let fixture = try BinaryCaskFixture(
            cask: "toolsuite",
            version: "1.0.0",
            binaries: [
                .init(source: "pkg/bin/tool-arm64", target: "tool", contents: "tool-v1"),
                .init(source: "pkg/bin/helper", target: nil, contents: "helper-v1"),
            ],
            includeZap: true
        )
        defer { fixture.remove() }
        let observer = DarwinHomebrewGreedyCaskArtifactObserver(prefix: fixture.root)

        guard case let .available(initial) = observer.observe(target: target) else {
            Issue.record("valid binary-only cask must produce available artifact evidence")
            return
        }
        guard case let .available(repeated) = observer.observe(target: target) else {
            Issue.record("repeated observation of unchanged binary-only cask must remain available")
            return
        }
        #expect(initial == repeated)

        try fixture.overwriteBinary(relativeSource: "pkg/bin/tool-arm64", contents: "tool-v2")
        guard case let .available(updated) = observer.observe(target: target) else {
            Issue.record("mutated binary-only cask must remain observable")
            return
        }
        #expect(updated != initial)
    }

    @Test("unchanged binary-only cask upgrade is not reported as succeeded")
    func unchangedBinaryOnlyCaskUpgradeIsNotReportedAsSucceeded() async throws {
        let target = HomebrewPackageReferenceV1(kind: .cask, identity: "homebrew/cask/expose")
        let fixture = try BinaryCaskFixture(
            cask: "expose",
            version: "4.6.0",
            binaries: [.init(source: "expose", target: nil, contents: "expose-4.6.0")],
            includeZap: true
        )
        defer { fixture.remove() }

        let policy = try await makeOpenPolicyContext()
        let state = try makeAuthoritativeState(target: target, marker: 0x31, isOutdatedGreedy: true)
        let executor = LaunchBoundShellExecutor(command: "exit 0")
        let committer = BinaryUpgradeCommitter()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: StaticPolicyProvider(context: policy),
            predictor: StaticPlanPredictor(plan: HomebrewDependencyPlanV2(
                operation: .upgrade, target: target, references: [target]
            )),
            stateCollector: SequencedStateCollector(states: [state, state, state, state, state]),
            executor: executor,
            greedyCaskArtifactObserver: DarwinHomebrewGreedyCaskArtifactObserver(prefix: fixture.root),
            reportSink: NullReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
        )

        let result = try await coordinator.executeRemote(
            try makeRemoteUpgradeOperation(
                id: "10000000-0000-4000-8000-000000000892",
                target: target,
                policy: policy
            ),
            committer: committer
        )

        #expect(result.outcome == .executionFailedContained)
        #expect(result.greedyCaskArtifactWitness.nativeDiagnostic.status == .unchanged)
        #expect(await executor.launchCount == 1)
    }

    @Test("unchanged app cask upgrade is not reported as succeeded")
    func unchangedAppCaskUpgradeIsNotReportedAsSucceeded() async throws {
        let target = HomebrewPackageReferenceV1(kind: .cask, identity: "homebrew/cask/exampleapp")
        let fixture = try AppBundleCaskFixture(cask: "exampleapp", version: "latest")
        defer { fixture.remove() }

        let policy = try await makeOpenPolicyContext()
        let state = try makeAuthoritativeState(target: target, marker: 0x41, isOutdatedGreedy: true)
        let executor = LaunchBoundShellExecutor(command: "exit 0")
        let committer = BinaryUpgradeCommitter()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: StaticPolicyProvider(context: policy),
            predictor: StaticPlanPredictor(plan: HomebrewDependencyPlanV2(
                operation: .upgrade, target: target, references: [target]
            )),
            stateCollector: SequencedStateCollector(states: [state, state, state, state, state]),
            executor: executor,
            greedyCaskArtifactObserver: DarwinHomebrewGreedyCaskArtifactObserver(prefix: fixture.root),
            reportSink: NullReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
        )

        let result = try await coordinator.executeRemote(
            try makeRemoteUpgradeOperation(
                id: "10000000-0000-4000-8000-000000000893",
                target: target,
                policy: policy
            ),
            committer: committer
        )

        #expect(result.outcome == .executionFailedContained)
        #expect(result.greedyCaskArtifactWitness.nativeDiagnostic.status == .unchanged)
        #expect(await executor.launchCount == 1)
    }

    @Test(
        "app the account cannot replace is refused before launching the upgrade",
        arguments: [
            (HomebrewCaskUpgradePolicyV1.skipSelfUpdating, AppBundleCaskFixture.Target.defaultName),
            (.includeSelfUpdating, .defaultName),
            (.skipSelfUpdating, .explicitName),
            (.skipSelfUpdating, .explicitPath),
        ]
    )
    func unreplaceableAppIsRefusedBeforeLaunchingUpgrade(
        caskUpgradePolicy: HomebrewCaskUpgradePolicyV1,
        appTarget: AppBundleCaskFixture.Target
    ) async throws {
        let fixture = try AppBundleCaskFixture(cask: "exampleapp", version: "1.0.0", target: appTarget)
        defer { fixture.remove() }
        try fixture.setBundleMode(0o555)

        let run = try await runAppUpgrade(prefix: fixture.root, caskUpgradePolicy: caskUpgradePolicy)

        #expect(run.launchCount == 0)
        #expect(run.startCount == 0)
        #expect(run.outcome == .predictionUnavailableOrAmbiguous)
        #expect(try fixture.executableContents() == Data("before".utf8))
    }

    @Test(
        "upgrade still launches when nothing shows that the app cannot be replaced",
        arguments: AppBundleCaskFixture.PermittedState.allCases
    )
    func upgradeStillLaunchesWithoutProofThatAppCannotBeReplaced(
        state: AppBundleCaskFixture.PermittedState
    ) async throws {
        let fixture = try AppBundleCaskFixture(cask: "exampleapp", version: "1.0.0")
        defer { fixture.remove() }
        try fixture.apply(state)

        let run = try await runAppUpgrade(prefix: fixture.root, caskUpgradePolicy: .skipSelfUpdating)

        #expect(run.launchCount == 1)
        #expect(run.startCount == 1)
    }

    private struct AppUpgradeRun {
        let outcome: HomebrewContainmentOutcomeV1
        let launchCount: Int
        let startCount: Int
    }

    private func runAppUpgrade(
        prefix: URL, caskUpgradePolicy: HomebrewCaskUpgradePolicyV1
    ) async throws -> AppUpgradeRun {
        let target = HomebrewPackageReferenceV1(kind: .cask, identity: "homebrew/cask/exampleapp")
        let policy = try await makeOpenPolicyContext()
        let state = try makeAuthoritativeState(
            target: target, marker: 0x61,
            isOutdated: caskUpgradePolicy == .skipSelfUpdating, isOutdatedGreedy: true
        )
        let executor = LaunchBoundShellExecutor(command: "exit 0")
        let committer = BinaryUpgradeCommitter()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: StaticPolicyProvider(context: policy),
            predictor: StaticPlanPredictor(plan: HomebrewDependencyPlanV2(
                operation: .upgrade, target: target, references: [target]
            )),
            stateCollector: SequencedStateCollector(states: [state]),
            executor: executor,
            greedyCaskArtifactObserver: DarwinHomebrewGreedyCaskArtifactObserver(prefix: prefix),
            reportSink: NullReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
        )
        let result = try await coordinator.executeRemote(
            try makeRemoteUpgradeOperation(
                id: "10000000-0000-4000-8000-000000000895",
                target: target,
                policy: policy,
                caskUpgradePolicy: caskUpgradePolicy
            ),
            committer: committer
        )
        return AppUpgradeRun(
            outcome: result.outcome,
            launchCount: await executor.launchCount,
            startCount: await committer.startCount
        )
    }

    @Test(
        "unsupported cask shape refuses before launching the upgrade",
        arguments: [
            ("pkg-cask", #"[{"pkg":["Example.pkg"]}]"#),
            ("prefpane-cask", #"[{"prefpane":["Example.prefPane"]}]"#),
            ("mixed-cask", #"[{"app":["Example.app"]},{"binary":["example"]}]"#),
        ]
    )
    func unsupportedCaskShapeRefusesBeforeLaunchingUpgrade(
        cask: String,
        artifactsJSON: String
    ) async throws {
        let target = HomebrewPackageReferenceV1(kind: .cask, identity: "homebrew/cask/\(cask)")
        let fixture = try UnsupportedCaskFixture(cask: cask, version: "1.0.0", artifactsJSON: artifactsJSON)
        defer { fixture.remove() }
        let marker = fixture.root.appendingPathComponent("should-not-run")

        let policy = try await makeOpenPolicyContext()
        let state = try makeAuthoritativeState(target: target, marker: 0x51, isOutdatedGreedy: true)
        let executor = LaunchBoundShellExecutor(command: "/usr/bin/touch '\(marker.path)'")
        let committer = BinaryUpgradeCommitter()
        let coordinator = HomebrewContainmentCoordinator(
            policyProvider: StaticPolicyProvider(context: policy),
            predictor: StaticPlanPredictor(plan: HomebrewDependencyPlanV2(
                operation: .upgrade, target: target, references: [target]
            )),
            stateCollector: SequencedStateCollector(states: [state, state, state, state, state]),
            executor: executor,
            greedyCaskArtifactObserver: DarwinHomebrewGreedyCaskArtifactObserver(prefix: fixture.root),
            reportSink: NullReportSink(),
            mirrorAdmission: NoHomebrewMirrorAdmission()
        )

        let result = try await coordinator.executeRemote(
            try makeRemoteUpgradeOperation(
                id: "10000000-0000-4000-8000-000000000894",
                target: target,
                policy: policy
            ),
            committer: committer
        )

        #expect(result.outcome == .predictionUnavailableOrAmbiguous)
        #expect(result.greedyCaskArtifactWitness.nativeDiagnostic.status == .unavailable)
        #expect(await committer.startCount == 0)
        #expect(await executor.launchCount == 0)
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @Test("fixed spawner refuses to spawn when launch-bound pre-observation is unavailable")
    func spawnerRefusesLaunchWhenPreObservationIsUnavailable() async throws {
        let target = HomebrewPackageReferenceV1(kind: .cask, identity: "homebrew/cask/expose")
        let directory = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appendingPathComponent("brewmdm-spawn-refuse-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let marker = directory.appendingPathComponent("spawned")

        let executor = POSIXHomebrewProcessExecutor(
            spawner: FixedHomebrewProcessSpawner(executablePath: "/bin/sh")
        )
        let request = HomebrewGreedyCaskArtifactLaunchObservationRequest(
            target: target,
            observer: UnavailableObserver()
        )

        let result = await executor.executeCapturing(
            specification: HomebrewProcessSpecification(
                testArguments: ["-c", "/usr/bin/touch '\(marker.path)'"]
            ),
            environment: [:],
            redactionValues: [],
            launchObservation: request
        )

        #expect(!result.capture.succeeded)
        #expect(result.greedyCaskArtifactWitness == .unavailable)
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @Test("binary cask observer rejects escaping links and unsafe receipts")
    func binaryCaskObserverRejectsUnsafeLinksAndReceipts() throws {
        let target = HomebrewPackageReferenceV1(kind: .cask, identity: "homebrew/cask/expose")

        let outside = try BinaryCaskFixture(
            cask: "expose", version: "4.6.0",
            binaries: [.init(source: "expose", target: nil, contents: "v1")]
        )
        defer { outside.remove() }
        let externalFile = outside.root.appendingPathComponent("outside-bin")
        try Data("evil".utf8).write(to: externalFile, options: .atomic)
        try outside.retargetBinLink(named: "expose", to: externalFile.path)
        #expect(DarwinHomebrewGreedyCaskArtifactObserver(prefix: outside.root).observe(target: target) == .unavailable)

        let relativeLink = try BinaryCaskFixture(
            cask: "expose", version: "4.6.0",
            binaries: [.init(source: "expose", target: nil, contents: "v1")]
        )
        defer { relativeLink.remove() }
        try relativeLink.retargetBinLink(named: "expose", to: "../Caskroom/expose/4.6.0/expose")
        #expect(DarwinHomebrewGreedyCaskArtifactObserver(prefix: relativeLink.root).observe(target: target) == .unavailable)

        let nonCanonical = try BinaryCaskFixture(
            cask: "expose", version: "4.6.0",
            binaries: [.init(source: "expose", target: nil, contents: "v1")]
        )
        defer { nonCanonical.remove() }
        try nonCanonical.retargetBinLink(
            named: "expose",
            to: nonCanonical.root.appendingPathComponent("Caskroom/./expose/4.6.0/expose").path
        )
        #expect(DarwinHomebrewGreedyCaskArtifactObserver(prefix: nonCanonical.root).observe(target: target) == .unavailable)

        let regularAtBin = try BinaryCaskFixture(
            cask: "expose", version: "4.6.0",
            binaries: [.init(source: "expose", target: nil, contents: "v1")]
        )
        defer { regularAtBin.remove() }
        try regularAtBin.replaceBinLinkWithRegularFile(named: "expose")
        #expect(DarwinHomebrewGreedyCaskArtifactObserver(prefix: regularAtBin.root).observe(target: target) == .unavailable)

        let symlinkedSource = try BinaryCaskFixture(
            cask: "expose", version: "4.6.0",
            binaries: [.init(source: "expose", target: nil, contents: "v1")]
        )
        defer { symlinkedSource.remove() }
        try symlinkedSource.replaceStagedBinaryWithSymlink(relativeSource: "expose")
        #expect(DarwinHomebrewGreedyCaskArtifactObserver(prefix: symlinkedSource.root).observe(target: target) == .unavailable)

        let badReceipts = [
            #"{"source":{"tap":"homebrew/cask","version":"4.6.0"},"uninstall_artifacts":[{"binary":["../escape"]}]}"#,
            #"{"source":{"tap":"homebrew/cask","version":"4.6.0"},"uninstall_artifacts":[{"binary":["/usr/bin/true"]}]}"#,
            #"{"source":{"tap":"homebrew/cask","version":"4.6.0"},"uninstall_artifacts":[{"binary":["expose",{"target":"../escape"}]}]}"#,
            #"{"source":{"tap":"homebrew/cask","version":"4.6.0"},"uninstall_artifacts":[{"binary":["expose"]},{"binary":["other",{"target":"expose"}]}]}"#,
            #"{"source":{"tap":"homebrew/cask","version":"4.6.0"},"#
                + #""uninstall_artifacts":[{"binary":["expose"]},{"command_wrapper":"#
                + #"["expose",{"executable":"/Applications/Example.app/Contents/MacOS/expose"}]}]}"#,
        ]
        for receipt in badReceipts {
            let bad = try BinaryCaskFixture(
                cask: "expose", version: "4.6.0",
                binaries: [.init(source: "expose", target: nil, contents: "v1")]
            )
            defer { bad.remove() }
            try bad.writeRawReceipt(receipt)
            #expect(DarwinHomebrewGreedyCaskArtifactObserver(prefix: bad.root).observe(target: target) == .unavailable)
        }
    }

    @Test("binary cask observer rejects late in-place mutations and directory swaps")
    func binaryCaskObserverRejectsLateMutationsAndDirectorySwaps() throws {
        let target = HomebrewPackageReferenceV1(kind: .cask, identity: "homebrew/cask/expose")

        let lateMutation = try BinaryCaskFixture(
            cask: "expose", version: "4.6.0",
            binaries: [.init(source: "expose", target: nil, contents: "before")]
        )
        defer { lateMutation.remove() }
        let mutationHit = OSAllocatedUnfairLock(initialState: false)
        let lateObserver = DarwinHomebrewGreedyCaskArtifactObserver(
            prefix: lateMutation.root,
            beforeFinalStabilityCheck: {
                mutationHit.withLock { $0 = true }
                try? lateMutation.overwriteBinaryInPlace(relativeSource: "expose", contents: "afterx")
            }
        )
        #expect(lateObserver.observe(target: target) == .unavailable)
        #expect(mutationHit.withLock { $0 })

        let lateBinSwap = try BinaryCaskFixture(
            cask: "expose", version: "4.6.0",
            binaries: [.init(source: "expose", target: nil, contents: "before")]
        )
        defer { lateBinSwap.remove() }
        let swapHit = OSAllocatedUnfairLock(initialState: false)
        let swapObserver = DarwinHomebrewGreedyCaskArtifactObserver(
            prefix: lateBinSwap.root,
            beforeFinalStabilityCheck: {
                swapHit.withLock { $0 = true }
                try? lateBinSwap.replaceBinDirectory()
            }
        )
        #expect(swapObserver.observe(target: target) == .unavailable)
        #expect(swapHit.withLock { $0 })
    }
}

private struct BinarySpec: Sendable {
    let source: String
    let target: String?
    let contents: String
}

private struct BinaryCaskFixture: Sendable {
    let root: URL
    let cask: String
    let version: String

    init(cask: String, version: String, binaries: [BinarySpec], includeZap: Bool = false) throws {
        self.cask = cask
        self.version = version
        root = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appendingPathComponent("brewmdm-greedy-bin-K-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        let caskDirectory = root.appendingPathComponent("Caskroom/\(cask)", isDirectory: true)
        let metadata = caskDirectory.appendingPathComponent(".metadata", isDirectory: true)
        let versionDirectory = caskDirectory.appendingPathComponent(version, isDirectory: true)
        let binDirectory = root.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: versionDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: binDirectory, withIntermediateDirectories: true)

        var artifacts: [[String: Any]] = []
        for spec in binaries {
            let sourceFile = versionDirectory.appendingPathComponent(spec.source)
            try FileManager.default.createDirectory(
                at: sourceFile.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try Data(spec.contents.utf8).write(to: sourceFile, options: .atomic)
            let linkName = spec.target ?? sourceFile.lastPathComponent
            let linkURL = binDirectory.appendingPathComponent(linkName)
            guard symlink(sourceFile.path, linkURL.path) == 0 else {
                throw BinaryUpgradeTestError.fixtureSetupFailed
            }
            if let explicitTarget = spec.target {
                artifacts.append(["binary": [spec.source, ["target": explicitTarget]]])
            } else {
                artifacts.append(["binary": [spec.source]])
            }
        }
        if includeZap {
            artifacts.append(["zap": [["trash": "~/.\(cask)"]]])
        }
        let receiptObject: [String: Any] = [
            "source": ["tap": "homebrew/cask", "version": version],
            "uninstall_artifacts": artifacts,
        ]
        let receiptData = try JSONSerialization.data(withJSONObject: receiptObject)
        try receiptData.write(to: metadata.appendingPathComponent("INSTALL_RECEIPT.json"), options: .atomic)
        try Data(#"{"explicit":{}}"#.utf8).write(
            to: metadata.appendingPathComponent("config.json"), options: .atomic
        )
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
        let displaced = root.appendingPathComponent("bin-displaced")
        try? FileManager.default.removeItem(at: displaced)
    }

    func upgradeScript(newVersion: String, binaryName: String, newContents: String) -> String {
        let oldDir = root.appendingPathComponent("Caskroom/\(cask)/\(version)").path
        let newDir = root.appendingPathComponent("Caskroom/\(cask)/\(newVersion)").path
        let newBinary = root.appendingPathComponent("Caskroom/\(cask)/\(newVersion)/\(binaryName)").path
        let binLink = root.appendingPathComponent("bin/\(binaryName)").path
        let receipt = root.appendingPathComponent("Caskroom/\(cask)/.metadata/INSTALL_RECEIPT.json").path
        let receiptTmp = receipt + ".tmp"
        let json = #"{"source":{"tap":"homebrew/cask","version":""# + newVersion
            + #""},"uninstall_artifacts":[{"binary":[""# + binaryName
            + #""]},{"zap":[{"trash":"~/."# + cask + #""}]}]}"#
        return """
        set -eu
        /bin/mkdir -p '\(newDir)'
        /usr/bin/printf '%s' '\(newContents)' > '\(newBinary)'
        /bin/ln -n -f -s '\(newBinary)' '\(binLink)'
        /bin/rm -rf '\(oldDir)'
        /usr/bin/printf '%s' '\(json)' > '\(receiptTmp)'
        /bin/mv '\(receiptTmp)' '\(receipt)'
        """
    }

    func overwriteBinary(relativeSource: String, contents: String) throws {
        let file = root.appendingPathComponent("Caskroom/\(cask)/\(version)/\(relativeSource)")
        try Data(contents.utf8).write(to: file, options: .atomic)
    }

    func overwriteBinaryInPlace(relativeSource: String, contents: String) throws {
        let file = root.appendingPathComponent("Caskroom/\(cask)/\(version)/\(relativeSource)")
        let descriptor = open(file.path, O_WRONLY)
        guard descriptor >= 0 else { throw BinaryUpgradeTestError.fixtureSetupFailed }
        defer { _ = close(descriptor) }
        let bytes = Array(contents.utf8)
        let written = bytes.withUnsafeBytes { pwrite(descriptor, $0.baseAddress, $0.count, 0) }
        guard written == bytes.count else { throw BinaryUpgradeTestError.fixtureSetupFailed }
    }

    func retargetBinLink(named name: String, to destination: String) throws {
        let link = root.appendingPathComponent("bin/\(name)")
        try FileManager.default.removeItem(at: link)
        guard symlink(destination, link.path) == 0 else { throw BinaryUpgradeTestError.fixtureSetupFailed }
    }

    func replaceBinLinkWithRegularFile(named name: String) throws {
        let link = root.appendingPathComponent("bin/\(name)")
        try FileManager.default.removeItem(at: link)
        try Data("not-a-link".utf8).write(to: link, options: .atomic)
    }

    func replaceStagedBinaryWithSymlink(relativeSource: String) throws {
        let file = root.appendingPathComponent("Caskroom/\(cask)/\(version)/\(relativeSource)")
        let external = root.appendingPathComponent("real-target")
        try Data("v1".utf8).write(to: external, options: .atomic)
        try FileManager.default.removeItem(at: file)
        guard symlink(external.path, file.path) == 0 else { throw BinaryUpgradeTestError.fixtureSetupFailed }
    }

    func writeRawReceipt(_ json: String) throws {
        try Data(json.utf8).write(
            to: root.appendingPathComponent("Caskroom/\(cask)/.metadata/INSTALL_RECEIPT.json"),
            options: .atomic
        )
    }

    func replaceBinDirectory() throws {
        let binDirectory = root.appendingPathComponent("bin", isDirectory: true)
        let displaced = root.appendingPathComponent("bin-displaced", isDirectory: true)
        try FileManager.default.moveItem(at: binDirectory, to: displaced)
        try FileManager.default.createDirectory(at: binDirectory, withIntermediateDirectories: false)
    }
}

struct AppBundleCaskFixture: Sendable {
    enum Target: Sendable {
        case defaultName, explicitName, explicitPath
    }

    enum PermittedState: CaseIterable, Sendable {
        case replaceable, missingApp, missingReceipt, malformedReceipt, malformedConfig
    }

    let root: URL
    private let metadata: URL
    private var bundle: URL { root.appendingPathComponent("Applications/Example.app", isDirectory: true) }

    init(cask: String, version: String, target: Target = .defaultName) throws {
        root = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appendingPathComponent("brewmdm-greedy-app-K-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        let caskDirectory = root.appendingPathComponent("Caskroom/\(cask)", isDirectory: true)
        metadata = caskDirectory.appendingPathComponent(".metadata", isDirectory: true)
        let appBundle = root.appendingPathComponent("Applications/Example.app", isDirectory: true)
        let executable = appBundle.appendingPathComponent("Contents/MacOS/example")
        try FileManager.default.createDirectory(
            at: appBundle.appendingPathComponent("Contents/MacOS", isDirectory: true),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: true)
        try Data("before".utf8).write(to: executable, options: .atomic)
        let app = switch target {
        case .defaultName: #"["Example.app"]"#
        case .explicitName: #"["Source.app",{"target":"Example.app"}]"#
        case .explicitPath: #"["Source.app",{"target":"\#(appBundle.path)"}]"#
        }
        try Data("""
        {"source":{"tap":"homebrew/cask","version":"\(version)"},
        "uninstall_artifacts":[{"app":\(app)},{"zap":[{"trash":"~/Library/Example"}]}]}
        """.utf8).write(to: metadata.appendingPathComponent("INSTALL_RECEIPT.json"), options: .atomic)
        try Data("""
        {"explicit":{"appdir":"\(root.appendingPathComponent("Applications").path)"}}
        """.utf8).write(to: metadata.appendingPathComponent("config.json"), options: .atomic)
        let versionDirectory = caskDirectory.appendingPathComponent(version, isDirectory: true)
        try FileManager.default.createDirectory(at: versionDirectory, withIntermediateDirectories: true)
        guard symlink(appBundle.path, versionDirectory.appendingPathComponent("Example.app").path) == 0 else {
            throw BinaryUpgradeTestError.fixtureSetupFailed
        }
    }

    func setBundleMode(_ mode: Int) throws {
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: bundle.path)
    }

    func executableContents() throws -> Data {
        try Data(contentsOf: bundle.appendingPathComponent("Contents/MacOS/example"))
    }

    /// Everything except `replaceable` keeps the bundle read-only where it exists, so that only the
    /// missing or unreadable input explains why the upgrade goes ahead.
    func apply(_ state: PermittedState) throws {
        let receipt = metadata.appendingPathComponent("INSTALL_RECEIPT.json")
        switch state {
        case .replaceable:
            return
        case .missingApp:
            try FileManager.default.removeItem(at: bundle)
            return
        case .missingReceipt:
            try FileManager.default.removeItem(at: receipt)
        case .malformedReceipt:
            try Data("{".utf8).write(to: receipt, options: .atomic)
        case .malformedConfig:
            try Data("{".utf8).write(to: metadata.appendingPathComponent("config.json"), options: .atomic)
        }
        try setBundleMode(0o555)
    }

    func remove() {
        try? setBundleMode(0o755)
        try? FileManager.default.removeItem(at: root)
    }
}

private struct UnsupportedCaskFixture: Sendable {
    let root: URL

    init(cask: String, version: String, artifactsJSON: String) throws {
        root = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appendingPathComponent("brewmdm-greedy-unsupported-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        let metadata = root.appendingPathComponent("Caskroom/\(cask)/.metadata", isDirectory: true)
        let versionDirectory = root.appendingPathComponent("Caskroom/\(cask)/\(version)", isDirectory: true)
        try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: versionDirectory, withIntermediateDirectories: true)
        try Data("""
        {"source":{"tap":"homebrew/cask","version":"\(version)"},"uninstall_artifacts":\(artifactsJSON)}
        """.utf8).write(to: metadata.appendingPathComponent("INSTALL_RECEIPT.json"), options: .atomic)
        try Data(#"{"explicit":{}}"#.utf8).write(
            to: metadata.appendingPathComponent("config.json"), options: .atomic
        )
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}

private enum BinaryUpgradeTestError: Error {
    case fixtureSetupFailed
    case invalidTestUUID
}

private struct UnavailableObserver: HomebrewGreedyCaskArtifactObserving {
    func observe(target _: HomebrewPackageReferenceV1) -> HomebrewGreedyCaskArtifactObservation {
        .unavailable
    }
}

private actor LaunchBoundShellExecutor: HomebrewLaunchBoundFixedOperationCapturing {
    private let command: String
    private(set) var launchCount = 0

    init(command: String) {
        self.command = command
    }

    func execute(operation _: HomebrewPolicyOperationV1, target _: HomebrewPackageReferenceV1) {}

    func execute(
        operation _: HomebrewPolicyOperationV1,
        target _: HomebrewPackageReferenceV1,
        caskUpgradePolicy _: HomebrewCaskUpgradePolicyV1?
    ) {}

    func executeCapturing(
        operation _: HomebrewPolicyOperationV1,
        target _: HomebrewPackageReferenceV1
    ) -> HomebrewOperationOutputCapture {
        HomebrewOperationOutputCapture(
            summary: OperationOutputSummaryV1(
                stdoutCategories: [], stderrCategories: [], termination: "exited-zero"
            ),
            truncated: false,
            succeeded: true
        )
    }

    func executeCapturing(
        operation _: HomebrewPolicyOperationV1,
        target _: HomebrewPackageReferenceV1,
        caskUpgradePolicy _: HomebrewCaskUpgradePolicyV1?,
        secretContext _: HomebrewEndpointSecretContext,
        launchObservation: HomebrewGreedyCaskArtifactLaunchObservationRequest?
    ) async -> HomebrewFixedOperationCaptureResult {
        launchCount += 1
        let processExecutor = POSIXHomebrewProcessExecutor(
            spawner: FixedHomebrewProcessSpawner(executablePath: "/bin/sh")
        )
        guard let launchObservation else {
            return .init(
                capture: HomebrewOperationOutputCapture(
                    summary: OperationOutputSummaryV1(
                        stdoutCategories: [], stderrCategories: [], termination: "exited-zero"
                    ),
                    truncated: false,
                    succeeded: true
                ),
                greedyCaskArtifactWitness: .notRequired
            )
        }
        return await processExecutor.executeCapturing(
            specification: HomebrewProcessSpecification(testArguments: ["-c", command]),
            environment: [:],
            redactionValues: [],
            launchObservation: launchObservation
        )
    }
}

private struct StaticPolicyProvider: HomebrewPolicyEnforcementContextProviding {
    let context: PolicyEnforcementContext

    func enforcementContext() -> PolicyEnforcementContext { context }
}

private struct StaticPlanPredictor: HomebrewDependencyPlanPredicting {
    let plan: HomebrewDependencyPlanV2

    func predict(
        operation _: HomebrewPolicyOperationV1,
        target _: HomebrewPackageReferenceV1
    ) -> HomebrewDependencyPlanV2 { plan }
}

private actor SequencedStateCollector: HomebrewAuthoritativeStateCollecting {
    private var states: [HomebrewAuthoritativePackageState]

    init(states: [HomebrewAuthoritativePackageState]) {
        self.states = states
    }

    func collect() throws -> HomebrewAuthoritativePackageState {
        guard !states.isEmpty else { throw BinaryUpgradeTestError.fixtureSetupFailed }
        return states.count == 1 ? states[0] : states.removeFirst()
    }
}

private struct NullReportSink: HomebrewContainmentReportSinking {
    func submit(_: HomebrewContainmentReportV1) {}
}

private actor BinaryUpgradeCommitter: HomebrewContainmentRemoteExecutionCommitting {
    private let attemptID = UUID(uuidString: "40000000-0000-4000-8000-000000000891") ?? UUID()
    private let offerDigest = Data(repeating: 0x55, count: Int(HomebrewContainmentReportV1Limits.digestBytes))
    private(set) var startCount = 0

    func acceptStart(_: HomebrewContainmentRemoteStartContext) { startCount += 1 }
    func beginOutputCapture() {}
    func persistOutputCapture(_: HomebrewOperationOutputCapture) {}
    func deliverPendingResult() {}
    func persistPrelaunchFailure(_: HomebrewContainmentRemotePrelaunchFailureContext) {}
    func persistTerminalDecision(_: HomebrewContainmentRemoteTerminalDecision) {}
    func persistReportDelivery(report _: HomebrewContainmentReportV1, canonicalDigest _: Data) {}

    func journalAuthority(for operationID: UUID) -> HomebrewContainmentRemoteJournalAuthority {
        HomebrewContainmentRemoteJournalAuthority(
            operationID: operationID,
            deliveryAttemptID: attemptID,
            canonicalOfferDigest: offerDigest,
            phase: .startAccepted
        )
    }

    func recoverPendingReport(
        executionID _: UUID,
        report _: HomebrewContainmentReportV1,
        canonicalDigest _: Data
    ) -> HomebrewContainmentRemotePendingReportRecovery {
        .remoteDecisionDurablyCommittedOrReplayed
    }
}

private actor BinaryUpgradePolicyStore: PolicyTrustStore {
    private var record: PolicyTrustStoreRecord

    init(record: PolicyTrustStoreRecord) {
        self.record = record
    }

    func transaction<Result: Sendable>(
        _ body: @Sendable (PolicyTrustStoreRecord) throws -> PolicyTrustStoreMutation<Result>
    ) async throws -> Result {
        switch try body(record) {
        case .noChange(let result):
            return result
        case .replace(let state, let result):
            record = .valid(state)
            return result
        }
    }
}

private func makeAuthoritativeState(
    target: HomebrewPackageReferenceV1,
    marker: UInt8,
    isOutdated: Bool = false,
    isOutdatedGreedy: Bool
) throws -> HomebrewAuthoritativePackageState {
    try HomebrewAuthoritativePackageState(entries: [
        HomebrewAuthoritativePackageState.Entry(
            reference: target,
            contentDigest: Data(repeating: marker, count: Int(HomebrewContainmentReportV1Limits.digestBytes)),
            isOutdated: isOutdated,
            isOutdatedGreedy: isOutdatedGreedy
        ),
    ])
}

private func makeRemoteUpgradeOperation(
    id: String,
    target: HomebrewPackageReferenceV1,
    policy: PolicyEnforcementContext,
    caskUpgradePolicy: HomebrewCaskUpgradePolicyV1 = .includeSelfUpdating
) throws -> HomebrewContainmentRemoteOperation {
    guard let operationID = UUID(uuidString: id),
          let attemptID = UUID(uuidString: "40000000-0000-4000-8000-000000000891")
    else {
        throw BinaryUpgradeTestError.invalidTestUUID
    }
    return HomebrewContainmentRemoteOperation(
        operationID: operationID,
        deliveryAttemptID: attemptID,
        canonicalOfferDigest: Data(repeating: 0x55, count: Int(HomebrewContainmentReportV1Limits.digestBytes)),
        operation: .upgrade,
        target: target,
        caskUpgradePolicy: caskUpgradePolicy,
        targetBinding: HomebrewContainmentRemoteTargetBinding(
            endpointID: "20000000-0000-4000-8000-000000000001",
            deviceKeyID: "30000000-0000-4000-8000-000000000001",
            deviceKeyFingerprint: "fingerprint",
            authorityVersion: 1
        ),
        policyIdentity: HomebrewContainmentRemotePolicyIdentity(policy)
    )
}

private func makeOpenPolicyContext() async throws -> PolicyEnforcementContext {
    let openRules = EffectivePolicyRulesV2(admission: .open, allowed: [], required: [], prohibited: [])
    let payload = EffectivePolicyPayloadV2(
        formulae: openRules,
        casks: openRules,
        forbiddenLicences: nil,
        allowedTaps: nil
    )
    let payloadBytes = try EffectivePolicyProtocolV2.canonicalPayloadBytes(payload)
    let privateKey = P256.Signing.PrivateKey()
    let publicKey = EffectivePolicyProtocolV2.encodeCanonicalBase64URL(privateKey.publicKey.x963Representation)
    let fingerprint = try EffectivePolicyProtocolV2.keyFingerprint(publicKey)
    let pinnedTrust = PolicyPinnedTrustV2(
        instanceId: "20000000-0000-4000-8000-000000000002",
        deviceId: "30000000-0000-4000-8000-000000000003",
        policyKeyEpoch: 7,
        policyRootPublicKey: publicKey,
        policyRootFingerprint: fingerprint
    )
    let placeholderSignature = try DeviceAuthenticationProtocolV1.normalizeP1363Signature(
        EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
            try privateKey.signature(for: Data()).rawRepresentation
        )
    )
    var envelope = EffectivePolicyEnvelopeV2(
        instanceId: pinnedTrust.instanceId,
        deviceId: pinnedTrust.deviceId,
        baselineRevision: 11,
        effectiveRevision: 13,
        signingKeyEpoch: pinnedTrust.policyKeyEpoch,
        issuedAt: 1_800_000_000,
        payload: payload,
        canonicalPayloadSha256: EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
            Data(SHA256.hash(data: payloadBytes))
        ),
        canonicalPayloadLength: UInt64(payloadBytes.count),
        signatures: [
            EffectivePolicySignatureV2(epoch: pinnedTrust.policyKeyEpoch, signature: placeholderSignature),
        ]
    )
    envelope.signatures[0].signature = try DeviceAuthenticationProtocolV1.normalizeP1363Signature(
        EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
            try privateKey.signature(
                for: EffectivePolicyProtocolV2.buildSignedBytes(envelope)
            ).rawRepresentation
        )
    )
    let state = try VerifiedPolicyStateCodec.makeLastKnownGood(pinnedTrust: pinnedTrust, envelope: envelope)
    return try await PolicyTrustManager(
        store: BinaryUpgradePolicyStore(record: .valid(state))
    ).enforcementContext(authority: PolicyBootstrapAuthority(
        instanceId: pinnedTrust.instanceId,
        deviceId: pinnedTrust.deviceId,
        activeDeviceKeyFingerprint: EffectivePolicyProtocolV2.encodeCanonicalBase64URL(
            Data(repeating: 0x44, count: EffectivePolicyV2Generated.payloadDigestBytes)
        ),
        deviceAuthorityVersion: 1,
        canonicalOrigin: "https://control.brewmdm.example",
        expectedPolicyKeyEpoch: pinnedTrust.policyKeyEpoch
    ))
}
