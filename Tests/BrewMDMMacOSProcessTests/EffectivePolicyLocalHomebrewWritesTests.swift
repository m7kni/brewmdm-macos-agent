import BrewMDMPolicy
import BrewMDMProtocol
import CryptoKit
import Darwin
import Foundation
import Synchronization
import Testing

@testable import BrewMDMMacOSProcess

@Suite("verified fleet local Homebrew writes policy")
struct EffectivePolicyLocalHomebrewWritesTests {
    @Test("cached deny stops every forwarded mutation; newer signed omission restores package-policy admission")
    func cachedDenyAndNewerSignedOmission() async throws {
        let fixture = try LocalWritesPolicyFixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        let deny = try fixture.bundle(revision: 31, localHomebrewWrites: .deny)
        let omission = try fixture.bundle(revision: 32, localHomebrewWrites: nil)
        try await fixture.pinTrust()
        try await fixture.accept(deny, expecting: .accepted)
        try await fixture.accept(deny, expecting: .idempotent)
        try await fixture.refuseForgedOmission(omission, signedWith: deny.signatures)

        let native = LocalWritesNativeFixture()
        let commands = fixture.commands(native: native)
        let context = try await commands.policy.enforcementContext()
        try await fixture.refuseNewerLegacyPolicy(omission, placeholder: deny.signatures)
        #expect(context.effectiveRevision == 31)
        #expect(context.authenticatedEnvelopeDigest == (try fixture.digest(of: deny)))
        for arguments in [
            ["install", "formula", "homebrew/core/fixture-tool"],
            ["install", "cask", "homebrew/cask/fixture-app"],
            ["uninstall", "formula", "homebrew/core/fixture-tool"],
            ["uninstall", "cask", "homebrew/cask/fixture-app"],
            ["upgrade", "formula", "homebrew/core/fixture-tool"],
        ] {
            let result = try await commands.targeted.run(commandArguments: arguments, executionID: UUID())
            #expect(result.outcome == .targetDenied, "\(arguments)")
            #expect(!result.reportDeliveryPending)
        }
        let banned = try await commands.update.run()
        #expect(banned.outcome == .targetDenied)
        #expect(HomebrewContainmentCommandPresentation(result: banned).standardOutput == "fleet-local-homebrew-writes-denied\n")
        let batch = try await commands.upgradeAll.run()
        #expect(HomebrewContainmentLocalUpgradeAllRunner.aggregate(batch).outcome == .targetDenied)
        #expect(await native.observations == 0)
        #expect(await native.dispatches.isEmpty)
        try await expectPendingReportTakesPrecedence(commands, native: native, context: context)

        try await fixture.accept(omission, expecting: .accepted)
        let restarted = fixture.commands(native: native)
        let current = try await restarted.policy.enforcementContext()
        #expect(current.effectiveRevision == 32)
        #expect(current.authenticatedEnvelopeDigest == (try fixture.digest(of: omission)))
        let emptyBatch = try await restarted.upgradeAll.run()
        #expect(HomebrewContainmentLocalUpgradeAllRunner.aggregate(emptyBatch).outcome == .executedContained)
        #expect(await native.dispatches.isEmpty)
        #expect(try await restarted.update.run().outcome == .executedContained)
        let install = try await restarted.targeted.run(
            commandArguments: ["install", "formula", "homebrew/core/fixture-tool"], executionID: UUID()
        )
        #expect(install.outcome == .executedContained)
        #expect(await native.dispatches == ["update", "install homebrew/core/fixture-tool"])
    }

    @Test("a cached ceiling refuses unversioned execution and native update until a signed clearing policy")
    func verifiedCeilingRequiresBoundExecution() async throws {
        let fixture = try LocalWritesPolicyFixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        try await fixture.pinTrust()
        let tool = "homebrew/core/fixture-tool"
        let constrained = try fixture.bundle(revision: 31, localHomebrewWrites: nil, ceilings: [
            .init(package: .init(kind: .formula, identity: tool), maximumVersion: "2.1_3"),
        ])
        try await fixture.accept(constrained, expecting: .accepted)
        let native = LocalWritesNativeFixture()
        let commands = fixture.commands(native: native)
        let arguments = ["install", "formula", tool]
        let denied = try await commands.targeted.run(commandArguments: arguments, executionID: UUID())
        #expect(denied.outcome == .predictedMemberDenied)
        let refused = try await commands.update.run()
        #expect(refused.outcome == .targetDenied)
        #expect(!refused.localWritesDenied)
        #expect(HomebrewContainmentCommandPresentation(result: refused).standardOutput == HomebrewContainmentOutcomeV1.targetDenied.rawValue + "\n")
        #expect(await native.dispatches.isEmpty)
        let clear = try fixture.bundle(revision: 32, localHomebrewWrites: nil)
        try await fixture.refuseNewerLegacyPolicy(clear, placeholder: constrained.signatures)
        try await fixture.accept(clear, expecting: .accepted)
        let allowed = try await commands.targeted.run(commandArguments: arguments, executionID: UUID())
        #expect(allowed.outcome == .executedContained)
        #expect(await native.dispatches == ["install \(tool)"])
    }

