import BrewMDMPolicy
import BrewMDMProtocol
import BrewMDMInventoryCollector
import CryptoKit
import Foundation

package struct HomebrewAuthoritativePackageState: Equatable, Sendable {
    package struct Entry: Equatable, Sendable {
        package let reference: HomebrewPackageReferenceV1
        package let contentDigest: Data
        package let isOutdated: Bool
        package let isOutdatedGreedy: Bool

        package init(
            reference: HomebrewPackageReferenceV1,
            contentDigest: Data,
            isOutdated: Bool = false,
            isOutdatedGreedy: Bool = false
        ) {
            self.reference = reference
            self.contentDigest = contentDigest
            self.isOutdated = isOutdated
            self.isOutdatedGreedy = isOutdatedGreedy
        }
    }

    fileprivate func canonicalRecoveryBytes() throws -> Data {
        var output = Data()
        try Self.appendRecoveryFrame(
            Data("brewmdm.homebrew-authoritative-state-recovery/v2".utf8),
            to: &output
        )
        for entry in entries {
            try Self.appendRecoveryFrame(Data(entry.reference.kind.rawValue.utf8), to: &output)
            try Self.appendRecoveryFrame(Data(entry.reference.identity.utf8), to: &output)
            try Self.appendRecoveryFrame(entry.contentDigest, to: &output)
            try Self.appendRecoveryFrame(Data([entry.isOutdated ? 1 : 0]), to: &output)
            try Self.appendRecoveryFrame(Data([entry.isOutdatedGreedy ? 1 : 0]), to: &output)
        }
        guard UInt64(output.count) <= OperationTransportLimitsV1.messageIngressBytes else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        return output
    }

    fileprivate init(canonicalRecoveryBytes bytes: Data) throws {
        guard UInt64(bytes.count) <= OperationTransportLimitsV1.messageIngressBytes else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        var cursor = bytes.startIndex
        guard try Self.readRecoveryFrame(bytes, cursor: &cursor)
            == Data("brewmdm.homebrew-authoritative-state-recovery/v2".utf8)
        else { throw HomebrewContainmentCoordinatorError.invalidState }
        var parsed: [Entry] = []
        while cursor != bytes.endIndex {
            let kindBytes = try Self.readRecoveryFrame(bytes, cursor: &cursor)
            let identityBytes = try Self.readRecoveryFrame(bytes, cursor: &cursor)
            let contentDigest = try Self.readRecoveryFrame(bytes, cursor: &cursor)
            let outdated = try Self.readRecoveryFrame(bytes, cursor: &cursor)
            let outdatedGreedy = try Self.readRecoveryFrame(bytes, cursor: &cursor)
            guard let kind = String(data: kindBytes, encoding: .utf8),
                  let identity = String(data: identityBytes, encoding: .utf8),
                  let packageKind = HomebrewPackageKindV1(rawValue: kind),
                  contentDigest.count == Int(HomebrewContainmentReportV1Limits.digestBytes),
                  outdated == Data([0]) || outdated == Data([1]),
                  outdatedGreedy == Data([0]) || outdatedGreedy == Data([1])
            else { throw HomebrewContainmentCoordinatorError.invalidState }
            parsed.append(Entry(
                reference: HomebrewPackageReferenceV1(kind: packageKind, identity: identity),
                contentDigest: contentDigest,
                isOutdated: outdated == Data([1]),
                isOutdatedGreedy: outdatedGreedy == Data([1])
            ))
        }
        try self.init(entries: parsed)
        guard try canonicalRecoveryBytes() == bytes else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
    }

    package let entries: [Entry]
    package let digest: Data

    package init(entries: [Entry]) throws {
        let references = try canonicalizeHomebrewPackageReferencesV1(
            entries.map(\.reference)
        )
        let entriesByReference = Dictionary(
            uniqueKeysWithValues: entries.map { (StateKey($0.reference), $0) }
        )
        let canonicalEntries = try references.map { reference in
            guard let entry = entriesByReference[StateKey(reference)],
                  entry.contentDigest.count
                    == Int(HomebrewContainmentReportV1Limits.digestBytes)
            else {
                throw HomebrewContainmentCoordinatorError.invalidState
            }
            return entry
        }
        self.entries = canonicalEntries
        digest = try Self.hash(canonicalEntries)
    }

    private static func hash(_ entries: [Entry]) throws -> Data {
        var bytes = Data()
        // v3 is a replacement commitment. Both outdated flags are execution
        // authority for upgrades, so omitting either would allow the same digest
        // to represent materially different preconditions.
        for frame in [Data("brewmdm.homebrew-authoritative-state/v3".utf8)]
            + entries.flatMap({ entry in
                [
                    Data(entry.reference.kind.rawValue.utf8),
                    Data(entry.reference.identity.utf8),
                    entry.contentDigest,
                    Data([entry.isOutdated ? 1 : 0]),
                    Data([entry.isOutdatedGreedy ? 1 : 0]),
                ]
            })
        {
            try appendFrame(frame, to: &bytes)
        }
        return Data(SHA256.hash(data: bytes))
    }

    private static func appendFrame(_ frame: Data, to output: inout Data) throws {
        var remainingLength = frame.count
        var encodedLength = Data(
            repeating: 0,
            count: Int(HomebrewContainmentReportV1Limits.frameLengthBytes)
        )
        for index in encodedLength.indices.reversed() {
            encodedLength[index] = UInt8(truncatingIfNeeded: remainingLength)
            remainingLength >>= UInt8.bitWidth
        }
        guard remainingLength == 0 else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        output.append(encodedLength)
        output.append(frame)
    }

    private static func appendRecoveryFrame(_ frame: Data, to output: inout Data) throws {
        try appendFrame(frame, to: &output)
    }

    private static func readRecoveryFrame(_ bytes: Data, cursor: inout Data.Index) throws -> Data {
        let lengthBytes = Int(HomebrewContainmentReportV1Limits.frameLengthBytes)
        guard bytes.distance(from: cursor, to: bytes.endIndex) >= lengthBytes else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        var count = 0
        for _ in 0 ..< lengthBytes {
            count = (count << UInt8.bitWidth) | Int(bytes[cursor])
            cursor = bytes.index(after: cursor)
        }
        guard count <= bytes.distance(from: cursor, to: bytes.endIndex) else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        let end = bytes.index(cursor, offsetBy: count)
        defer { cursor = end }
        return Data(bytes[cursor ..< end])
    }
}