    @Test("a fleet ban published during failed initial ceiling resolution takes precedence")
    func fleetDenialDuringInitialResolution() async throws {
        let fixture = try LocalWritesPolicyFixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        try await fixture.pinTrust()
        let tool = "homebrew/core/wget"
        let limits = [VersionCeilingV1(package: .init(kind: .formula, identity: tool), maximumVersion: "1.24")]
        try await fixture.accept(fixture.bundle(revision: 31, localHomebrewWrites: nil, ceilings: limits), expecting: .accepted)
        let deny = try fixture.bundle(revision: 32, localHomebrewWrites: .deny, ceilings: limits)
        let native = LocalWritesNativeFixture()
        let process = ResolutionProcess(native: native, change: "initialFleet") {
            try await fixture.accept(deny, expecting: .accepted)
        }
        let commands = fixture.commands(native: native, executor: fixture.executor(process))
        let result = try await commands.targeted.run(commandArguments: ["install", "formula", tool], executionID: UUID())
        #expect(try await commands.policy.enforcementContext().localHomebrewWrites == .deny)
        #expect(await process.reads == 1)
        #expect(await native.dispatches.isEmpty)
        #expect(result.outcome == .targetDenied)
        #expect(result.localWritesDenied)
        #expect(HomebrewContainmentCommandPresentation(result: result).standardOutput == "fleet-local-homebrew-writes-denied\n")
        #expect(await native.reports.isEmpty)
    }

    @Test("an unrelated first ceiling makes uninstall authorisation stale, not prohibited")
    func unrelatedCeilingAtUninstallFence() async throws {
        let fixture = try LocalWritesPolicyFixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        try await fixture.pinTrust()
        try await fixture.accept(fixture.bundle(revision: 31, localHomebrewWrites: nil), expecting: .accepted)
        let next = try fixture.bundle(revision: 32, localHomebrewWrites: nil, ceilings: [
            .init(package: .init(kind: .formula, identity: "homebrew/core/other"), maximumVersion: "1"),
        ])
        let process = PublishingProcess { try await fixture.accept(next, expecting: .accepted) }
        let tool = HomebrewPackageReferenceV1(kind: .formula, identity: "homebrew/core/wget")
        let native = LocalWritesNativeFixture(outdated: tool)
        let commands = fixture.commands(native: native, executor: fixture.executor(process))
        let result = try await commands.targeted.run(commandArguments: ["uninstall", "formula", tool.identity], executionID: UUID())
        #expect(try await commands.policy.enforcementContext().effectiveRevision == 32)
        #expect(await process.launched.isEmpty)
        #expect(result.outcome == .policyUnavailableOrCorrupt)
        #expect(!result.localWritesDenied)
        #expect(await native.reports.map(\.outcome) == [.policyUnavailableOrCorrupt])
        #expect(HomebrewContainmentCommandPresentation(result: result).standardOutput == "policy-unavailable-or-corrupt\n")
    }

    @Test("the first ceiling published during launch prevents a package child", arguments: ["install", "upgrade", "update", "scheduled"])
    func firstCeilingAtSpawn(action: String) async throws {
        let fixture = try LocalWritesPolicyFixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        try await fixture.pinTrust()
        let tool = HomebrewPackageReferenceV1(kind: .formula, identity: "homebrew/core/wget")
        let initial = try fixture.bundle(
            revision: 31, localHomebrewWrites: nil, requiredFormulae: action == "scheduled" ? [tool.identity] : []
        )
        try await fixture.accept(initial, expecting: .accepted)
        let next = try fixture.bundle(revision: 32, localHomebrewWrites: nil, ceilings: [
            .init(package: .init(kind: .formula, identity: tool.identity), maximumVersion: "1"),
        ])
        let process = PublishingProcess { try await fixture.accept(next, expecting: .accepted) }
        let root = fixture.directory
        let runner = MacOSHomebrewProcessRunner(
            executor: process, makePackageExecutionHome: { try HomebrewPackageExecutionHome(parentPath: root) },
            localUpdateService: { .init(name: "fixture-service", homeDirectory: root) },
            brewEnvironment: HomebrewMirrorBrewEnvironmentCheck(
                locations: .init(systemFile: root + "/brew.env", prefix: root, usrLocalBrew: root + "/brew"),
                reporter: RecordingBrewEnvironmentRefusals()
            )
        )
        let native = LocalWritesNativeFixture(outdated: action == "upgrade" ? tool : nil)
        let commands = fixture.commands(native: native, executor: MacOSHomebrewFixedOperationExecutor(runner: runner), updater: runner)
        switch action {
        case "scheduled":
            let coordinator = HomebrewContainmentCoordinator(
                policyProvider: commands.policy, predictor: native, stateCollector: native,
                executor: MacOSHomebrewFixedOperationExecutor(runner: runner), reportSink: native,
                reportLatch: commands.latch, mirrorAdmission: NoHomebrewMirrorAdmission()
            )
            let result = try await coordinator.executeScheduled(executionID: UUID(), operation: .install, target: tool)
            #expect(result.outcome == .targetDenied)
        case "update":
            let result = try await commands.update.run()
            #expect(result.outcome == .targetDenied)
            #expect(!result.localWritesDenied)
        case "upgrade":
            let batch = try await commands.upgradeAll.run()
            #expect(batch.attempts.map(\.target) == [tool])
            #expect(HomebrewContainmentLocalUpgradeAllRunner.aggregate(batch).outcome == .targetDenied)
        default:
            let result = try await commands.targeted.run(commandArguments: [action, "formula", tool.identity], executionID: UUID())
            #expect(result.outcome == .targetDenied)
            #expect(!result.localWritesDenied)
        }
        #expect(try await commands.policy.enforcementContext().effectiveRevision == 32)
        #expect(await process.launched.isEmpty)
    }