package struct HomebrewContainmentRemoteRecoveryContext: Equatable, Sendable {
    package let plan: HomebrewDependencyPlanV2
    package let preState: HomebrewAuthoritativePackageState
    package let planDigest: Data
    package let preStateDigest: Data

    package init(plan: HomebrewDependencyPlanV2, preState: HomebrewAuthoritativePackageState) throws {
        let canonical = try canonicalizeHomebrewPackageReferencesV1(plan.references)
        guard plan.references == canonical else { throw HomebrewContainmentCoordinatorError.invalidState }
        self.plan = plan
        self.preState = preState
        planDigest = try hashHomebrewDependencyPlanV2(
            operation: plan.operation, target: plan.target, references: plan.references
        )
        preStateDigest = preState.digest
        _ = try canonicalBytes()
    }

    package init(canonicalBytes bytes: Data) throws {
        guard UInt64(bytes.count) <= OperationTransportLimitsV1.messageIngressBytes else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        var cursor = bytes.startIndex
        func frame() throws -> Data {
            let lengthBytes = Int(HomebrewContainmentReportV1Limits.frameLengthBytes)
            guard bytes.distance(from: cursor, to: bytes.endIndex) >= lengthBytes else {
                throw HomebrewContainmentCoordinatorError.invalidState
            }
            var count = 0
            for _ in 0 ..< lengthBytes {
                count = (count << UInt8.bitWidth) | Int(bytes[cursor])
                cursor = bytes.index(after: cursor)
            }
            guard count <= bytes.distance(from: cursor, to: bytes.endIndex) else {
                throw HomebrewContainmentCoordinatorError.invalidState
            }
            let end = bytes.index(cursor, offsetBy: count)
            defer { cursor = end }
            return Data(bytes[cursor ..< end])
        }
        guard try frame() == Data("brewmdm.remote-start-recovery-context/v1".utf8) else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        let planBytes = try frame()
        let stateBytes = try frame()
        let expectedPlanDigest = try frame()
        let expectedStateDigest = try frame()
        guard cursor == bytes.endIndex,
              expectedPlanDigest.count == Int(HomebrewContainmentReportV1Limits.digestBytes),
              expectedStateDigest.count == Int(HomebrewContainmentReportV1Limits.digestBytes)
        else { throw HomebrewContainmentCoordinatorError.invalidState }
        let decodedPlan = try Self.decodeCanonicalPlan(planBytes)
        guard try buildHomebrewDependencyPlanBytesV2(
            operation: decodedPlan.operation,
            target: decodedPlan.target,
            references: decodedPlan.references
        ) == planBytes else { throw HomebrewContainmentCoordinatorError.invalidState }
        let decodedState = try HomebrewAuthoritativePackageState(canonicalRecoveryBytes: stateBytes)
        let rebuilt = try Self(plan: decodedPlan, preState: decodedState)
        guard rebuilt.planDigest == expectedPlanDigest,
              rebuilt.preStateDigest == expectedStateDigest,
              try rebuilt.canonicalBytes() == bytes
        else { throw HomebrewContainmentCoordinatorError.invalidState }
        self = rebuilt
    }

    package func canonicalBytes() throws -> Data {
        var output = Data()
        func append(_ frame: Data) throws {
            var count = frame.count
            var encoded = Data(repeating: 0, count: Int(HomebrewContainmentReportV1Limits.frameLengthBytes))
            for index in encoded.indices.reversed() {
                encoded[index] = UInt8(truncatingIfNeeded: count)
                count >>= UInt8.bitWidth
            }
            guard count == 0 else { throw HomebrewContainmentCoordinatorError.invalidState }
            output.append(encoded); output.append(frame)
        }
        try append(Data("brewmdm.remote-start-recovery-context/v1".utf8))
        try append(try buildHomebrewDependencyPlanBytesV2(
            operation: plan.operation, target: plan.target, references: plan.references
        ))
        try append(try preState.canonicalRecoveryBytes())
        try append(planDigest)
        try append(preStateDigest)
        guard UInt64(output.count) <= OperationTransportLimitsV1.messageIngressBytes else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        return output
    }

    private static func decodeCanonicalPlan(_ bytes: Data) throws -> HomebrewDependencyPlanV2 {
        var cursor = bytes.startIndex
        func frame() throws -> Data {
            let width = Int(HomebrewContainmentReportV1Limits.frameLengthBytes)
            guard bytes.distance(from: cursor, to: bytes.endIndex) >= width else {
                throw HomebrewContainmentCoordinatorError.invalidState
            }
            var count = 0
            for _ in 0 ..< width {
                count = (count << UInt8.bitWidth) | Int(bytes[cursor])
                cursor = bytes.index(after: cursor)
            }
            guard count <= bytes.distance(from: cursor, to: bytes.endIndex) else {
                throw HomebrewContainmentCoordinatorError.invalidState
            }
            let end = bytes.index(cursor, offsetBy: count)
            defer { cursor = end }
            return Data(bytes[cursor ..< end])
        }
        guard try frame() == Data(HomebrewDependencyPlanProtocolV1.domain.utf8),
              try frame() == Data([HomebrewDependencyPlanProtocolV1.protocolVersionV2]),
              let operationText = String(data: try frame(), encoding: .utf8),
              let operation = HomebrewPolicyOperationV1(rawValue: operationText),
              let targetKindText = String(data: try frame(), encoding: .utf8),
              let targetKind = HomebrewPackageKindV1(rawValue: targetKindText),
              let targetIdentity = String(data: try frame(), encoding: .utf8)
        else { throw HomebrewContainmentCoordinatorError.invalidState }
        let target = HomebrewPackageReferenceV1(kind: targetKind, identity: targetIdentity)
        var references: [HomebrewPackageReferenceV1] = []
        while cursor != bytes.endIndex {
            guard let kindText = String(data: try frame(), encoding: .utf8),
                  let kind = HomebrewPackageKindV1(rawValue: kindText),
                  let identity = String(data: try frame(), encoding: .utf8)
            else { throw HomebrewContainmentCoordinatorError.invalidState }
            references.append(HomebrewPackageReferenceV1(kind: kind, identity: identity))
        }
        guard try buildHomebrewDependencyPlanBytesV2(
            operation: operation, target: target, references: references
        ) == bytes else { throw HomebrewContainmentCoordinatorError.invalidState }
        return HomebrewDependencyPlanV2(
            operation: operation, target: target, references: references
        )
    }
}

package protocol HomebrewDependencyPlanPredicting: Sendable {
    func predict(
        operation: HomebrewPolicyOperationV1,
        target: HomebrewPackageReferenceV1
    ) async throws -> HomebrewDependencyPlanV2
}

package protocol HomebrewAuthoritativeStateCollecting: Sendable {
    func collect() async throws -> HomebrewAuthoritativePackageState
}

package protocol HomebrewFixedOperationExecuting: Sendable {
    func execute(
        operation: HomebrewPolicyOperationV1,
        target: HomebrewPackageReferenceV1
    ) async throws
    func execute(
        operation: HomebrewPolicyOperationV1,
        target: HomebrewPackageReferenceV1,
        caskUpgradePolicy: HomebrewCaskUpgradePolicyV1?
    ) async throws
}

extension HomebrewFixedOperationExecuting {
    package func execute(
        operation: HomebrewPolicyOperationV1,
        target: HomebrewPackageReferenceV1,
        caskUpgradePolicy: HomebrewCaskUpgradePolicyV1?
    ) async throws {
        guard caskUpgradePolicy == nil else {
            // A legacy implementation cannot safely receive a cask policy:
            // delegating here would silently discard the wire instruction.
            throw HomebrewMutationProcessError.unsupportedOperation
        }
        guard !(operation == .upgrade && target.kind == .cask) else {
            throw HomebrewMutationProcessError.unsupportedOperation
        }
        try await execute(operation: operation, target: target)
    }
}

package protocol HomebrewEndpointSecretProviding: Sendable {
    func stage(
        for operation: HomebrewContainmentRemoteOperation
    ) async throws -> HomebrewEndpointSecretContext
}

package protocol HomebrewCandidateLicenceEvidenceReporting: Sendable {
    func submit(_ evidence: InstallCandidateLicenceEvidenceV1) async throws
}

package struct NoCandidateLicenceEvidenceReporter:
    HomebrewCandidateLicenceEvidenceReporting
{
    package func submit(_: InstallCandidateLicenceEvidenceV1) async throws {}
}

package struct NoHomebrewEndpointSecrets: HomebrewEndpointSecretProviding {
    package func stage(
        for _: HomebrewContainmentRemoteOperation
    ) async throws -> HomebrewEndpointSecretContext { .empty }
}

package protocol HomebrewContainmentReportSinking: Sendable {
    func submit(_ report: HomebrewContainmentReportV1) async throws
}

package struct HomebrewContainmentReportSink: HomebrewContainmentReportSinking,
    Sendable
{
    private let submitReport: @Sendable (HomebrewContainmentReportV1) async throws -> Void

    package init(
        submit: @escaping @Sendable (HomebrewContainmentReportV1) async throws -> Void
    ) {
        submitReport = submit
    }

    package func submit(_ report: HomebrewContainmentReportV1) async throws {
        try await submitReport(report)
    }
}

package protocol HomebrewPolicyEnforcementContextProviding: Sendable {
    func enforcementContext() async throws -> PolicyEnforcementContext
}

package struct HomebrewPolicyEnforcementContextProvider:
    HomebrewPolicyEnforcementContextProviding, Sendable
{
    private let provide: @Sendable () async throws -> PolicyEnforcementContext

    package init(
        provide: @escaping @Sendable () async throws -> PolicyEnforcementContext
    ) {
        self.provide = provide
    }

    package func enforcementContext() async throws -> PolicyEnforcementContext {
        try await provide()
    }
}

package struct HomebrewContainmentExecutionResult: Equatable, Sendable {
    package let outcome: HomebrewContainmentOutcomeV1
    package let report: HomebrewContainmentReportV1?
    package let reportDeliveryPending: Bool

    package init(
        outcome: HomebrewContainmentOutcomeV1,
        report: HomebrewContainmentReportV1?,
        reportDeliveryPending: Bool = false
    ) {
        self.outcome = outcome
        self.report = report
        self.reportDeliveryPending = reportDeliveryPending
    }
}

package enum HomebrewContainmentOperation: Equatable, Sendable {
    case install
    case upgrade
    case uninstall

    fileprivate var protocolOperation: HomebrewPolicyOperationV1 {
        switch self {
        case .install: .install
        case .upgrade: .upgrade
        case .uninstall: .uninstall
        }
    }
}

package enum HomebrewContainmentCoordinatorError: Error, Equatable, Sendable {
    case invalidState
    case operationInProgress
}