    @Test("the last network and brew.env checks share the spawn publication lock", arguments: ["network", "environment", "unchanged"])
    func lockedLaunchChecks(change: String) async throws {
        let fixture = try LocalWritesPolicyFixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        try await fixture.pinTrust()
        let tool = HomebrewPackageReferenceV1(kind: .formula, identity: "homebrew/core/wget")
        let policy = try fixture.bundle(revision: 31, localHomebrewWrites: nil, ceilings: [
            .init(package: .init(kind: .formula, identity: tool.identity), maximumVersion: "2"),
        ])
        try await fixture.accept(policy, expecting: .accepted)
        let native = LocalWritesNativeFixture()
        let boundary = PublicationBoundary(root: fixture.directory, change: change)
        let process = ResolutionProcess(native: native)
        let executor = fixture.executor(process, boundary: boundary)
        let commands = fixture.commands(native: native, executor: executor)
        let result = try await commands.targeted.run(commandArguments: ["install", "formula", tool.identity], executionID: UUID())
        #expect(boundary.observed.withLock { $0 })
        #expect(await native.dispatches == (change == "unchanged" ? ["install \(tool.identity)"] : []))
        #expect((result.outcome == .executedContained) == (change == "unchanged"))
        // Probe the spawn body itself, not just a callback before acquiring the lock.
        var specification = try HomebrewProcessSpecification(operation: .install, target: tool, caskUpgradePolicy: nil)
        specification.launchGuard = try await commands.policy.enforcementContext().launchGuard
        #expect(try specification.withLaunchPolicy { boundary.writerExcluded() ? 1 : 0 } == 1)
        #expect(!boundary.writerExcluded())
    }

    @Test("final version refusal is not a failed mutation; fleet denial and pending delivery take precedence",
          arguments: ["dependency", "keg", "fleet", "pending", "stale", "reauthorised"])
    func finalResolutionOutcome(change: String) async throws {
        let fixture = try LocalWritesPolicyFixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        try await fixture.pinTrust()
        let tool = "homebrew/core/wget"
        let limits: [VersionCeilingV1] = [
            .init(package: .init(kind: .formula, identity: "homebrew/core/other"), maximumVersion: "1"),
            .init(package: .init(kind: .formula, identity: tool), maximumVersion: "2"),
        ]
        try await fixture.accept(fixture.bundle(revision: 31, localHomebrewWrites: nil, ceilings: limits), expecting: .accepted)
        let next = try fixture.bundle(
            revision: 32, localHomebrewWrites: change == "fleet" || change == "pending" ? .deny : nil, ceilings: limits
        )
        let native = LocalWritesNativeFixture(failReport: change == "pending")
        let process = ResolutionProcess(native: native, change: change) {
            try await fixture.accept(next, expecting: .accepted)
        }
        let commands = fixture.commands(native: native, executor: fixture.executor(process))
        let result = try await commands.targeted.run(commandArguments: ["install", "formula", tool], executionID: UUID())
        let presentation = HomebrewContainmentCommandPresentation(result: result)
        #expect(await native.dispatches == (change == "reauthorised" ? ["install \(tool)"] : []))
        #expect(result.reportDeliveryPending == (change == "pending"))
        switch change {
        case "reauthorised":
            #expect(result.outcome == .executedContained)
            #expect(result.report?.effectiveRevision == 32)
        case "stale":
            #expect(result.outcome == .policyUnavailableOrCorrupt)
            #expect(!result.localWritesDenied)
        case "pending":
            #expect(presentation.exitStatus == EX_TEMPFAIL)
            #expect(commands.latch.pendingReport()?.outcome == .targetDenied)
        case "fleet":
            #expect(result.localWritesDenied)
            #expect(presentation.standardOutput == "fleet-local-homebrew-writes-denied\n")
        default:
            #expect(result.outcome == .predictedMemberDenied)
            #expect(result.report?.outcome == .predictedMemberDenied)
            #expect(!result.localWritesDenied)
        }
    }

    @Test("an unrelated revision after final authorisation is retryable, not a ban", arguments: ["install", "update"])
    func staleLaunchIsRetryable(action: String) async throws {
        let fixture = try LocalWritesPolicyFixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        try await fixture.pinTrust()
        try await fixture.accept(fixture.bundle(revision: 31, localHomebrewWrites: nil), expecting: .accepted)
        let next = try fixture.bundle(revision: 32, localHomebrewWrites: nil)
        let process = PublishingProcess { try await fixture.accept(next, expecting: .accepted) }
        let root = fixture.directory
        let updater = MacOSHomebrewProcessRunner(
            executor: process, makePackageExecutionHome: { try HomebrewPackageExecutionHome(parentPath: root) },
            localUpdateService: { .init(name: "fixture-service", homeDirectory: root) },
            brewEnvironment: HomebrewMirrorBrewEnvironmentCheck(
                locations: .init(systemFile: root + "/brew.env", prefix: root, usrLocalBrew: root + "/brew"),
                reporter: RecordingBrewEnvironmentRefusals()
            )
        )
        let commands = fixture.commands(native: LocalWritesNativeFixture(), executor: fixture.executor(process), updater: updater)
        let result: HomebrewContainmentExecutionResult
        if action == "update" {
            result = try await commands.update.run()
        } else {
            result = try await commands.targeted.run(commandArguments: [action, "formula", "homebrew/core/wget"], executionID: UUID())
        }
        #expect(try await commands.policy.enforcementContext().effectiveRevision == 32)
        #expect(result.outcome == .policyUnavailableOrCorrupt)
        #expect(!result.localWritesDenied)
        #expect(await process.launched.isEmpty)
    }

    @Test("remote output capture runs under unchanged policy but refuses a newly capped install")
    func capturedLaunchChecksCurrentPolicy() async throws {
        let fixture = try LocalWritesPolicyFixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        try await fixture.pinTrust()
        try await fixture.accept(fixture.bundle(revision: 31, localHomebrewWrites: nil), expecting: .accepted)
        let tool = HomebrewPackageReferenceV1(kind: .formula, identity: "homebrew/core/wget")
        let context = try await fixture.commands(native: LocalWritesNativeFixture()).policy.enforcementContext()
        let root = fixture.directory
        let child = POSIXHomebrewProcessExecutor(spawner: FixedHomebrewProcessSpawner(executablePath: "/usr/bin/true"))
        let executor = MacOSHomebrewFixedOperationExecutor(runner: MacOSHomebrewProcessRunner(
            executor: child, makePackageExecutionHome: { try HomebrewPackageExecutionHome(parentPath: root) }
        )).binding(context.launchGuard)
        let allowed = await executor.executeCapturing(operation: .install, target: tool)
        #expect(allowed.succeeded)
        let capped = try fixture.bundle(revision: 32, localHomebrewWrites: nil, ceilings: [
            .init(package: .init(kind: .formula, identity: tool.identity), maximumVersion: "1"),
        ])
        try await fixture.accept(capped, expecting: .accepted)
        let stale = await executor.executeCapturing(operation: .install, target: tool)
        #expect(!stale.succeeded)
        #expect(stale.policyRefusal == .stale)
    }

    @Test("the signed maximum reaches the native formula executor on both sides of the limit")
    func signedCeilingAtNativeLaunch() async throws {
        let fixture = try LocalWritesPolicyFixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        try await fixture.pinTrust()
        let tool = "homebrew/core/wget"
        let native = LocalWritesNativeFixture()
        let root = fixture.directory
        let executor = MacOSHomebrewFixedOperationExecutor(runner: MacOSHomebrewProcessRunner(
            executor: native,
            makePackageExecutionHome: { try HomebrewPackageExecutionHome(parentPath: root) },
            brewEnvironment: HomebrewMirrorBrewEnvironmentCheck(
                locations: .init(systemFile: root + "/brew.env", prefix: root, usrLocalBrew: root + "/brew"),
                reporter: RecordingBrewEnvironmentRefusals()
            )
        ))
        for (revision, maximum) in [(UInt64(31), "1.24"), (UInt64(32), "1.25")] {
            let policy = try fixture.bundle(revision: revision, localHomebrewWrites: nil, ceilings: [
                .init(package: .init(kind: .formula, identity: tool), maximumVersion: maximum),
            ])
            try await fixture.accept(policy, expecting: .accepted)
            let commands = fixture.commands(native: native, executor: executor)
            let result = try await commands.targeted.run(commandArguments: ["install", "formula", tool], executionID: UUID())
            #expect(result.outcome == (revision == 31 ? .predictedMemberDenied : .executedContained))
            #expect(await native.dispatches == (revision == 31 ? [] : ["install \(tool)"]))
        }
    }

    @Test("signed package policy admits update and a non-empty upgrade but refuses a denied formula before launch")
    func localWritesUnderPackagePolicy() async throws {
        let fixture = try LocalWritesPolicyFixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        try await fixture.pinTrust()
        let denied = "homebrew/core/fixture-denied"
        let bundle = try fixture.bundle(revision: 31, localHomebrewWrites: nil, prohibitedFormulae: [denied])
        try await fixture.accept(bundle, expecting: .accepted)
        let tool = HomebrewPackageReferenceV1(kind: .formula, identity: "homebrew/core/fixture-tool")
        let native = LocalWritesNativeFixture(outdated: tool)
        let commands = fixture.commands(native: native)

        #expect(try await commands.update.run().outcome == .executedContained)
        let batch = try await commands.upgradeAll.run()
        #expect(batch.attempts.map(\.target) == [tool])
        #expect(HomebrewContainmentLocalUpgradeAllRunner.aggregate(batch).outcome == .executedContained)
        let refused = try await commands.targeted.run(commandArguments: ["install", "formula", denied], executionID: UUID())
        #expect(refused.outcome == .targetDenied)
        #expect(await native.dispatches == ["update", "upgrade homebrew/core/fixture-tool"])
        let reports = await native.reports
        #expect(reports.map(\.operation) == [.upgrade, .install])
        #expect(reports.map(\.outcome) == [.executedContained, .targetDenied])
        #expect(reports.map { $0.target.identity } == [tool.identity, denied])
    }