package actor HomebrewContainmentCoordinator:
    HomebrewContainmentScheduledOperationRunning
{
    private var isOperationInProgress = false
    private var activeRemoteOperation: HomebrewContainmentRemoteOperation?
    private var activeRemoteCommitter: (any HomebrewContainmentRemoteExecutionCommitting)?
    private var activeRemoteOutputCapture: HomebrewOperationOutputCapture?
    private var isRemoteStartAccepted = false
    private let policyProvider: any HomebrewPolicyEnforcementContextProviding
    private let predictor: any HomebrewDependencyPlanPredicting
    private let stateCollector: any HomebrewAuthoritativeStateCollecting
    private let executor: any HomebrewFixedOperationExecuting
    private let tapExecutor: TapOperationExecutor?
    private let reportSink: any HomebrewContainmentReportSinking
    private let reportLatch: any HomebrewContainmentReportLatching
    private let endpointSecrets: any HomebrewEndpointSecretProviding
    private let licenceEvidenceCollector: HomebrewInstallCandidateLicenceEvidenceCollector?
    private let licenceEvidenceReporter: any HomebrewCandidateLicenceEvidenceReporting

    package init(
        policyProvider: any HomebrewPolicyEnforcementContextProviding,
        predictor: any HomebrewDependencyPlanPredicting,
        stateCollector: any HomebrewAuthoritativeStateCollecting,
        executor: any HomebrewFixedOperationExecuting,
        tapExecutor: TapOperationExecutor? = nil,
        reportSink: any HomebrewContainmentReportSinking,
        endpointSecrets: any HomebrewEndpointSecretProviding = NoHomebrewEndpointSecrets(),
        licenceEvidenceCollector: HomebrewInstallCandidateLicenceEvidenceCollector? = nil,
        licenceEvidenceReporter: any HomebrewCandidateLicenceEvidenceReporting =
            NoCandidateLicenceEvidenceReporter(),
        reportLatch: any HomebrewContainmentReportLatching =
            VolatileHomebrewContainmentReportLatch()
    ) {
        self.policyProvider = policyProvider
        self.predictor = predictor
        self.stateCollector = stateCollector
        self.executor = executor
        self.tapExecutor = tapExecutor
        self.reportSink = reportSink
        self.endpointSecrets = endpointSecrets
        self.licenceEvidenceCollector = licenceEvidenceCollector
        self.licenceEvidenceReporter = licenceEvidenceReporter
        self.reportLatch = reportLatch
    }

    // The tap branch is local to the agent but deliberately lives in this
    // coordinator: it shares the same sole-operation gate, current-policy
    // recheck, authoritative-state collection and report latch as package
    // mutations.  No caller receives a direct Homebrew launch capability.
    package func prepareTapOperation(_ offer: TapOperationOfferV1) async throws -> Data {
        guard !isOperationInProgress else { throw HomebrewContainmentCoordinatorError.operationInProgress }
        let policy = try await policyProvider.enforcementContext()
        guard policy.effectiveRevision == offer.policyIdentity.effectiveRevision,
              policy.authenticatedEnvelopeDigest == offer.policyIdentity.authenticatedEnvelopeDigest,
              policy.evaluator.allowsTap(offer.tap.name)
        else { throw HomebrewContainmentCoordinatorError.invalidState }
        return try await stateCollector.collect().digest
    }

    package func reserveTapUnknownReport(
        for offer: TapOperationOfferV1,
        recorder: any TapAttemptEventRecording = NoTapAttemptEventRecorder()
    ) async throws -> Data {
        _ = try await prepareTapOperation(offer)
        let policy = try await policyProvider.enforcementContext()
        let preState = try await stateCollector.collect()
        let report = try makeTapReport(
            offer: offer, policy: policy, preState: preState, postState: nil,
            outcome: .containmentUnknown
        )
        try reconcileTapReport(report, offer: offer, recorder: recorder)
        return try canonicalTapReportBytes(report)
    }

    package func reserveTapPreStateChangedReport(
        for offer: TapOperationOfferV1, savedPreState: Data, fixedPlanBytes: Data,
        recorder: any TapAttemptEventRecording = NoTapAttemptEventRecorder()
    ) async throws -> Data {
        guard !isOperationInProgress else { throw HomebrewContainmentCoordinatorError.operationInProgress }
        let policy = try await policyProvider.enforcementContext()
        guard policy.effectiveRevision == offer.policyIdentity.effectiveRevision,
              policy.authenticatedEnvelopeDigest == offer.policyIdentity.authenticatedEnvelopeDigest
        else { throw HomebrewContainmentCoordinatorError.invalidState }
        let report = HomebrewContainmentReportV1(
            executionId: offer.operationId, containmentOperation: .tapAdd,
            containmentTarget: .init(kind: .tap, identity: offer.tap.name),
            effectiveRevision: policy.effectiveRevision,
            authenticatedEnvelopeDigest: policy.authenticatedEnvelopeDigest,
            planDigest: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(SHA256.hash(data: fixedPlanBytes))),
            preStateDigest: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(savedPreState),
            postStateDigest: nil, outcome: .preStateChanged, unexpectedChanges: []
        )
        try reconcileTapReport(report, offer: offer, recorder: recorder)
        return try canonicalTapReportBytes(report)
    }

    package func executeTapOperation(
        _ offer: TapOperationOfferV1, acceptedStartPreState: Data, fixedPlanBytes: Data,
        recorder: any TapAttemptEventRecording = NoTapAttemptEventRecorder(),
        finalTargetBindingProvider: any HomebrewContainmentRemoteTargetBindingProviding
    ) async throws -> Data {
        guard !isOperationInProgress else { throw HomebrewContainmentCoordinatorError.operationInProgress }
        guard let tapExecutor else { throw HomebrewContainmentCoordinatorError.invalidState }
        isOperationInProgress = true
        defer { isOperationInProgress = false }
        try await prepareTapOperationWhileHeld(offer)
        let policy = try await policyProvider.enforcementContext()
        let preState = try await stateCollector.collect()
        guard preState.digest == acceptedStartPreState else {
            let report = try makeTapPreStateChangedReport(
                offer: offer, policy: policy, acceptedStartPreState: acceptedStartPreState,
                fixedPlanBytes: fixedPlanBytes
            )
            try reconcileTapReport(report, offer: offer, recorder: recorder)
            return try canonicalTapReportBytes(report)
        }

        let finalTargetMatches: Bool
        do {
            let binding = try await finalTargetBindingProvider.currentTargetBinding()
            finalTargetMatches = binding.endpointID == offer.targetBinding.endpointId
                && binding.deviceKeyID == offer.targetBinding.deviceKeyId
                && binding.deviceKeyFingerprint == offer.targetBinding.deviceKeyFingerprint
                && binding.authorityVersion == offer.targetBinding.authorityVersion
        } catch {
            finalTargetMatches = false
        }
        let finalPolicy: PolicyEnforcementContext?
        do {
            finalPolicy = try await policyProvider.enforcementContext()
        } catch {
            finalPolicy = nil
        }
        guard let finalPolicy,
              finalPolicy.effectiveRevision == offer.policyIdentity.effectiveRevision,
              finalPolicy.authenticatedEnvelopeDigest
                == offer.policyIdentity.authenticatedEnvelopeDigest,
              finalPolicy.evaluator.allowsTap(offer.tap.name)
        else {
            return try retainTapLaunchRefusal(
                offer: offer, acceptedStartPreState: acceptedStartPreState,
                fixedPlanBytes: fixedPlanBytes, outcome: .policyUnavailableOrCorrupt,
                recorder: recorder
            )
        }
        guard finalTargetMatches else {
            return try retainTapLaunchRefusal(
                offer: offer, acceptedStartPreState: acceptedStartPreState,
                fixedPlanBytes: fixedPlanBytes, outcome: .targetDenied,
                recorder: recorder
            )
        }
        let succeeded: Bool
        do {
            try await tapExecutor.execute(name: offer.tap.name, remote: offer.tap.gitRemoteURL)
            succeeded = true
        } catch {
            succeeded = false
        }
        let postState = try? await stateCollector.collect()
        let report = try makeTapReport(
            offer: offer, policy: finalPolicy, preState: preState, postState: postState,
            outcome: succeeded ? .executedContained : .executionFailedContained
        )
        try reconcileTapReport(report, offer: offer, recorder: recorder)
        return try canonicalTapReportBytes(report)
    }

    private func retainTapLaunchRefusal(
        offer: TapOperationOfferV1, acceptedStartPreState: Data, fixedPlanBytes: Data,
        outcome: HomebrewContainmentOutcomeV1, recorder: any TapAttemptEventRecording
    ) throws -> Data {
        let report = HomebrewContainmentReportV1(
            executionId: offer.operationId, containmentOperation: .tapAdd,
            containmentTarget: .init(kind: .tap, identity: offer.tap.name),
            effectiveRevision: offer.policyIdentity.effectiveRevision,
            authenticatedEnvelopeDigest: offer.policyIdentity.authenticatedEnvelopeDigest,
            planDigest: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
                Data(SHA256.hash(data: fixedPlanBytes))
            ),
            preStateDigest: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
                acceptedStartPreState
            ),
            postStateDigest: nil, outcome: outcome, unexpectedChanges: []
        )
        _ = try buildHomebrewContainmentReportBytesV1(report)
        try reconcileTapReport(report, offer: offer, recorder: recorder)
        return try canonicalTapReportBytes(report)
    }

    package func recoverTapOperation(
        _ offer: TapOperationOfferV1, reservedUnknownReport: Data
    ) async throws -> Data {
        guard !isOperationInProgress else { throw HomebrewContainmentCoordinatorError.operationInProgress }
        // The state collection is intentional: recovery must observe current
        // authority/state, yet it never converts that observation into retry.
        _ = try await prepareTapOperation(offer)
        _ = try await stateCollector.collect()
        let reserved = try decodeHomebrewContainmentReportV1(reservedUnknownReport)
        guard reserved.outcome == .containmentUnknown else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        guard let pending = try reportLatch.pendingReport() else {
            return reservedUnknownReport
        }
        guard pending.executionId == reserved.executionId,
              pending.operation == reserved.operation,
              pending.target == reserved.target,
              pending.effectiveRevision == reserved.effectiveRevision,
              pending.authenticatedEnvelopeDigest == reserved.authenticatedEnvelopeDigest,
              pending.planDigest == reserved.planDigest,
              pending.preStateDigest == reserved.preStateDigest
        else { throw HomebrewContainmentCoordinatorError.invalidState }
        return try canonicalTapReportBytes(pending)
    }

    package func deliverTapReport(
        _ bytes: Data, offer: TapOperationOfferV1, recorder: any TapAttemptEventRecording
    ) async throws {
        let report = try decodeHomebrewContainmentReportV1(bytes)
        try await reportSink.submit(report)
        if let pending = try reportLatch.pendingReport() {
            guard pending == report else { throw HomebrewContainmentCoordinatorError.invalidState }
            try recorder.record(operationID: offer.operationId, deliveryAttemptID: offer.deliveryAttemptId,
                                boundary: .latchClear, phase: .will)
            try reportLatch.clear(report)
            try recorder.record(operationID: offer.operationId, deliveryAttemptID: offer.deliveryAttemptId,
                                boundary: .latchClear, phase: .did)
        }
    }

    private func retainTapReport(
        _ report: HomebrewContainmentReportV1, offer: TapOperationOfferV1,
        recorder: any TapAttemptEventRecording
    ) throws {
        try recorder.record(
            operationID: offer.operationId, deliveryAttemptID: offer.deliveryAttemptId,
            boundary: .latchRetain, phase: .will
        )
        try reportLatch.retain(report)
        try recorder.record(
            operationID: offer.operationId, deliveryAttemptID: offer.deliveryAttemptId,
            boundary: .latchRetain, phase: .did
        )
    }

    private func reconcileTapReport(
        _ report: HomebrewContainmentReportV1, offer: TapOperationOfferV1,
        recorder: any TapAttemptEventRecording
    ) throws {
        if let pending = try reportLatch.pendingReport(), pending != report {
            try recorder.record(
                operationID: offer.operationId, deliveryAttemptID: offer.deliveryAttemptId,
                boundary: .latchReplace, phase: .will
            )
            try reportLatch.replace(pending, with: report)
            try recorder.record(
                operationID: offer.operationId, deliveryAttemptID: offer.deliveryAttemptId,
                boundary: .latchReplace, phase: .did
            )
        } else if try reportLatch.pendingReport() == nil {
            try retainTapReport(report, offer: offer, recorder: recorder)
        }
    }

    private func prepareTapOperationWhileHeld(_ offer: TapOperationOfferV1) async throws {
        let policy = try await policyProvider.enforcementContext()
        guard policy.effectiveRevision == offer.policyIdentity.effectiveRevision,
              policy.authenticatedEnvelopeDigest == offer.policyIdentity.authenticatedEnvelopeDigest,
              policy.evaluator.allowsTap(offer.tap.name)
        else { throw HomebrewContainmentCoordinatorError.invalidState }
        _ = try await stateCollector.collect()
    }

    private func makeTapReport(
        offer: TapOperationOfferV1, policy: PolicyEnforcementContext,
        preState: HomebrewAuthoritativePackageState,
        postState: HomebrewAuthoritativePackageState?, outcome: HomebrewContainmentOutcomeV1
    ) throws -> HomebrewContainmentReportV1 {
        let planDigest = try hashHomebrewDependencyPlanV3(
            operation: .tapAdd, target: .init(kind: .tap, identity: offer.tap.name), references: []
        )
        let report = HomebrewContainmentReportV1(
            executionId: offer.operationId, containmentOperation: .tapAdd,
            containmentTarget: .init(kind: .tap, identity: offer.tap.name),
            effectiveRevision: policy.effectiveRevision,
            authenticatedEnvelopeDigest: policy.authenticatedEnvelopeDigest,
            planDigest: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(planDigest),
            preStateDigest: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(preState.digest),
            postStateDigest: outcome == .containmentUnknown ? nil : postState.map {
                DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL($0.digest)
            }, outcome: outcome, unexpectedChanges: []
        )
        _ = try buildHomebrewContainmentReportBytesV1(report)
        return report
    }

    private func makeTapPreStateChangedReport(
        offer: TapOperationOfferV1, policy: PolicyEnforcementContext,
        acceptedStartPreState: Data, fixedPlanBytes: Data
    ) throws -> HomebrewContainmentReportV1 {
        let report = HomebrewContainmentReportV1(
            executionId: offer.operationId, containmentOperation: .tapAdd,
            containmentTarget: .init(kind: .tap, identity: offer.tap.name),
            effectiveRevision: policy.effectiveRevision,
            authenticatedEnvelopeDigest: policy.authenticatedEnvelopeDigest,
            planDigest: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
                Data(SHA256.hash(data: fixedPlanBytes))
            ),
            preStateDigest: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(acceptedStartPreState),
            postStateDigest: nil, outcome: .preStateChanged, unexpectedChanges: []
        )
        _ = try buildHomebrewContainmentReportBytesV1(report)
        return report
    }

    private func canonicalTapReportBytes(_ report: HomebrewContainmentReportV1) throws -> Data {
        try encodeHomebrewContainmentReportTransportV1(report)
    }

    package func execute(
        executionID: UUID,
        operation requestedOperation: HomebrewContainmentOperation,
        target: HomebrewPackageReferenceV1
    ) async throws -> HomebrewContainmentExecutionResult {
        try await execute(
            executionID: executionID,
            operation: requestedOperation,
            target: target,
            caskUpgradePolicy: nil,
            scheduledReconciliation: false
        )
    }

    package func executeScheduled(
        executionID: UUID,
        operation requestedOperation: HomebrewContainmentOperation,
        target: HomebrewPackageReferenceV1
    ) async throws -> HomebrewContainmentExecutionResult {
        try await execute(
            executionID: executionID,
            operation: requestedOperation,
            target: target,
            caskUpgradePolicy: nil,
            scheduledReconciliation: true
        )
    }

    package func executeRemote(
        _ remoteOperation: HomebrewContainmentRemoteOperation,
        committer: any HomebrewContainmentRemoteExecutionCommitting
    ) async throws -> HomebrewContainmentExecutionResult {
        guard activeRemoteOperation == nil, activeRemoteCommitter == nil else {
            throw HomebrewContainmentCoordinatorError.operationInProgress
        }
        activeRemoteOperation = remoteOperation
        activeRemoteCommitter = committer
        defer {
            activeRemoteOperation = nil
            activeRemoteCommitter = nil
            activeRemoteOutputCapture = nil
            isRemoteStartAccepted = false
        }
        return try await execute(
            executionID: remoteOperation.operationID,
            operation: remoteOperation.operation,
            target: remoteOperation.target,
            caskUpgradePolicy: remoteOperation.caskUpgradePolicy,
            scheduledReconciliation: false
        )
    }

    // A start receipt is irrevocable launch authority for the original live
    // process only. After a crash we classify the saved before/after evidence;
    // we never reconstruct a launch path from it.
    package func recoverRemoteStartAccepted(
        _ remoteOperation: HomebrewContainmentRemoteOperation,
        recoveryContext: HomebrewContainmentRemoteRecoveryContext,
        committer: any HomebrewContainmentRemoteExecutionCommitting
    ) async throws -> HomebrewContainmentExecutionResult {
        guard activeRemoteOperation == nil, activeRemoteCommitter == nil,
              !isOperationInProgress else {
            throw HomebrewContainmentCoordinatorError.operationInProgress
        }
        let computedPlanDigest = try hashHomebrewDependencyPlanV2(
            operation: recoveryContext.plan.operation,
            target: recoveryContext.plan.target,
            references: recoveryContext.plan.references
        )
        guard recoveryContext.plan.operation == remoteOperation.operation.protocolOperation,
              recoveryContext.plan.target == remoteOperation.target,
              recoveryContext.planDigest == computedPlanDigest,
              recoveryContext.preStateDigest == recoveryContext.preState.digest
        else { throw HomebrewContainmentCoordinatorError.invalidState }
        activeRemoteOperation = remoteOperation
        activeRemoteCommitter = committer
        activeRemoteOutputCapture = try await committer.recoverInterruptedOutputCapture()
        isRemoteStartAccepted = true
        isOperationInProgress = true
        defer {
            activeRemoteOperation = nil
            activeRemoteCommitter = nil
            activeRemoteOutputCapture = nil
            isRemoteStartAccepted = false
            isOperationInProgress = false
        }

        let policy: PolicyEnforcementContext
        do {
            policy = try await policyProvider.enforcementContext()
        } catch {
            return try await persistRemoteTerminalFailure(.policyUnavailableOrChanged)
        }
        guard remotePolicyMatches(policy) else {
            return try await persistRemoteTerminalFailure(.policyUnavailableOrChanged)
        }
        let currentState: HomebrewAuthoritativePackageState
        do {
            currentState = try await stateCollector.collect()
        } catch {
            return try await persistRemoteTerminalFailure(.authoritativeStateUnavailable)
        }
        let changes: [HomebrewStateChange]
        do {
            changes = try Self.diff(preState: recoveryContext.preState, postState: currentState)
        } catch {
            return try await persistRemoteTerminalFailure(.authoritativeStateUnavailable)
        }
        let predicted = Set(recoveryContext.plan.references.map(StateKey.init))
        let unexpected = changes.compactMap { change -> HomebrewContainmentChangeV1? in
            guard !predicted.contains(StateKey(change.reference)) else { return nil }
            return HomebrewContainmentChangeV1(
                reference: change.reference,
                change: change.change,
                admission: admission(for: change.reference, using: policy) == .admitted
                    ? .admitted : .denied
            )
        }
        guard UInt64(unexpected.count) <= HomebrewContainmentReportV1Limits.unexpectedChanges else {
            return try await persistRemoteTerminalFailure(.authoritativeStateUnavailable)
        }
        // This calls the same report/latch/result ordering used after a live
        // execution, but intentionally records unknown: state alone cannot
        // prove whether the interrupted process completed.
        return try await record(
            outcome: .containmentUnknown,
            executionID: remoteOperation.operationID,
            operation: recoveryContext.plan.operation,
            target: remoteOperation.target,
            policy: policy,
            planDigest: recoveryContext.planDigest,
            preState: recoveryContext.preState,
            postState: currentState,
            unexpectedChanges: unexpected
        )
    }

    private func execute(
        executionID: UUID,
        operation requestedOperation: HomebrewContainmentOperation,
        target: HomebrewPackageReferenceV1,
        caskUpgradePolicy: HomebrewCaskUpgradePolicyV1?,
        scheduledReconciliation: Bool
    ) async throws -> HomebrewContainmentExecutionResult {
        guard !isOperationInProgress else {
            throw HomebrewContainmentCoordinatorError.operationInProgress
        }
        isOperationInProgress = true
        defer { isOperationInProgress = false }

        if let pendingResult = try await flushPendingReportWithoutLease() {
            return pendingResult
        }

        let operation = requestedOperation.protocolOperation
        var policy: PolicyEnforcementContext
        do {
            policy = try await policyProvider.enforcementContext()
        } catch {
            if activeRemoteOperation != nil {
                return try await persistRemotePrelaunchFailure(
                    .policyUnavailableOrChanged,
                    outcome: .policyUnavailableOrCorrupt
                )
            }
            return HomebrewContainmentExecutionResult(
                outcome: .policyUnavailableOrCorrupt,
                report: nil
            )
        }
        guard remotePolicyMatches(policy) else {
            return try await persistRemotePrelaunchFailure(
                .policyUnavailableOrChanged,
                outcome: .policyUnavailableOrCorrupt
            )
        }
        let preState: HomebrewAuthoritativePackageState
        do {
            preState = try await stateCollector.collect()
        } catch {
            if activeRemoteOperation != nil {
                return try await persistRemotePrelaunchFailure(
                    .authoritativeStateUnavailable,
                    outcome: .containmentUnknown
                )
            }
            throw error
        }

        let targetOnlyReferences = try canonicalizeHomebrewPackageReferencesV1([target])
        let targetOnlyPlanDigest = try hashHomebrewDependencyPlanV2(
            operation: operation,
            target: target,
            references: targetOnlyReferences
        )
        let authorized: Bool
        if scheduledReconciliation {
            authorized = scheduledOperationIsAuthorized(
                requestedOperation,
                target: target,
                policy: policy,
                state: preState
            )
        } else {
            authorized = operationIsAuthorized(
                requestedOperation,
                target: target,
                caskUpgradePolicy: caskUpgradePolicy,
                policy: policy,
                state: preState
            )
        }
        guard authorized else {
            return try await record(
                outcome: .targetDenied,
                executionID: executionID,
                operation: operation,
                target: target,
                policy: policy,
                planDigest: targetOnlyPlanDigest,
                preState: preState
            )
        }

        let plan: HomebrewDependencyPlanV2
        do {
            let predicted = try await predictor.predict(operation: operation, target: target)
            let canonical = try canonicalizeHomebrewPackageReferencesV1(predicted.references)
            guard predicted.operation == operation,
                  predicted.target == target,
                  predicted.references == canonical
            else {
                return try await record(
                    outcome: .predictionUnavailableOrAmbiguous,
                    executionID: executionID,
                    operation: operation,
                    target: target,
                    policy: policy,
                    planDigest: targetOnlyPlanDigest,
                    preState: preState
                )
            }
            _ = try buildHomebrewDependencyPlanBytesV2(
                operation: predicted.operation,
                target: predicted.target,
                references: predicted.references
            )
            plan = predicted
        } catch {
            return try await record(
                outcome: .predictionUnavailableOrAmbiguous,
                executionID: executionID,
                operation: operation,
                target: target,
                policy: policy,
                planDigest: targetOnlyPlanDigest,
                preState: preState
            )
        }

        let planDigest = try hashHomebrewDependencyPlanV2(
            operation: plan.operation,
            target: plan.target,
            references: plan.references
        )
        guard planIsAuthorized(
            plan,
            requestedOperation: requestedOperation,
            policy: policy,
            state: preState,
            scheduledReconciliation: scheduledReconciliation
        ) else {
            return try await record(
                outcome: .predictedMemberDenied,
                executionID: executionID,
                operation: operation,
                target: target,
                policy: policy,
                planDigest: planDigest,
                preState: preState
            )
        }

        let immediatePreState: HomebrewAuthoritativePackageState
        do {
            immediatePreState = try await stateCollector.collect()
        } catch {
            if activeRemoteOperation != nil {
                return try await persistRemotePrelaunchFailure(
                    .authoritativeStateUnavailable,
                    outcome: .containmentUnknown
                )
            }
            throw error
        }
        guard immediatePreState == preState else {
            return try await record(
                outcome: .preStateChanged,
                executionID: executionID,
                operation: operation,
                target: target,
                policy: policy,
                planDigest: planDigest,
                preState: preState
            )
        }

        do {
            policy = try await policyProvider.enforcementContext()
        } catch {
            if activeRemoteOperation != nil {
                return try await persistRemotePrelaunchFailure(
                    .policyUnavailableOrChanged,
                    outcome: .policyUnavailableOrCorrupt
                )
            }
            return HomebrewContainmentExecutionResult(
                outcome: .policyUnavailableOrCorrupt,
                report: nil
            )
        }
        guard remotePolicyMatches(policy) else {
            return try await persistRemotePrelaunchFailure(
                .policyUnavailableOrChanged,
                outcome: .policyUnavailableOrCorrupt
            )
        }
        guard planIsAuthorized(
            plan,
            requestedOperation: requestedOperation,
            policy: policy,
            state: immediatePreState,
            scheduledReconciliation: scheduledReconciliation
        ) else {
            return try await record(
                outcome: .predictedMemberDenied,
                executionID: executionID,
                operation: operation,
                target: target,
                policy: policy,
                planDigest: planDigest,
                preState: preState
            )
        }

        if scheduledReconciliation,
           (operation == .install || operation == .upgrade),
           policy.evaluator.requiresCandidateLicenceEvidence
        {
            guard let licenceEvidenceCollector,
                  let evidence = try? await licenceEvidenceCollector.collect(
                    candidate: target,
                    closure: plan.references
                  )
            else {
                return try await record(
                    outcome: .containmentUnknown,
                    executionID: executionID,
                    operation: operation,
                    target: target,
                    policy: policy,
                    planDigest: planDigest,
                    preState: preState
                )
            }
            let evaluation = policy.evaluator.evaluateCandidate(evidence)
            try? await licenceEvidenceReporter.submit(evidence)
            guard !evaluation.blocksAdmission else {
                return try await record(
                    outcome: .predictedMemberDenied,
                    executionID: executionID,
                    operation: operation,
                    target: target,
                    policy: policy,
                    planDigest: planDigest,
                    preState: preState
                )
            }
        }

        if let remoteOperation = activeRemoteOperation,
           let activeRemoteCommitter
        {
            try await activeRemoteCommitter.acceptStart(
                HomebrewContainmentRemoteStartContext(
                    operationID: remoteOperation.operationID,
                    deliveryAttemptID: remoteOperation.deliveryAttemptID,
                    canonicalOfferDigest: remoteOperation.canonicalOfferDigest,
                    operation: remoteOperation.operation,
                    target: remoteOperation.target,
                    policyIdentity: HomebrewContainmentRemotePolicyIdentity(policy),
                    preStateDigest: immediatePreState.digest,
                    recoveryContext: try HomebrewContainmentRemoteRecoveryContext(
                        plan: plan,
                        preState: immediatePreState
                    )
                )
            )
            isRemoteStartAccepted = true
            let postStartState: HomebrewAuthoritativePackageState
            do {
                postStartState = try await stateCollector.collect()
            } catch {
                return try await persistRemoteTerminalFailure(
                    .authoritativeStateUnavailable
                )
            }
            guard postStartState == immediatePreState else {
                return try await record(
                    outcome: .preStateChanged,
                    executionID: executionID,
                    operation: operation,
                    target: target,
                    policy: policy,
                    planDigest: planDigest,
                    preState: preState
                )
            }
            do {
                policy = try await policyProvider.enforcementContext()
            } catch {
                return try await persistRemoteTerminalFailure(
                    .policyUnavailableOrChanged
                )
            }
            guard remotePolicyMatches(policy), planIsAuthorized(
                plan,
                requestedOperation: requestedOperation,
                policy: policy,
                state: postStartState,
                scheduledReconciliation: false
            ) else {
                return try await record(
                    outcome: .predictedMemberDenied,
                    executionID: executionID,
                    operation: operation,
                    target: target,
                    policy: policy,
                    planDigest: planDigest,
                    preState: preState
                )
            }
            do {
                let launchAuthority = try await activeRemoteCommitter.journalAuthority(
                    for: remoteOperation.operationID
                )
                guard launchAuthority.operationID == remoteOperation.operationID,
                      launchAuthority.deliveryAttemptID
                        == remoteOperation.deliveryAttemptID,
                      launchAuthority.canonicalOfferDigest
                        == remoteOperation.canonicalOfferDigest,
                      launchAuthority.phase == .startAccepted
                else {
                    return try await persistRemoteTerminalFailure(
                        .authoritativeStateUnavailable
                    )
                }
            } catch HomebrewContainmentRemoteOperationError.targetAuthorityChanged {
                return HomebrewContainmentExecutionResult(
                    outcome: .targetDenied,
                    report: nil
                )
            } catch {
                return try await persistRemoteTerminalFailure(
                    .authoritativeStateUnavailable
                )
            }
        }

        let reservedReport: HomebrewContainmentReportV1
        do {
            reservedReport = try makeReport(
                outcome: .containmentUnknown,
                executionID: executionID,
                operation: operation,
                target: target,
                policy: policy,
                planDigest: planDigest,
                preState: preState
            )
            try reportLatch.retain(reservedReport)
        } catch {
            if isRemoteStartAccepted {
                return try await persistRemoteTerminalFailure(
                    .reportConstructionOrReservationUnavailable
                )
            }
            throw error
        }

        let executionSucceeded: Bool
        if let activeRemoteCommitter,
           let captureExecutor = executor as? any HomebrewFixedOperationOutputCapturing
        {
            // The start receipt authorizes only this exact launch. Re-read both
            // authority inputs at the last reversible point; the report is
            // already latched, so any rejection below must take the durable
            // report/result path rather than strand that latch behind a
            // post-start failure record.
            let launchState: HomebrewAuthoritativePackageState
            do {
                launchState = try await stateCollector.collect()
            } catch {
                return try await record(
                    outcome: .containmentUnknown,
                    executionID: executionID,
                    operation: operation,
                    target: target,
                    policy: policy,
                    planDigest: planDigest,
                    preState: preState,
                    reservedReport: reservedReport
                )
            }
            guard launchState == preState else {
                return try await record(
                    outcome: .containmentUnknown,
                    executionID: executionID,
                    operation: operation,
                    target: target,
                    policy: policy,
                    planDigest: planDigest,
                    preState: preState,
                    reservedReport: reservedReport
                )
            }
            let launchPolicy: PolicyEnforcementContext
            do {
                launchPolicy = try await policyProvider.enforcementContext()
            } catch {
                return try await record(
                    outcome: .containmentUnknown,
                    executionID: executionID,
                    operation: operation,
                    target: target,
                    policy: policy,
                    planDigest: planDigest,
                    preState: preState,
                    reservedReport: reservedReport
                )
            }
            let launchPlan: HomebrewDependencyPlanV2
            do {
                launchPlan = try await predictor.predict(operation: operation, target: target)
            } catch {
                return try await record(
                    outcome: .containmentUnknown,
                    executionID: executionID,
                    operation: operation,
                    target: target,
                    policy: policy,
                    planDigest: planDigest,
                    preState: preState,
                    reservedReport: reservedReport
                )
            }
            guard launchPlan == plan,
                  remotePolicyMatches(launchPolicy),
                  planIsAuthorized(
                    launchPlan,
                    requestedOperation: requestedOperation,
                    policy: launchPolicy,
                    state: launchState,
                    scheduledReconciliation: false
                  )
            else {
                return try await record(
                    outcome: .containmentUnknown,
                    executionID: executionID,
                    operation: operation,
                    target: target,
                    policy: policy,
                    planDigest: planDigest,
                    preState: preState,
                    reservedReport: reservedReport
                )
            }
            policy = launchPolicy
            if (operation == .install || operation == .upgrade),
               launchPolicy.evaluator.requiresCandidateLicenceEvidence
            {
                guard let licenceEvidenceCollector,
                      let evidence = try? await licenceEvidenceCollector.collect(
                        candidate: target,
                        closure: launchPlan.references
                      )
                else {
                    return try await record(
                        outcome: .containmentUnknown,
                        executionID: executionID,
                        operation: operation,
                        target: target,
                        policy: policy,
                        planDigest: planDigest,
                        preState: preState,
                        reservedReport: reservedReport
                    )
                }
                let evaluation = launchPolicy.evaluator.evaluateCandidate(evidence)
                try? await licenceEvidenceReporter.submit(evidence)
                guard !evaluation.blocksAdmission else {
                    return try await record(
                        outcome: .predictedMemberDenied,
                        executionID: executionID,
                        operation: operation,
                        target: target,
                        policy: policy,
                        planDigest: planDigest,
                        preState: preState,
                        reservedReport: reservedReport
                    )
                }
            }
            let secretContext: HomebrewEndpointSecretContext
            if let remoteOperation = activeRemoteOperation {
                do {
                    secretContext = try await endpointSecrets.stage(for: remoteOperation)
                } catch {
                    return try await record(
                        outcome: .containmentUnknown,
                        executionID: executionID,
                        operation: operation,
                        target: target,
                        policy: policy,
                        planDigest: planDigest,
                        preState: preState,
                        reservedReport: reservedReport
                    )
                }
            } else {
                secretContext = .empty
            }
            // This is the irreversible boundary: the journal marker is fsynced
            // before the child can emit output, and capture returns a safe
            // terminal summary even for cancellation, timeout, or I/O failure.
            do {
                try await activeRemoteCommitter.beginOutputCapture()
            } catch {
                activeRemoteOutputCapture = try? await activeRemoteCommitter.recoverInterruptedOutputCapture()
                return try await record(
                    outcome: .containmentUnknown,
                    executionID: executionID,
                    operation: operation,
                    target: target,
                    policy: policy,
                    planDigest: planDigest,
                    preState: preState,
                    reservedReport: reservedReport
                )
            }
            let capture = await captureExecutor.executeCapturing(
                operation: operation,
                target: target,
                caskUpgradePolicy: caskUpgradePolicy,
                secretContext: secretContext
            )
            activeRemoteOutputCapture = capture
            executionSucceeded = capture.succeeded
        } else {
        do {
            try await executor.execute(
                operation: operation,
                target: target,
                caskUpgradePolicy: caskUpgradePolicy
            )
            executionSucceeded = true
        } catch {
            executionSucceeded = false
        }
        }

        let postState: HomebrewAuthoritativePackageState
        do {
            postState = try await stateCollector.collect()
        } catch {
            return try await record(
                outcome: .containmentUnknown,
                executionID: executionID,
                operation: operation,
                target: target,
                policy: policy,
                planDigest: planDigest,
                preState: preState,
                reservedReport: reservedReport
            )
        }

        let actualChanges: [HomebrewStateChange]
        do {
            actualChanges = try Self.diff(preState: preState, postState: postState)
        } catch {
            return try await record(
                outcome: .containmentUnknown,
                executionID: executionID,
                operation: operation,
                target: target,
                policy: policy,
                planDigest: planDigest,
                preState: preState,
                postState: postState,
                reservedReport: reservedReport
            )
        }
        let predictedKeys = Set(plan.references.map(StateKey.init))
        let evaluatedChanges = actualChanges.map { change in
            HomebrewContainmentChangeV1(
                reference: change.reference,
                change: change.change,
                admission: admission(for: change.reference, using: policy) == .admitted
                    ? .admitted : .denied
            )
        }
        let unexpectedChanges = evaluatedChanges.filter {
            !predictedKeys.contains(StateKey($0.reference))
        }

        guard UInt64(unexpectedChanges.count)
            <= HomebrewContainmentReportV1Limits.unexpectedChanges
        else {
            return try await record(
                outcome: .containmentUnknown,
                executionID: executionID,
                operation: operation,
                target: target,
                policy: policy,
                planDigest: planDigest,
                preState: preState,
                postState: postState,
                reservedReport: reservedReport
            )
        }

        let outcome: HomebrewContainmentOutcomeV1
        let targetPostconditionSatisfied = (!scheduledReconciliation
            && activeRemoteOperation == nil) || Self.targetPostconditionSatisfied(
                operation: operation,
                target: target,
                preState: preState,
                postState: postState,
                caskUpgradePolicy: caskUpgradePolicy
            )
        if unexpectedChanges.contains(where: { $0.admission == .denied }) {
            outcome = .containmentBreach
        } else if executionSucceeded, targetPostconditionSatisfied,
                  !unexpectedChanges.isEmpty
        {
            outcome = .executedWithAdmittedDivergence
        } else if executionSucceeded, targetPostconditionSatisfied {
            outcome = .executedContained
        } else {
            outcome = .executionFailedContained
        }

        return try await record(
            outcome: outcome,
            executionID: executionID,
            operation: operation,
            target: target,
            policy: policy,
            planDigest: planDigest,
            preState: preState,
            postState: postState,
            unexpectedChanges: unexpectedChanges,
            reservedReport: reservedReport
        )
    }

    package func flushPendingReport() async throws -> HomebrewContainmentExecutionResult? {
        guard !isOperationInProgress else {
            throw HomebrewContainmentCoordinatorError.operationInProgress
        }
        isOperationInProgress = true
        defer { isOperationInProgress = false }
        return try await flushPendingReportWithoutLease()
    }

    package func flushPendingReport(
        remoteCommitter: (any HomebrewContainmentRemoteExecutionCommitting)?
    ) async throws -> HomebrewContainmentExecutionResult? {
        guard !isOperationInProgress else {
            throw HomebrewContainmentCoordinatorError.operationInProgress
        }
        isOperationInProgress = true
        defer { isOperationInProgress = false }
        return try await flushPendingReportWithoutLease(
            remoteCommitter: remoteCommitter
        )
    }

    private func flushPendingReportWithoutLease()
        async throws -> HomebrewContainmentExecutionResult?
    {
        try await flushPendingReportWithoutLease(remoteCommitter: nil)
    }

    private func flushPendingReportWithoutLease(
        remoteCommitter: (any HomebrewContainmentRemoteExecutionCommitting)?
    ) async throws -> HomebrewContainmentExecutionResult?
    {
        guard let pendingReport = try reportLatch.pendingReport() else { return nil }
        let pendingResult = HomebrewContainmentExecutionResult(
            outcome: pendingReport.outcome,
            report: pendingReport,
            reportDeliveryPending: true
        )
        // A retained report does not encode whether it came from local/scheduled
        // work or from a remote operation. Without a remote journal witness its
        // provenance is unknown, so submitting and clearing it would be able to
        // bypass the remote result-commit ordering contract.
        guard let remoteCommitter else { return pendingResult }
        do {
            try await reportSink.submit(pendingReport)
            try await remoteCommitter.persistReportDelivery(
                report: pendingReport,
                canonicalDigest: try canonicalHomebrewContainmentReportDigest(
                    pendingReport
                )
            )
            try await remoteCommitter.deliverPendingResult()
        } catch {
            return pendingResult
        }
        try reportLatch.clear(pendingReport)
        return nil
    }

    private func admission(
        for reference: HomebrewPackageReferenceV1,
        using policy: PolicyEnforcementContext
    ) -> PolicyPackageAdmissionV2 {
        let kind: PolicyPackageKindV2
        switch reference.kind {
        case .formula:
            kind = .formula
        case .cask:
            kind = .cask
        }
        return policy.evaluator.admission(
            for: PolicyPackageEvaluationInputV2(
                kind: kind,
                identity: reference.identity,
                isLocalPath: false
            )
        )
    }

    private func operationIsAuthorized(
        _ operation: HomebrewContainmentOperation,
        target: HomebrewPackageReferenceV1,
        caskUpgradePolicy: HomebrewCaskUpgradePolicyV1?,
        policy: PolicyEnforcementContext,
        state: HomebrewAuthoritativePackageState
    ) -> Bool {
        guard admission(for: target, using: policy) == .admitted else {
            return false
        }
        if operation == .upgrade {
            let entry = state.entries.first(where: { $0.reference == target })
            if target.kind == .cask {
                switch caskUpgradePolicy {
                case .skipSelfUpdating:
                    return entry?.isOutdated == true
                case .includeSelfUpdating:
                    return entry?.isOutdatedGreedy == true
                case nil:
                    return false
                }
            }
            return entry?.isOutdated == true
        }
        return true
    }

    private func scheduledOperationIsAuthorized(
        _ operation: HomebrewContainmentOperation,
        target: HomebrewPackageReferenceV1,
        policy: PolicyEnforcementContext,
        state: HomebrewAuthoritativePackageState
    ) -> Bool {
        let formulae = state.entries.compactMap {
            $0.reference.kind == .formula ? $0.reference.identity : nil
        }
        let casks = state.entries.compactMap {
            $0.reference.kind == .cask ? $0.reference.identity : nil
        }
        guard case .evaluated(let evaluation) = policy.evaluator.evaluate(
            PolicyEvaluationInputV2(
                formulae: formulae,
                casks: casks,
                requestedFormulae: [],
                requestedCasks: [],
                containsLocalPathInstall: false
            )
        ) else { return false }
        switch (operation, target.kind) {
        case (.install, .formula):
            return evaluation.missingRequiredFormulae.contains(target.identity)
        case (.install, .cask):
            return false
        case (.upgrade, _):
            return false
        case (.uninstall, .formula):
            return evaluation.prohibitedFormulae.contains(target.identity)
        case (.uninstall, .cask):
            return evaluation.prohibitedCasks.contains(target.identity)
        }
    }

    private func planIsAuthorized(
        _ plan: HomebrewDependencyPlanV2,
        requestedOperation: HomebrewContainmentOperation,
        policy: PolicyEnforcementContext,
        state: HomebrewAuthoritativePackageState,
        scheduledReconciliation: Bool
    ) -> Bool {
        if scheduledReconciliation {
            guard scheduledOperationIsAuthorized(
                requestedOperation,
                target: plan.target,
                policy: policy,
                state: state
            ) else { return false }
            if requestedOperation == .uninstall {
                return plan.references == [plan.target]
            }
        }
        return plan.references.allSatisfy {
            admission(for: $0, using: policy) == .admitted
        }
    }

    private static func targetPostconditionSatisfied(
        operation: HomebrewPolicyOperationV1,
        target: HomebrewPackageReferenceV1,
        preState: HomebrewAuthoritativePackageState,
        postState: HomebrewAuthoritativePackageState,
        caskUpgradePolicy: HomebrewCaskUpgradePolicyV1?
    ) -> Bool {
        let preEntry = preState.entries.first { $0.reference == target }
        let postEntry = postState.entries.first { $0.reference == target }
        switch operation {
        case .install:
            return postEntry != nil
        case .uninstall:
            return postEntry == nil
        case .upgrade:
            guard let preEntry, let postEntry else { return false }
            let ordinaryUpgradeCompleted = preEntry.contentDigest != postEntry.contentDigest
                && preEntry.isOutdated
                && !postEntry.isOutdated
            switch target.kind {
            case .formula:
                return ordinaryUpgradeCompleted
            case .cask:
                switch caskUpgradePolicy {
                case .skipSelfUpdating:
                    return ordinaryUpgradeCompleted
                case .includeSelfUpdating:
                    if preEntry.isOutdated {
                        return ordinaryUpgradeCompleted
                    }
                    return preEntry.isOutdatedGreedy
                case nil:
                    return false
                }
            }
        case .tapAdd:
            return false
        }
    }

    private func record(
        outcome: HomebrewContainmentOutcomeV1,
        executionID: UUID,
        operation: HomebrewPolicyOperationV1,
        target: HomebrewPackageReferenceV1,
        policy: PolicyEnforcementContext,
        planDigest: Data,
        preState: HomebrewAuthoritativePackageState,
        postState: HomebrewAuthoritativePackageState? = nil,
        unexpectedChanges: [HomebrewContainmentChangeV1] = [],
        reservedReport: HomebrewContainmentReportV1? = nil
    ) async throws -> HomebrewContainmentExecutionResult {
        let report: HomebrewContainmentReportV1
        do {
            report = try makeReport(
                outcome: outcome,
                executionID: executionID,
                operation: operation,
                target: target,
                policy: policy,
                planDigest: planDigest,
                preState: preState,
                postState: postState,
                unexpectedChanges: unexpectedChanges
            )
        } catch {
            if isRemoteStartAccepted {
                return try await persistRemoteTerminalFailure(
                    .reportConstructionOrReservationUnavailable
                )
            }
            throw error
        }
        if let reservedReport {
            if report != reservedReport {
                do {
                    try reportLatch.replace(reservedReport, with: report)
                } catch {
                    if isRemoteStartAccepted {
                        _ = try await persistRemoteTerminalFailure(
                            .reportConstructionOrReservationUnavailable
                        )
                    }
                    return HomebrewContainmentExecutionResult(
                        outcome: reservedReport.outcome,
                        report: reservedReport,
                        reportDeliveryPending: true
                    )
                }
            }
        } else {
            do {
                try reportLatch.retain(report)
            } catch {
                if isRemoteStartAccepted {
                    return try await persistRemoteTerminalFailure(
                        .reportConstructionOrReservationUnavailable
                    )
                }
                throw error
            }
        }
        let pendingResult = HomebrewContainmentExecutionResult(
            outcome: outcome,
            report: report,
            reportDeliveryPending: true
        )
        do {
            if let activeRemoteCommitter {
                let canonicalDigest = try canonicalHomebrewContainmentReportDigest(report)
                let sink = reportSink
                let capture = activeRemoteOutputCapture
                // A cancellation after start cannot abandon durable evidence.
                // The detached task is intentionally not a new mutation path:
                // it only finishes the already-authorized report/chunk/result
                // sequence against the same immutable journal record.
                try await Task.detached {
                    try await activeRemoteCommitter.persistTerminalDecision(
                        .report(report, canonicalDigest: canonicalDigest)
                    )
                    try await sink.submit(report)
                    if let capture {
                        try await activeRemoteCommitter.persistOutputCapture(capture)
                        try await activeRemoteCommitter.deliverPendingOutput()
                    }
                    try await activeRemoteCommitter.persistReportDelivery(
                        report: report,
                        canonicalDigest: canonicalDigest
                    )
                    try await activeRemoteCommitter.deliverPendingResult()
                }.value
            } else {
                try await reportSink.submit(report)
            }
        } catch {
            return pendingResult
        }
        try reportLatch.clear(report)
        return HomebrewContainmentExecutionResult(outcome: outcome, report: report)
    }

    private func persistRemoteTerminalFailure(
        _ failure: HomebrewContainmentRemoteTerminalFailure
    ) async throws -> HomebrewContainmentExecutionResult {
        guard let operation = activeRemoteOperation,
              let committer = activeRemoteCommitter
        else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        try await committer.persistTerminalDecision(.failure(
            HomebrewContainmentRemoteTerminalFailureContext(
                operationID: operation.operationID,
                deliveryAttemptID: operation.deliveryAttemptID,
                canonicalOfferDigest: operation.canonicalOfferDigest,
                failure: failure
            )
        ))
        return HomebrewContainmentExecutionResult(
            outcome: .containmentUnknown,
            report: nil
        )
    }

    private func persistRemotePrelaunchFailure(
        _ failure: HomebrewContainmentRemotePrelaunchFailure,
        outcome: HomebrewContainmentOutcomeV1
    ) async throws -> HomebrewContainmentExecutionResult {
        guard let operation = activeRemoteOperation,
              let committer = activeRemoteCommitter
        else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        try await committer.persistPrelaunchFailure(
            HomebrewContainmentRemotePrelaunchFailureContext(
                operationID: operation.operationID,
                deliveryAttemptID: operation.deliveryAttemptID,
                canonicalOfferDigest: operation.canonicalOfferDigest,
                failure: failure
            )
        )
        return HomebrewContainmentExecutionResult(outcome: outcome, report: nil)
    }

    private func remotePolicyMatches(_ policy: PolicyEnforcementContext) -> Bool {
        guard let activeRemoteOperation else { return true }
        return HomebrewContainmentRemotePolicyIdentity(policy)
            == activeRemoteOperation.policyIdentity
    }

    private func makeReport(
        outcome: HomebrewContainmentOutcomeV1,
        executionID: UUID,
        operation: HomebrewPolicyOperationV1,
        target: HomebrewPackageReferenceV1,
        policy: PolicyEnforcementContext,
        planDigest: Data,
        preState: HomebrewAuthoritativePackageState,
        postState: HomebrewAuthoritativePackageState? = nil,
        unexpectedChanges: [HomebrewContainmentChangeV1] = []
    ) throws -> HomebrewContainmentReportV1 {
        let report = HomebrewContainmentReportV1(
            executionId: executionID.uuidString.lowercased(),
            operation: operation,
            target: target,
            effectiveRevision: policy.effectiveRevision,
            authenticatedEnvelopeDigest: policy.authenticatedEnvelopeDigest,
            planDigest: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(planDigest),
            preStateDigest: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
                preState.digest
            ),
            postStateDigest: outcome == .containmentUnknown ? nil : postState.map {
                DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL($0.digest)
            },
            outcome: outcome,
            unexpectedChanges: try canonicalizeHomebrewContainmentChangesV1(
                unexpectedChanges
            )
        )
        _ = try buildHomebrewContainmentReportBytesV1(report)
        return report
    }

    private static func diff(
        preState: HomebrewAuthoritativePackageState,
        postState: HomebrewAuthoritativePackageState
    ) throws -> [HomebrewStateChange] {
        let before = Dictionary(
            uniqueKeysWithValues: preState.entries.map { (StateKey($0.reference), $0) }
        )
        let after = Dictionary(
            uniqueKeysWithValues: postState.entries.map { (StateKey($0.reference), $0) }
        )
        let referencesByKey = Dictionary(
            (preState.entries + postState.entries).map {
                (StateKey($0.reference), $0.reference)
            },
            uniquingKeysWith: { current, _ in current }
        )
        let canonicalReferences = try canonicalizeHomebrewPackageReferencesV1(
            Array(referencesByKey.values)
        )
        return canonicalReferences.compactMap { reference -> HomebrewStateChange? in
            let key = StateKey(reference)
            switch (before[key], after[key]) {
            case (nil, .some):
                return HomebrewStateChange(reference: reference, change: .added)
            case (.some, nil):
                return HomebrewStateChange(reference: reference, change: .removed)
            case (.some(let old), .some(let new)) where old.contentDigest != new.contentDigest:
                return HomebrewStateChange(reference: reference, change: .changed)
            default:
                return nil
            }
        }
    }
}

private struct StateKey: Hashable, Sendable {
    let kind: String
    let identity: String

    init(_ reference: HomebrewPackageReferenceV1) {
        kind = reference.kind.rawValue
        identity = reference.identity
    }
}

private struct HomebrewStateChange: Sendable {
    let reference: HomebrewPackageReferenceV1
    let change: HomebrewContainmentChangeKindV1
}