    @Test("brew upgrade with nothing to upgrade, or refused by a mirror, is not a package policy refusal")
    func upgradeWithNothingToUpgrade() async throws {
        let fixture = try LocalWritesPolicyFixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        try await fixture.pinTrust()
        let denied = "homebrew/core/fixture-denied"
        let bundle = try fixture.bundle(revision: 31, localHomebrewWrites: nil, prohibitedFormulae: [denied])
        try await fixture.accept(bundle, expecting: .accepted)
        let tool = HomebrewPackageReferenceV1(kind: .formula, identity: "homebrew/core/fixture-tool")
        let native = LocalWritesNativeFixture(outdated: tool)
        let commands = fixture.commands(native: native)
        func upgrade(_ identity: String) async throws -> HomebrewContainmentExecutionResult {
            try await commands.targeted.run(commandArguments: ["upgrade", "formula", identity], executionID: UUID())
        }

        #expect(try await upgrade(tool.identity).outcome == .executedContained)
        let current = HomebrewContainmentCommandPresentation(result: try await upgrade(tool.identity))
        #expect(current.standardOutput == "formula-already-current\n")
        #expect(current.exitStatus == EXIT_SUCCESS)
        let absent = HomebrewContainmentCommandPresentation(result: try await upgrade("homebrew/core/fixture-absent"))
        #expect(absent.standardOutput == "formula-not-installed\n")
        #expect(absent.exitStatus == EXIT_FAILURE)
        let prohibited = try await upgrade(denied)
        #expect(prohibited.outcome == .targetDenied)
        #expect(prohibited.localAnswer == nil)
        #expect(await native.reports.map { $0.target.identity } == [tool.identity, denied])

        let mirrored = HomebrewContainmentCoordinator(
            policyProvider: commands.policy, predictor: native, stateCollector: native, executor: native,
            reportSink: native, reportLatch: commands.latch, mirrorAdmission: RefusingLocalMirror()
        )
        let refused = try await mirrored.execute(
            executionID: UUID(), operation: .install,
            target: HomebrewPackageReferenceV1(kind: .formula, identity: "homebrew/core/fixture-other")
        )
        #expect(refused.outcome == .targetDenied)
        #expect(HomebrewContainmentCommandPresentation(result: refused).standardOutput == "package-mirror-refused\n")
        #expect(await native.dispatches == ["upgrade \(tool.identity)"])
    }

    private func expectPendingReportTakesPrecedence(
        _ commands: LocalWritesCommands, native: LocalWritesNativeFixture, context: PolicyEnforcementContext
    ) async throws {
        let pending = HomebrewContainmentReportV1(
            executionId: "61000000-0000-4000-8000-000000000003", operation: .install,
            target: .init(kind: .formula, identity: "homebrew/core/fixture-tool"),
            effectiveRevision: context.effectiveRevision, authenticatedEnvelopeDigest: context.authenticatedEnvelopeDigest,
            planDigest: context.authenticatedEnvelopeDigest, preStateDigest: context.authenticatedEnvelopeDigest,
            postStateDigest: nil, outcome: .containmentUnknown, unexpectedChanges: []
        )
        try commands.latch.retain(pending, origin: .remote(operationID: nil))
        let batch = try await commands.upgradeAll.run()
        let result = HomebrewContainmentLocalUpgradeAllRunner.aggregate(batch)
        #expect(result.reportDeliveryPending)
        #expect(result.outcome == pending.outcome)
        #expect(commands.latch.pendingReport() == pending)
        #expect(await native.observations == 0)
        #expect(await native.dispatches.isEmpty)
    }
}

private struct LocalWritesPolicyFixture {
    let directory: String
    private let key = P256.Signing.PrivateKey()
    private let instance = "61000000-0000-4000-8000-000000000001"
    private let device = "61000000-0000-4000-8000-000000000002"
    private let epoch: UInt64 = 7
    private let capabilities: Set<String> = [
        "local-homebrew-writes-reader/v1", "upgrade-safety-reader/v1", "version-ceilings-enforcement/v1",
    ]

    init() throws {
        directory = "/private/tmp/brewmdm-local-policy-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: false)
        guard chown(directory, geteuid(), getegid()) == 0, chmod(directory, S_IRWXU) == 0 else {
            try? FileManager.default.removeItem(atPath: directory)
            throw CocoaError(.fileWriteNoPermission)
        }
    }

    private var store: DarwinAtomicPolicyTrustStore {
        DarwinAtomicPolicyTrustStore(testDirectory: directory, expectedOwnerID: geteuid(), expectedGroupID: getegid())
    }

    func pinTrust() async throws {
        let publicKey = EffectivePolicyProtocolV2.encodeCanonicalBase64URL(key.publicKey.x963Representation)
        let pinned = PolicyPinnedTrustV2(
            instanceId: instance, deviceId: device, policyKeyEpoch: epoch, policyRootPublicKey: publicKey,
            policyRootFingerprint: try EffectivePolicyProtocolV2.keyFingerprint(publicKey)
        )
        let state = try VerifiedPolicyStateCodec.makeTrustOnly(pinnedTrust: pinned)
        try await store.transaction { _ in .replace(state, ()) }
    }

    func bundle(
        revision: UInt64, localHomebrewWrites: LocalHomebrewWritesV1?, prohibitedFormulae: [String] = [],
        ceilings: [VersionCeilingV1]? = nil, requiredFormulae: [String] = []
    ) throws -> EffectivePolicyEnvelopeV9 {
        let open = EffectivePolicyRulesV2(admission: .open, allowed: [], required: [], prohibited: [])
        let formulae = EffectivePolicyRulesV2(admission: .open, allowed: [], required: requiredFormulae, prohibited: prohibitedFormulae)
        let payload = EffectivePolicyPayloadV9(
            formulae: formulae, casks: open, versionCeilings: ceilings, localHomebrewWrites: localHomebrewWrites
        )
        let bytes = try EffectivePolicyProtocolV9.canonicalEffectivePolicyPayloadV9(payload)
        var bundle = EffectivePolicyEnvelopeV9(
            instanceId: instance, deviceId: device, baselineRevision: 18, effectiveRevision: revision,
            signingKeyEpoch: epoch, issuedAt: 1_800_000_000, payload: payload, canonicalPayloadSha256: hash(bytes),
            canonicalPayloadLength: UInt64(bytes.count)
        )
        let signed = try EffectivePolicyProtocolV9.buildEffectivePolicySignedBytesV9(bundle, capabilities: capabilities)
        let signature = try key.signature(for: signed)
        bundle.signatures = [.init(epoch: epoch, signature: try DeviceAuthenticationProtocolV2.normalizeP1363Signature(
            DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(signature.rawRepresentation)
        ))]
        return bundle
    }

    func digest(of bundle: EffectivePolicyEnvelopeV9) throws -> String {
        var bytes = try EffectivePolicyProtocolV9.buildEffectivePolicySignedBytesV9(bundle, capabilities: capabilities)
        let signature = try #require(bundle.signatures.first)
        bytes.append(Data("[{\"epoch\":\(signature.epoch),\"signature\":\"\(signature.signature)\"}]".utf8))
        return hash(bytes)
    }

    func accept(_ bundle: EffectivePolicyEnvelopeV9, expecting acceptance: PolicyTrustAcceptance) async throws {
        let bytes = try EffectivePolicyProtocolV9.encodeEffectivePolicyV9(bundle, capabilities: capabilities)
        let envelope = try TolerantEffectivePolicyEnvelope.decode(bytes)
        #expect(try await PolicyTrustManager(store: store).accept(envelope) == acceptance)
    }

    func refuseForgedOmission(_ omission: EffectivePolicyEnvelopeV9, signedWith signatures: [EffectivePolicySignatureV2]) async throws {
        var forged = omission
        forged.signatures = signatures
        let bytes = try EffectivePolicyProtocolV9.encodeEffectivePolicyV9(forged, capabilities: capabilities)
        let envelope = try TolerantEffectivePolicyEnvelope.decode(bytes)
        await #expect(throws: PolicyTrustManagerError.bundleRejected) {
            try await PolicyTrustManager(store: store).accept(envelope)
        }
    }

    func refuseNewerLegacyPolicy(_ v9: EffectivePolicyEnvelopeV9, placeholder: [EffectivePolicySignatureV2]) async throws {
        let payload = EffectivePolicyPayloadV2(formulae: v9.payload.formulae, casks: v9.payload.casks)
        let bytes = try EffectivePolicyProtocolV2.canonicalPayloadBytes(payload)
        var legacy = EffectivePolicyEnvelopeV2(
            instanceId: instance, deviceId: device, baselineRevision: v9.baselineRevision, effectiveRevision: v9.effectiveRevision,
            signingKeyEpoch: epoch, issuedAt: v9.issuedAt, payload: payload,
            canonicalPayloadSha256: hash(bytes), canonicalPayloadLength: UInt64(bytes.count), signatures: placeholder
        )
        let signature = try key.signature(for: EffectivePolicyProtocolV2.buildSignedBytes(legacy))
        legacy.signatures = [.init(epoch: epoch, signature: try DeviceAuthenticationProtocolV2.normalizeP1363Signature(
            EffectivePolicyProtocolV2.encodeCanonicalBase64URL(signature.rawRepresentation)
        ))]
        let envelope = legacy
        await #expect(throws: PolicyTrustManagerError.rollback) {
            try await PolicyTrustManager(store: store).accept(envelope)
        }
    }

    func executor(
        _ process: any HomebrewProcessExecuting, boundary: any HomebrewNetworkBoundaryResolving = NoHomebrewMirrorNetworkBoundary()
    ) -> MacOSHomebrewFixedOperationExecutor {
        let root = directory
        return MacOSHomebrewFixedOperationExecutor(runner: MacOSHomebrewProcessRunner(
            executor: process, makePackageExecutionHome: { try HomebrewPackageExecutionHome(parentPath: root) },
            networkBoundary: boundary,
            brewEnvironment: HomebrewMirrorBrewEnvironmentCheck(
                locations: .init(systemFile: root + "/brew.env", prefix: root, usrLocalBrew: root + "/brew"),
                reporter: RecordingBrewEnvironmentRefusals()
            )
        ))
    }

    func commands(
        native: LocalWritesNativeFixture, executor: (any HomebrewFixedOperationExecuting)? = nil,
        updater: (any HomebrewLocalUpdateRunning)? = nil
    ) -> LocalWritesCommands {
        let manager = PolicyTrustManager(store: store)
        let authority = PolicyBootstrapAuthority(
            instanceId: instance, deviceId: device,
            activeDeviceKeyFingerprint: hash(Data("fixture-device-key".utf8)), deviceAuthorityVersion: 1,
            canonicalOrigin: "https://control.example", expectedPolicyKeyEpoch: epoch
        )
        let provider = HomebrewPolicyEnforcementContextProvider { try await manager.enforcementContext(authority: authority) }
        let gate = DarwinHomebrewContainmentInvocationGate(
            testDirectory: directory, expectedOwnerID: geteuid(), expectedGroupID: getegid()
        )
        let latch = VolatileHomebrewContainmentReportLatch()
        return LocalWritesCommands(
            policy: provider, latch: latch,
            targeted: HomebrewContainmentLocalInvocationRunner(
                policyProvider: provider, predictor: native, stateCollector: native,
                executor: executor ?? native, reportSink: native, reportLatch: latch, invocationGate: gate,
                mirrorAdmission: NoHomebrewMirrorAdmission()
            ),
            update: HomebrewContainmentLocalUpdateRunner(
                policyProvider: provider, stateCollector: native, updater: updater ?? native, reportLatch: latch, invocationGate: gate
            ),
            upgradeAll: HomebrewContainmentLocalUpgradeAllRunner(
                stateCollector: native,
                operationRunner: HomebrewContainmentCoordinator(
                    policyProvider: provider, predictor: native, stateCollector: native,
                    executor: executor ?? native, reportSink: native, reportLatch: latch, mirrorAdmission: NoHomebrewMirrorAdmission()
                ),
                invocationGate: gate
            )
        )
    }

    private func hash(_ bytes: Data) -> String {
        EffectivePolicyProtocolV2.encodeCanonicalBase64URL(Data(SHA256.hash(data: bytes)))
    }
}

/// Publish after runner setup. Exercise the real spawn guard with an inert child,
/// never the host's Homebrew, and no sleeps or synchronisation with another task.
private actor PublishingProcess: HomebrewProcessExecuting {
    let publish: @Sendable () async throws -> Void
    private(set) var launched = [[String]]()

    init(publish: @escaping @Sendable () async throws -> Void) { self.publish = publish }

    func execute(specification: HomebrewProcessSpecification, environment: [String: String]) async throws -> Data {
        try await execute(specification: specification, environment: environment, beforeSpawn: {})
    }

    func execute(
        specification: HomebrewProcessSpecification, environment: [String: String],
        beforeSpawn: @escaping @Sendable () throws -> Void
    ) async throws -> Data {
        try await publish()
        let child = POSIXHomebrewProcessExecutor(spawner: FixedHomebrewProcessSpawner(executablePath: "/usr/bin/true"))
        let output = try await child.execute(specification: specification, environment: environment, beforeSpawn: beforeSpawn)
        launched.append(specification.arguments)
        return output
    }
}

/// A separate non-blocking open competes with the store's actual publication
/// lock. Never queue another store transaction inside the synchronous guard.
private final class PublicationBoundary: HomebrewNetworkBoundaryResolving {
    let root: String
    let change: String
    let observed = Mutex(false)

    init(root: String, change: String) {
        self.root = root
        self.change = change
    }

    func writerExcluded() -> Bool {
        let descriptor = open(root + "/.policy-trust-state.v2.lock", O_RDWR | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        defer { _ = close(descriptor) }
        return flock(descriptor, LOCK_EX | LOCK_NB) != 0 && errno == EWOULDBLOCK
    }

    func resolve() -> HomebrewNetworkBoundary {
        guard writerExcluded() else { return .publicDefault }
        observed.withLock { $0 = true }
        if change == "network" { return .unavailable }
        if change == "environment" {
            try? Data("HOMEBREW_NO_AUTO_UPDATE=\n".utf8).write(to: URL(fileURLWithPath: root + "/brew.env"))
        }
        return .publicDefault
    }
}

private actor ResolutionProcess: HomebrewProcessExecuting {
    let native: LocalWritesNativeFixture
    let change: String
    let publish: @Sendable () async throws -> Void
    var reads = 0

    init(native: LocalWritesNativeFixture, change: String = "", publish: @escaping @Sendable () async throws -> Void = {}) {
        self.native = native
        self.change = change
        self.publish = publish
    }

    func execute(specification: HomebrewProcessSpecification, environment: [String: String]) async throws -> Data {
        try await execute(specification: specification, environment: environment, beforeSpawn: {})
    }

    func execute(
        specification: HomebrewProcessSpecification, environment: [String: String],
        beforeSpawn: @escaping @Sendable () throws -> Void
    ) async throws -> Data {
        if specification.arguments.first == "install" {
            let child = POSIXHomebrewProcessExecutor(spawner: FixedHomebrewProcessSpawner(executablePath: "/usr/bin/true"))
            _ = try await child.execute(specification: specification, environment: environment, beforeSpawn: beforeSpawn)
            return try await native.execute(specification: specification, environment: environment)
        }
        try beforeSpawn()
        let data = try await native.execute(specification: specification, environment: environment)
        if specification.arguments.first == "info" {
            reads += 1
            if reads == 1 && ["reauthorised", "initialFleet"].contains(change) || reads == 2 && ["fleet", "pending", "stale"].contains(change) {
                try await publish()
            }
            if reads == 2 && ["keg", "fleet", "pending"].contains(change) {
                var root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
                var rows = try #require(root["formulae"] as? [[String: Any]])
                rows[0]["installed"] = [["version": "3"]]
                root["formulae"] = rows
                return try JSONSerialization.data(withJSONObject: root)
            }
        } else if reads == 2 && change == "dependency" {
            return Data("libidn2\nopenssl@3\nother\n".utf8)
        }
        return data
    }
}

private struct RefusingLocalMirror: HomebrewMirrorAdmitting {
    func admit(_: HomebrewMirrorAdmissionRequest) async -> HomebrewMirrorAdmissionDecision { .noMirror }
    func localOperationPermitted(operation _: HomebrewPolicyOperationV1, target _: HomebrewPackageReferenceV1) async -> Bool {
        false
    }
    func networkBoundary(converging _: Bool) async -> HomebrewNetworkBoundary { .publicDefault }
}

private struct LocalWritesCommands {
    let policy: HomebrewPolicyEnforcementContextProvider
    let latch: VolatileHomebrewContainmentReportLatch
    let targeted: HomebrewContainmentLocalInvocationRunner
    let update: HomebrewContainmentLocalUpdateRunner
    let upgradeAll: HomebrewContainmentLocalUpgradeAllRunner
}

private actor LocalWritesNativeFixture: HomebrewAuthoritativeStateCollecting, HomebrewDependencyPlanPredicting,
    HomebrewFixedOperationExecuting, HomebrewLocalUpdateRunning, HomebrewContainmentReportSinking, HomebrewProcessExecuting
{
    private var entries: [HomebrewAuthoritativePackageState.Entry] = []
    private(set) var observations = 0
    private(set) var dispatches: [String] = []
    private(set) var reports: [HomebrewContainmentReportV1] = []

    private let failReport: Bool

    init(outdated: HomebrewPackageReferenceV1? = nil, failReport: Bool = false) {
        self.failReport = failReport
        if let outdated {
            entries = [.init(reference: outdated, contentDigest: Data(repeating: 0x44, count: 32), isOutdated: true)]
        }
    }

    func collect() throws -> HomebrewAuthoritativePackageState {
        observations += 1
        return try HomebrewAuthoritativePackageState(entries: entries)
    }

    func predict(operation: HomebrewPolicyOperationV1, target: HomebrewPackageReferenceV1) throws -> HomebrewDependencyPlanV2 {
        observations += 1
        return HomebrewDependencyPlanV2(operation: operation, target: target, references: [target])
    }

    func execute(operation: HomebrewPolicyOperationV1, target: HomebrewPackageReferenceV1) throws {
        dispatches.append("\(operation.rawValue) \(target.identity)")
        if operation == .upgrade, let index = entries.firstIndex(where: { $0.reference == target && $0.isOutdated }) {
            entries[index] = .init(reference: target, contentDigest: Data(repeating: 0x55, count: 32))
            return
        }
        guard operation == .install else { throw CocoaError(.featureUnsupported) }
        entries.append(.init(reference: target, contentDigest: Data(repeating: 0x55, count: 32)))
    }

    func execute(specification: HomebrewProcessSpecification, environment _: [String: String]) throws -> Data {
        let tool = "homebrew/core/wget"
        if specification.arguments == ["deps", "--full-name", "--formula", "--include-implicit", "--include-build", "--include-optional", tool] {
            return Data("libidn2\nopenssl@3\n".utf8)
        }
        if specification.arguments == ["info", "--json=v2", "--formula", tool] {
            return try HomebrewFormulaMetadataFixture.json(bottles: [:])
        }
        guard specification.arguments == ["install", "--formula", "--force-bottle", tool] else {
            throw CocoaError(.featureUnsupported)
        }
        try execute(operation: .install, target: .init(kind: .formula, identity: tool))
        return Data()
    }

    func runLocalUpdate(deny _: HomebrewLocalUpdateDenyProjection, launchGuard _: PolicyLaunchGuard?) {
        dispatches.append("update")
    }

    func submit(_ report: HomebrewContainmentReportV1) throws {
        if failReport { throw CocoaError(.fileWriteUnknown) }
        reports.append(report)
    }
}
