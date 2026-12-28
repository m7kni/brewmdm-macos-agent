import BrewMDMPolicy
import BrewMDMProtocol
import BrewMDMInventoryCollector
import CryptoKit
import Darwin
import Foundation
import os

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

package protocol HomebrewGreedyCaskArtifactObserving: Sendable {
    func canObserve(target: HomebrewPackageReferenceV1) -> Bool
    func observe(target: HomebrewPackageReferenceV1) -> HomebrewGreedyCaskArtifactObservation
    /// The installed app that Homebrew could not replace, for a cask of either upgrade policy.
    func replacementRefusal(target: HomebrewPackageReferenceV1) -> HomebrewCaskReplacementRefusal?
}

extension HomebrewGreedyCaskArtifactObserving {
    package func replacementRefusal(target _: HomebrewPackageReferenceV1) -> HomebrewCaskReplacementRefusal? { nil }

    package func canObserve(target: HomebrewPackageReferenceV1) -> Bool {
        if case .available = observe(target: target) {
            return true
        }
        return false
    }
}

// This request is deliberately capability-local. The coordinator selects it, but
// only the executor may take observations and classify the launch-bound witness.
package struct HomebrewGreedyCaskArtifactLaunchObservationRequest: Sendable {
    package let target: HomebrewPackageReferenceV1
    package let observer: any HomebrewGreedyCaskArtifactObserving

    package init(target: HomebrewPackageReferenceV1, observer: any HomebrewGreedyCaskArtifactObserving) {
        self.target = target
        self.observer = observer
    }

    package func observe() -> HomebrewGreedyCaskArtifactObservation {
        observer.observe(target: target)
    }
}

package struct HomebrewFixedOperationCaptureResult: Sendable {
    package let capture: HomebrewOperationOutputCapture
    package let greedyCaskArtifactWitness: HomebrewGreedyCaskArtifactWitness

    package init(
        capture: HomebrewOperationOutputCapture,
        greedyCaskArtifactWitness: HomebrewGreedyCaskArtifactWitness
    ) {
        self.capture = capture
        self.greedyCaskArtifactWitness = greedyCaskArtifactWitness
    }
}

package protocol HomebrewLaunchBoundFixedOperationCapturing:
    HomebrewFixedOperationOutputCapturing
{
    func executeCapturing(
        operation: HomebrewPolicyOperationV1,
        target: HomebrewPackageReferenceV1,
        caskUpgradePolicy: HomebrewCaskUpgradePolicyV1?,
        secretContext: HomebrewEndpointSecretContext,
        launchObservation: HomebrewGreedyCaskArtifactLaunchObservationRequest?
    ) async -> HomebrewFixedOperationCaptureResult
}

package enum HomebrewGreedyCaskArtifactObservation: Equatable, Sendable {
    case available(Data)
    case unavailable
}

package enum HomebrewGreedyCaskArtifactWitness: Equatable, Sendable {
    case notRequired
    case unavailable
    case unchanged(sha256: Data)
    case changed(preSHA256: Data, postSHA256: Data)

    package var nativeDiagnostic: HomebrewGreedyCaskArtifactNativeDiagnostic {
        switch self {
        case .notRequired:
            .init(status: .notRequired)
        case .unavailable:
            .init(status: .unavailable)
        case let .unchanged(sha256):
            .init(status: .unchanged, preSHA256: sha256, postSHA256: sha256)
        case let .changed(preSHA256, postSHA256):
            .init(status: .changed, preSHA256: preSHA256, postSHA256: postSHA256)
        }
    }
}

package struct HomebrewGreedyCaskArtifactNativeDiagnostic: Equatable, Sendable {
    package enum Status: String, Equatable, Sendable {
        case notRequired = "not-required"
        case unavailable
        case unchanged
        case changed
    }

    package let status: Status
    package let preSHA256: Data?
    package let postSHA256: Data?

    package init(status: Status, preSHA256: Data? = nil, postSHA256: Data? = nil) {
        self.status = status
        self.preSHA256 = preSHA256
        self.postSHA256 = postSHA256
    }
}

package protocol HomebrewGreedyCaskArtifactDiagnosticEmitting: Sendable {
    func emit(_ diagnostic: HomebrewGreedyCaskArtifactNativeDiagnostic)
}

package struct DarwinHomebrewGreedyCaskArtifactDiagnosticEmitter:
    HomebrewGreedyCaskArtifactDiagnosticEmitting
{
    package init() {}

    package func emit(_ diagnostic: HomebrewGreedyCaskArtifactNativeDiagnostic) {
        let pre = diagnostic.preSHA256.map(Self.hex) ?? "-"
        let post = diagnostic.postSHA256.map(Self.hex) ?? "-"
        Logger(subsystem: "app.brewmdm", category: "containment").notice(
            "greedy-cask-witness status=\(diagnostic.status.rawValue, privacy: .public) pre_sha256=\(pre, privacy: .public) post_sha256=\(post, privacy: .public)"
        )
    }

    private static func hex(_ value: Data) -> String {
        value.map { String(format: "%02x", $0) }.joined()
    }
}

// swiftlint:disable:next type_body_length
package struct DarwinHomebrewGreedyCaskArtifactObserver: HomebrewGreedyCaskArtifactObserving {
    struct FileIdentity: Equatable {
        let device: UInt64
        let inode: UInt64
        let mode: mode_t
        let size: off_t
        let modifiedAt: timespec
        let changedAt: timespec

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.device == rhs.device && lhs.inode == rhs.inode && lhs.mode == rhs.mode
                && lhs.size == rhs.size && lhs.modifiedAt.tv_sec == rhs.modifiedAt.tv_sec
                && lhs.modifiedAt.tv_nsec == rhs.modifiedAt.tv_nsec
                && lhs.changedAt.tv_sec == rhs.changedAt.tv_sec
                && lhs.changedAt.tv_nsec == rhs.changedAt.tv_nsec
        }
    }

    private final class Descriptor {
        let rawValue: Int32
        init(_ rawValue: Int32) throws {
            guard rawValue >= 0 else { throw HomebrewContainmentCoordinatorError.invalidState }
            self.rawValue = rawValue
        }
        deinit { _ = Darwin.close(rawValue) }
    }

    private struct DescriptorBaseline {
        let descriptor: Descriptor
        let identity: FileIdentity
    }

    private static let maximumEntries = 4_096
    private static let maximumBytes = 512 * 1_024 * 1_024
    private static let maximumMetadataBytes = 1 * 1_024 * 1_024
    private static let maximumPhysicalDepth = 64
    private static let maximumRelativePathBytes = 4_096
    private static let maximumAggregateRelativePathBytes = 1 * 1_024 * 1_024
    private static let maximumDuration: TimeInterval = 10
    private let prefix: URL
    // Package-local test barriers make otherwise timing-dependent hostile
    // filesystem transitions deterministic. Production uses no-op barriers.
    private let beforeManifest: @Sendable () -> Void
    private let beforeFinalStabilityCheck: @Sendable () -> Void

    package init(
        prefix: URL = URL(fileURLWithPath: "/opt/homebrew", isDirectory: true),
        beforeManifest: @escaping @Sendable () -> Void = {},
        beforeFinalStabilityCheck: @escaping @Sendable () -> Void = {}
    ) {
        // Standardisation can turn /private/tmp into the symlink /tmp.
        // Walk the supplied components and let openDirectory reject aliases.
        self.prefix = prefix
        self.beforeManifest = beforeManifest
        self.beforeFinalStabilityCheck = beforeFinalStabilityCheck
    }

    package func replacementRefusal(target: HomebrewPackageReferenceV1) -> HomebrewCaskReplacementRefusal? {
        guard target.kind == .cask else { return nil }
        return HomebrewCaskReplacementProbe(prefix: prefix).refusal(caskIdentity: target.identity)
    }

    package func canObserve(target: HomebrewPackageReferenceV1) -> Bool {
        do {
            try canObserveOrThrow(
                target: target, deadline: Date().addingTimeInterval(Self.maximumDuration)
            )
            return true
        } catch { return false }
    }

    package func observe(target: HomebrewPackageReferenceV1) -> HomebrewGreedyCaskArtifactObservation {
        do {
            return .available(try observeOrThrow(
                target: target, deadline: Date().addingTimeInterval(Self.maximumDuration)
            ))
        } catch { return .unavailable }
    }

    private struct PreparedObservation {
        let cask: String
        let prefixBaseline: DescriptorBaseline
        let caskroomBaseline: DescriptorBaseline
        let caskDirectoryBaseline: DescriptorBaseline
        let metadataBaseline: DescriptorBaseline
        let version: String
        let installedVersions: [String]
        let receipt: ReadJSON
        let config: ReadJSON
        let receiptShape: SupportedReceiptShape

        var stableMetadataParents: [DescriptorBaseline] {
            [prefixBaseline, caskroomBaseline, caskDirectoryBaseline, metadataBaseline]
        }
    }

    private struct StagedBinary {
        let parentBaselines: [DescriptorBaseline]
        let fileBaseline: DescriptorBaseline
    }

    private struct ObservedBinary {
        let spec: BinaryArtifactSpec
        let staged: StagedBinary
        let binLink: LinkObservation
    }

    private struct BinaryObservationLocations {
        let prepared: PreparedObservation
        let versionDirectory: DescriptorBaseline
        let binDirectory: DescriptorBaseline
        let observed: [ObservedBinary]
    }

    private func prepareObservation(
        target: HomebrewPackageReferenceV1, deadline: Date
    ) throws -> PreparedObservation {
        guard target.kind == .cask, let cask = Self.greedyCaskToken(from: target.identity) else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        let prefix = try openAbsoluteDirectory(self.prefix.path)
        let prefixBaseline = try baseline(prefix)
        let caskroom = try openDirectory("Caskroom", from: prefix)
        let caskroomBaseline = try baseline(caskroom)
        let caskDirectory = try openDirectory(cask, from: caskroom)
        let caskDirectoryBaseline = try baseline(caskDirectory)
        let metadata = try openDirectory(".metadata", from: caskDirectory)
        let metadataBaseline = try baseline(metadata)
        let stableMetadataParents = [
            prefixBaseline, caskroomBaseline, caskDirectoryBaseline, metadataBaseline,
        ]
        let receipt = try jsonObject(named: "INSTALL_RECEIPT.json", from: metadata, deadline: deadline)
        guard let source = receipt.object["source"] as? [String: Any],
              source["tap"] as? String == "homebrew/cask",
              let version = source["version"] as? String, Self.safeGreedyCaskPathComponent(version),
              let artifacts = receipt.object["uninstall_artifacts"] as? [[String: Any]]
        else { throw HomebrewContainmentCoordinatorError.invalidState }
        let receiptShape = try Self.supportedReceiptShape(from: artifacts)
        let installedVersions = try directoryNames(from: caskDirectory, deadline: deadline)
            .filter { $0 != ".metadata" }
        guard installedVersions == [version] else { throw HomebrewContainmentCoordinatorError.invalidState }
        let config = try jsonObject(named: "config.json", from: metadata, deadline: deadline)
        try stable(stableMetadataParents)
        return PreparedObservation(
            cask: cask,
            prefixBaseline: prefixBaseline,
            caskroomBaseline: caskroomBaseline,
            caskDirectoryBaseline: caskDirectoryBaseline,
            metadataBaseline: metadataBaseline,
            version: version,
            installedVersions: installedVersions,
            receipt: receipt,
            config: config,
            receiptShape: receiptShape
        )
    }

    private func canObserveOrThrow(target: HomebrewPackageReferenceV1, deadline: Date) throws {
        let prepared = try prepareObservation(target: target, deadline: deadline)
        switch prepared.receiptShape {
        case let .app(appName, wrapperExecutables):
            let explicit = prepared.config.object["explicit"] as? [String: Any]
            let appDirectoryPath = explicit?["appdir"] as? String ?? "/Applications"
            guard appDirectoryPath.utf8.first == 0x2F else {
                throw HomebrewContainmentCoordinatorError.invalidState
            }
            let appDirectory = try openAbsoluteDirectory(appDirectoryPath)
            let appDirectoryBaseline = try baseline(appDirectory)
            let bundle = try openDirectory(appName, from: appDirectory)
            let bundleBaseline = try baseline(bundle)
            let versionDirectory = try openDirectory(
                prepared.version, from: prepared.caskDirectoryBaseline.descriptor
            )
            let versionDirectoryBaseline = try baseline(versionDirectory)
            let stagingLink = try readLink(appName, from: versionDirectory)
            try validateStagingLink(stagingLink.target, bundle: bundleBaseline)
            for executable in wrapperExecutables {
                try validateWrapperExecutable(executable, bundle: bundleBaseline)
            }
            try stable(prepared.stableMetadataParents + [
                appDirectoryBaseline, bundleBaseline, versionDirectoryBaseline,
            ])
            try stableFile(
                named: "INSTALL_RECEIPT.json",
                from: prepared.metadataBaseline.descriptor,
                expected: prepared.receipt.identity
            )
            try stableFile(
                named: "config.json",
                from: prepared.metadataBaseline.descriptor,
                expected: prepared.config.identity
            )
            try stableLink(named: appName, from: versionDirectory, expected: stagingLink)
        case let .binaries(binaries):
            let versionDirectory = try openDirectory(
                prepared.version, from: prepared.caskDirectoryBaseline.descriptor
            )
            let versionDirectoryBaseline = try baseline(versionDirectory)
            let binDirectory = try openDirectory("bin", from: prepared.prefixBaseline.descriptor)
            let binDirectoryBaseline = try baseline(binDirectory)
            var observed: [ObservedBinary] = []
            for spec in binaries {
                guard Date() <= deadline else { throw HomebrewContainmentCoordinatorError.invalidState }
                let staged = try openStagedBinary(spec, in: versionDirectory)
                let binLink = try readLink(spec.targetName, from: binDirectory)
                try validateBinaryLink(binLink.target, binary: staged.fileBaseline)
                observed.append(ObservedBinary(spec: spec, staged: staged, binLink: binLink))
            }
            let binaryBaselines = observed.flatMap { $0.staged.parentBaselines + [$0.staged.fileBaseline] }
            try stable(
                prepared.stableMetadataParents + [versionDirectoryBaseline, binDirectoryBaseline] + binaryBaselines
            )
            try stableFile(
                named: "INSTALL_RECEIPT.json",
                from: prepared.metadataBaseline.descriptor,
                expected: prepared.receipt.identity
            )
            try stableFile(
                named: "config.json",
                from: prepared.metadataBaseline.descriptor,
                expected: prepared.config.identity
            )
            for entry in observed {
                try stableLink(named: entry.spec.targetName, from: binDirectory, expected: entry.binLink)
            }
        }
    }

    private func observeOrThrow(target: HomebrewPackageReferenceV1, deadline: Date) throws -> Data {
        let prepared = try prepareObservation(target: target, deadline: deadline)
        switch prepared.receiptShape {
        case let .app(appName, wrapperExecutables):
            return try observeAppBundle(
                prepared, appName: appName, wrapperExecutables: wrapperExecutables, deadline: deadline
            )
        case let .binaries(binaries):
            return try observeBinaries(prepared, binaries: binaries, deadline: deadline)
        }
    }

    private func observeAppBundle(
        _ prepared: PreparedObservation,
        appName: String,
        wrapperExecutables: [String],
        deadline: Date
    ) throws -> Data {
        let explicit = prepared.config.object["explicit"] as? [String: Any]
        let appDirectoryPath = explicit?["appdir"] as? String ?? "/Applications"
        guard appDirectoryPath.utf8.first == 0x2F else { throw HomebrewContainmentCoordinatorError.invalidState }
        let appDirectory = try openAbsoluteDirectory(appDirectoryPath)
        let appDirectoryBaseline = try baseline(appDirectory)
        let bundle = try openDirectory(appName, from: appDirectory)
        let bundleBaseline = try baseline(bundle)
        let versionDirectory = try openDirectory(
            prepared.version, from: prepared.caskDirectoryBaseline.descriptor
        )
        let versionDirectoryBaseline = try baseline(versionDirectory)
        let stagingLink = try readLink(appName, from: versionDirectory)
        func validateBundlePaths() throws {
            try validateStagingLink(stagingLink.target, bundle: bundleBaseline)
            for executable in wrapperExecutables {
                try validateWrapperExecutable(executable, bundle: bundleBaseline)
            }
        }
        try validateBundlePaths()
        beforeManifest()
        let inventory = try manifest(root: bundle, deadline: deadline)
        try validateLinks(in: inventory, root: bundle, deadline: deadline)
        beforeFinalStabilityCheck()
        try validateInventory(inventory, root: bundle, deadline: deadline)
        let finalVersions = try directoryNames(
            from: prepared.caskDirectoryBaseline.descriptor, deadline: deadline
        ).filter { $0 != ".metadata" }
        guard finalVersions == prepared.installedVersions else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        try stable(prepared.stableMetadataParents + [
            appDirectoryBaseline, bundleBaseline, versionDirectoryBaseline,
        ])
        try stableFile(
            named: "INSTALL_RECEIPT.json",
            from: prepared.metadataBaseline.descriptor,
            expected: prepared.receipt.identity
        )
        try stableFile(
            named: "config.json",
            from: prepared.metadataBaseline.descriptor,
            expected: prepared.config.identity
        )
        try stableLink(named: appName, from: versionDirectory, expected: stagingLink)
        try stableLocations(ObservationLocations(
            prefix: prepared.prefixBaseline,
            cask: prepared.cask,
            caskroom: prepared.caskroomBaseline,
            caskDirectory: prepared.caskDirectoryBaseline,
            metadata: prepared.metadataBaseline,
            appDirectoryPath: appDirectoryPath,
            appDirectory: appDirectoryBaseline,
            bundle: bundleBaseline,
            appName: appName,
            versionDirectory: versionDirectoryBaseline,
            version: prepared.version
        ))
        try validateBundlePaths()
        return Data(SHA256.hash(data: try manifestBytes(inventory, deadline: deadline)))
    }

    private func observeBinaries(
        _ prepared: PreparedObservation,
        binaries: [BinaryArtifactSpec],
        deadline: Date
    ) throws -> Data {
        let versionDirectory = try openDirectory(
            prepared.version, from: prepared.caskDirectoryBaseline.descriptor
        )
        let versionDirectoryBaseline = try baseline(versionDirectory)
        let binDirectory = try openDirectory("bin", from: prepared.prefixBaseline.descriptor)
        let binDirectoryBaseline = try baseline(binDirectory)
        var observed: [ObservedBinary] = []
        for spec in binaries {
            guard Date() <= deadline else { throw HomebrewContainmentCoordinatorError.invalidState }
            let staged = try openStagedBinary(spec, in: versionDirectory)
            let binLink = try readLink(spec.targetName, from: binDirectory)
            try validateBinaryLink(binLink.target, binary: staged.fileBaseline)
            observed.append(ObservedBinary(spec: spec, staged: staged, binLink: binLink))
        }
        beforeManifest()
        var totalBytes = 0
        var manifest = Data()
        for entry in observed {
            guard Date() <= deadline else { throw HomebrewContainmentCoordinatorError.invalidState }
            let contentDigest = try digest(
                entry.staged.fileBaseline.descriptor, bytes: &totalBytes, deadline: deadline
            )
            try appendFrame(Data("binary".utf8), to: &manifest)
            try appendFrame(Data(entry.spec.targetName.utf8), to: &manifest)
            try appendFrame(Data(entry.spec.sourcePath.utf8), to: &manifest)
            try appendFrame(contentDigest, to: &manifest)
        }
        beforeFinalStabilityCheck()
        let finalVersions = try directoryNames(
            from: prepared.caskDirectoryBaseline.descriptor, deadline: deadline
        ).filter { $0 != ".metadata" }
        guard finalVersions == prepared.installedVersions else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        let binaryBaselines = observed.flatMap { $0.staged.parentBaselines + [$0.staged.fileBaseline] }
        try stable(
            prepared.stableMetadataParents + [versionDirectoryBaseline, binDirectoryBaseline] + binaryBaselines
        )
        try stableFile(
            named: "INSTALL_RECEIPT.json",
            from: prepared.metadataBaseline.descriptor,
            expected: prepared.receipt.identity
        )
        try stableFile(
            named: "config.json",
            from: prepared.metadataBaseline.descriptor,
            expected: prepared.config.identity
        )
        for entry in observed {
            try stableLink(named: entry.spec.targetName, from: binDirectory, expected: entry.binLink)
        }
        try stableBinaryLocations(BinaryObservationLocations(
            prepared: prepared,
            versionDirectory: versionDirectoryBaseline,
            binDirectory: binDirectoryBaseline,
            observed: observed
        ))
        return Data(SHA256.hash(data: manifest))
    }

    private func openStagedBinary(
        _ spec: BinaryArtifactSpec, in versionDirectory: Descriptor
    ) throws -> StagedBinary {
        guard let finalName = spec.sourceComponents.last else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        var current = versionDirectory
        var parentBaselines: [DescriptorBaseline] = []
        for component in spec.sourceComponents.dropLast() {
            current = try openDirectory(component, from: current)
            parentBaselines.append(try baseline(current))
        }
        let file = try openRegular(finalName, from: current)
        return StagedBinary(parentBaselines: parentBaselines, fileBaseline: try baseline(file))
    }

    private func openAbsoluteRegular(_ path: String) throws -> Descriptor {
        guard path.utf8.first == 0x2F else { throw HomebrewContainmentCoordinatorError.invalidState }
        let components = path.unicodeScalars.split(separator: "/", omittingEmptySubsequences: false)
            .map(String.init)
        guard components.count >= 2,
              components.dropFirst().allSatisfy(Self.safeGreedyCaskPathComponent),
              let finalName = components.last
        else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        var parent = try Descriptor(open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW))
        for component in components.dropFirst().dropLast() {
            parent = try openDirectory(component, from: parent)
        }
        return try openRegular(finalName, from: parent)
    }

    private func validateBinaryLink(_ target: String, binary: DescriptorBaseline) throws {
        let descriptor = try openAbsoluteRegular(target)
        guard try identity(of: descriptor.rawValue) == binary.identity else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
    }

    private func stableBinaryLocations(_ locations: BinaryObservationLocations) throws {
        let prepared = locations.prepared
        let currentPrefix = try openAbsoluteDirectory(self.prefix.path)
        guard try identity(of: currentPrefix.rawValue) == prepared.prefixBaseline.identity else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        let currentCaskroom = try openDirectory("Caskroom", from: currentPrefix)
        guard try identity(of: currentCaskroom.rawValue) == prepared.caskroomBaseline.identity else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        let currentCaskDirectory = try openDirectory(prepared.cask, from: currentCaskroom)
        guard try identity(of: currentCaskDirectory.rawValue) == prepared.caskDirectoryBaseline.identity else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        let currentMetadata = try openDirectory(".metadata", from: currentCaskDirectory)
        let currentVersion = try openDirectory(prepared.version, from: currentCaskDirectory)
        let currentBin = try openDirectory("bin", from: currentPrefix)
        guard try identity(of: currentMetadata.rawValue) == prepared.metadataBaseline.identity,
              try identity(of: currentVersion.rawValue) == locations.versionDirectory.identity,
              try identity(of: currentBin.rawValue) == locations.binDirectory.identity
        else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        for entry in locations.observed {
            var parent = currentVersion
            for (index, component) in entry.spec.sourceComponents.dropLast().enumerated() {
                parent = try openDirectory(component, from: parent)
                guard try identity(of: parent.rawValue) == entry.staged.parentBaselines[index].identity else {
                    throw HomebrewContainmentCoordinatorError.invalidState
                }
            }
            guard let finalName = entry.spec.sourceComponents.last else {
                throw HomebrewContainmentCoordinatorError.invalidState
            }
            let currentFile = try openRegular(finalName, from: parent)
            guard try identity(of: currentFile.rawValue) == entry.staged.fileBaseline.identity else {
                throw HomebrewContainmentCoordinatorError.invalidState
            }
            try stableLink(named: entry.spec.targetName, from: currentBin, expected: entry.binLink)
            try validateBinaryLink(entry.binLink.target, binary: entry.staged.fileBaseline)
        }
    }

    static func manifestKey(_ path: String) -> Data { Data(path.utf8) }

    struct ManifestRecord {
        enum Kind: String {
            case directory
            case file
            case link
        }

        let path: String
        let kind: Kind
        let identity: FileIdentity
        let payload: Data
    }

    private struct EntryLocation: Hashable {
        let parent: Data
        let device: UInt64
        let inode: UInt64

        init(parent: String, identity: FileIdentity) {
            self.parent = Data(parent.utf8)
            device = identity.device
            inode = identity.inode
        }
    }

    private struct ManifestInventory {
        let rootIdentity: FileIdentity
        let records: [Data: ManifestRecord]
        let locations: [EntryLocation: ManifestRecord]
    }

    struct ManifestState {
        var records: [Data: ManifestRecord] = [:]
        var entries = 0
        var bytes = 0
        var relativePathBytes = 0

        func validate(path: String) throws {
            let pathBytes = path.lengthOfBytes(using: .utf8)
            let depth = path.unicodeScalars.split(separator: "/").count
            guard depth <= DarwinHomebrewGreedyCaskArtifactObserver.maximumPhysicalDepth,
                  pathBytes <= DarwinHomebrewGreedyCaskArtifactObserver.maximumRelativePathBytes,
                  relativePathBytes <= DarwinHomebrewGreedyCaskArtifactObserver.maximumAggregateRelativePathBytes
                    - pathBytes
            else {
                throw HomebrewContainmentCoordinatorError.invalidState
            }
        }

        mutating func append(_ record: ManifestRecord) throws {
            let pathBytes = record.path.lengthOfBytes(using: .utf8)
            try validate(path: record.path)
            guard records[DarwinHomebrewGreedyCaskArtifactObserver.manifestKey(record.path)] == nil,
                  relativePathBytes <= DarwinHomebrewGreedyCaskArtifactObserver.maximumAggregateRelativePathBytes
                    - pathBytes
            else {
                throw HomebrewContainmentCoordinatorError.invalidState
            }
            relativePathBytes += pathBytes
            records[DarwinHomebrewGreedyCaskArtifactObserver.manifestKey(record.path)] = record
        }
    }

    private struct ResolutionState {
        let deadline: Date
        var work = 0
    }

    private struct FinalValidationState {
        let inventory: ManifestInventory
        let deadline: Date
        var visited = Set<Data>()
    }

    private func manifest(root: Descriptor, deadline: Date) throws -> ManifestInventory {
        let rootIdentity = try identity(of: root.rawValue)
        var state = ManifestState()
        try walk(directory: root, relativePath: "", state: &state, deadline: deadline)
        guard try identity(of: root.rawValue) == rootIdentity else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        var locations: [EntryLocation: ManifestRecord] = [:]
        for record in state.records.values {
            let parent = record.path.unicodeScalars.split(separator: "/").map(String.init).dropLast().joined(separator: "/")
            locations[EntryLocation(parent: parent, identity: record.identity)] = record
        }
        return ManifestInventory(rootIdentity: rootIdentity, records: state.records, locations: locations)
    }

    private func manifestBytes(_ inventory: ManifestInventory, deadline: Date) throws -> Data {
        guard Date() <= deadline else { throw HomebrewContainmentCoordinatorError.invalidState }
        let records = inventory.records.values.sorted {
            Data($0.path.utf8).lexicographicallyPrecedes(Data($1.path.utf8))
        }
        var manifest = Data()
        for record in records {
            guard Date() <= deadline else { throw HomebrewContainmentCoordinatorError.invalidState }
            try appendFrame(Data(record.kind.rawValue.utf8), to: &manifest)
            try appendFrame(Data(record.path.utf8), to: &manifest)
            try appendFrame(record.payload, to: &manifest)
        }
        return manifest
    }

    private func walk(
        directory: Descriptor,
        relativePath: String,
        state: inout ManifestState,
        deadline: Date
    ) throws {
        let before = try identity(of: directory.rawValue)
        let duplicate = Darwin.dup(directory.rawValue)
        guard duplicate >= 0, Darwin.lseek(duplicate, 0, SEEK_SET) >= 0,
              let stream = fdopendir(duplicate) else {
            if duplicate >= 0 { _ = Darwin.close(duplicate) }
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        defer { closedir(stream) }
        while true {
            errno = 0
            guard let item = readdir(stream) else {
                guard errno == 0 else { throw HomebrewContainmentCoordinatorError.invalidState }
                break
            }
            guard Date() <= deadline, let name = Self.directoryEntryName(item) else {
                throw HomebrewContainmentCoordinatorError.invalidState
            }
            guard name != ".", name != ".." else { continue }
            guard Self.safeGreedyCaskPathComponent(name) else {
                throw HomebrewContainmentCoordinatorError.invalidState
            }
            state.entries += 1
            guard state.entries <= Self.maximumEntries else {
                throw HomebrewContainmentCoordinatorError.invalidState
            }
            var listed = stat()
            guard fstatat(directory.rawValue, name, &listed, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw HomebrewContainmentCoordinatorError.invalidState
            }
            let path = relativePath.isEmpty ? name : relativePath + "/" + name
            try state.validate(path: path)
            switch listed.st_mode & S_IFMT {
            case S_IFDIR:
                let child = try openDirectory(name, from: directory)
                let childIdentity = try identity(of: child.rawValue)
                guard childIdentity == identity(listed) else {
                    throw HomebrewContainmentCoordinatorError.invalidState
                }
                try state.append(ManifestRecord(
                    path: path, kind: .directory, identity: childIdentity, payload: Data()
                ))
                try walk(directory: child, relativePath: path, state: &state, deadline: deadline)
            case S_IFREG:
                let descriptor = try openRegular(name, from: directory)
                let fileIdentity = try identity(of: descriptor.rawValue)
                guard fileIdentity == identity(listed) else {
                    throw HomebrewContainmentCoordinatorError.invalidState
                }
                let contentDigest = try digest(descriptor, bytes: &state.bytes, deadline: deadline)
                try state.append(ManifestRecord(
                    path: path, kind: .file, identity: fileIdentity, payload: contentDigest
                ))
            case S_IFLNK:
                let link = try readLink(name, from: directory)
                guard link.identity == identity(listed) else {
                    throw HomebrewContainmentCoordinatorError.invalidState
                }
                try state.append(ManifestRecord(
                    path: path, kind: .link, identity: link.identity, payload: Data(link.target.utf8)
                ))
            default: throw HomebrewContainmentCoordinatorError.invalidState
            }
        }
        guard try identity(of: directory.rawValue) == before else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
    }

    private func validateLinks(
        in inventory: ManifestInventory, root: Descriptor, deadline: Date
    ) throws {
        var resolution = ResolutionState(deadline: deadline)
        for record in inventory.records.values where record.kind == .link {
            guard Date() <= resolution.deadline else { throw HomebrewContainmentCoordinatorError.invalidState }
            try resolveLink(
                record, inventory: inventory, root: root, resolution: &resolution
            )
        }
    }

    private func resolveLink(
        _ link: ManifestRecord,
        inventory: ManifestInventory,
        root: Descriptor,
        resolution: inout ResolutionState
    ) throws {
        var stack = Self.greedyCaskPathComponents(of: link.path)
        guard !stack.isEmpty else { throw HomebrewContainmentCoordinatorError.invalidState }
        _ = stack.popLast()
        var pending = try Self.linkTargetComponents(from: link.payload)
        var expandedLinks: Set<Data> = [Data(link.path.utf8)]
        var expansions = 1
        while !pending.isEmpty {
            try consumeResolutionWork(&resolution)
            let component = pending.removeFirst()
            if component == ".." {
                guard !stack.isEmpty else { throw HomebrewContainmentCoordinatorError.invalidState }
                _ = stack.popLast()
                continue
            }
            guard Self.safeGreedyCaskPathComponent(component) else {
                throw HomebrewContainmentCoordinatorError.invalidState
            }
            let candidateComponents = stack + [component]
            let candidate = candidateComponents.joined(separator: "/")
            let record: ManifestRecord
            if let exact = inventory.records[Data(candidate.utf8)] {
                record = exact
            } else {
                record = try alternateEntry(
                    component, in: stack, inventory: inventory, root: root, resolution: &resolution
                )
            }
            try validateRecord(
                record, components: candidateComponents, inventory: inventory, root: root,
                resolution: &resolution
            )
            if record.kind == .link {
                expansions += 1
                guard expansions <= 64, expandedLinks.insert(Data(record.path.utf8)).inserted else {
                    throw HomebrewContainmentCoordinatorError.invalidState
                }
                pending = try Self.linkTargetComponents(from: record.payload) + pending
                continue
            }
            if !pending.isEmpty, record.kind != .directory {
                throw HomebrewContainmentCoordinatorError.invalidState
            }
            // Continue with the enumerated spelling after validating the link's spelling.
            stack = Self.greedyCaskPathComponents(of: record.path)
        }
        guard let final = inventory.records[Data(stack.joined(separator: "/").utf8)],
              final.kind == .directory || final.kind == .file else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
    }

    // Let the same directory decide whether the spelling names an inventoried
    // entry. A link remains a link here and still pays the normal expansion cost.
    private func alternateEntry(
        _ name: String, in stack: [String], inventory: ManifestInventory, root: Descriptor,
        resolution: inout ResolutionState
    ) throws -> ManifestRecord {
        let parent = try anchoredDirectory(stack, inventory: inventory, root: root, resolution: &resolution)
        try consumeResolutionWork(&resolution)
        var status = stat()
        guard fstatat(parent.rawValue, name, &status, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        let key = EntryLocation(parent: stack.joined(separator: "/"), identity: identity(status))
        guard let record = inventory.locations[key] else { throw HomebrewContainmentCoordinatorError.invalidState }
        return record
    }

    private func validateInventory(
        _ inventory: ManifestInventory, root: Descriptor, deadline: Date
    ) throws {
        var state = FinalValidationState(inventory: inventory, deadline: deadline)
        try validateDirectory(
            root, relativePath: "", expected: inventory.rootIdentity, state: &state
        )
        guard state.visited == Set(inventory.records.keys) else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
    }

    private func validateDirectory(
        _ directory: Descriptor,
        relativePath: String,
        expected: FileIdentity,
        state: inout FinalValidationState
    ) throws {
        guard Date() <= state.deadline else { throw HomebrewContainmentCoordinatorError.invalidState }
        guard try identity(of: directory.rawValue) == expected else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        let duplicate = Darwin.dup(directory.rawValue)
        guard duplicate >= 0, Darwin.lseek(duplicate, 0, SEEK_SET) >= 0,
              let stream = fdopendir(duplicate) else {
            if duplicate >= 0 { _ = Darwin.close(duplicate) }
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        defer { closedir(stream) }
        while true {
            guard Date() <= state.deadline else { throw HomebrewContainmentCoordinatorError.invalidState }
            errno = 0
            guard let item = readdir(stream) else {
                guard errno == 0 else { throw HomebrewContainmentCoordinatorError.invalidState }
                break
            }
            guard Date() <= state.deadline, let name = Self.directoryEntryName(item) else {
                throw HomebrewContainmentCoordinatorError.invalidState
            }
            guard name != ".", name != ".." else { continue }
            guard Self.safeGreedyCaskPathComponent(name) else {
                throw HomebrewContainmentCoordinatorError.invalidState
            }
            let path = relativePath.isEmpty ? name : relativePath + "/" + name
            guard path.unicodeScalars.split(separator: "/").count <= Self.maximumPhysicalDepth,
                  path.lengthOfBytes(using: .utf8) <= Self.maximumRelativePathBytes else {
                throw HomebrewContainmentCoordinatorError.invalidState
            }
            guard let record = state.inventory.records[Data(path.utf8)], state.visited.insert(Data(path.utf8)).inserted else {
                throw HomebrewContainmentCoordinatorError.invalidState
            }
            var listed = stat()
            guard fstatat(directory.rawValue, name, &listed, AT_SYMLINK_NOFOLLOW) == 0,
                  identity(listed) == record.identity else {
                throw HomebrewContainmentCoordinatorError.invalidState
            }
            switch record.kind {
            case .directory:
                guard (listed.st_mode & S_IFMT) == S_IFDIR else {
                    throw HomebrewContainmentCoordinatorError.invalidState
                }
                guard Date() <= state.deadline else { throw HomebrewContainmentCoordinatorError.invalidState }
                let child = try openDirectory(name, from: directory)
                try validateDirectory(
                    child, relativePath: path, expected: record.identity, state: &state
                )
            case .file:
                guard (listed.st_mode & S_IFMT) == S_IFREG else {
                    throw HomebrewContainmentCoordinatorError.invalidState
                }
                guard Date() <= state.deadline else { throw HomebrewContainmentCoordinatorError.invalidState }
                let file = try openRegular(name, from: directory)
                guard try identity(of: file.rawValue) == record.identity else {
                    throw HomebrewContainmentCoordinatorError.invalidState
                }
            case .link:
                guard (listed.st_mode & S_IFMT) == S_IFLNK,
                      let target = String(data: record.payload, encoding: .utf8) else {
                    throw HomebrewContainmentCoordinatorError.invalidState
                }
                guard Date() <= state.deadline else { throw HomebrewContainmentCoordinatorError.invalidState }
                let current = try readLink(name, from: directory)
                guard current.identity == record.identity, current.target.utf8.elementsEqual(target.utf8) else {
                    throw HomebrewContainmentCoordinatorError.invalidState
                }
            }
        }
        guard try identity(of: directory.rawValue) == expected else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
    }

    private func validateRecord(
        _ record: ManifestRecord,
        components: [String],
        inventory: ManifestInventory,
        root: Descriptor,
        resolution: inout ResolutionState
    ) throws {
        guard !components.isEmpty else { throw HomebrewContainmentCoordinatorError.invalidState }
        let parent = try anchoredDirectory(
            Array(components.dropLast()), inventory: inventory, root: root, resolution: &resolution
        )
        let name = components[components.count - 1]
        switch record.kind {
        case .directory:
            try consumeResolutionWork(&resolution)
            let descriptor = try openDirectory(name, from: parent)
            try consumeResolutionWork(&resolution)
            guard try identity(of: descriptor.rawValue) == record.identity else {
                throw HomebrewContainmentCoordinatorError.invalidState
            }
        case .file:
            try consumeResolutionWork(&resolution)
            let descriptor = try openRegular(name, from: parent)
            try consumeResolutionWork(&resolution)
            guard try identity(of: descriptor.rawValue) == record.identity else {
                throw HomebrewContainmentCoordinatorError.invalidState
            }
        case .link:
            let link = try readLink(name, from: parent, resolution: &resolution)
            guard link.identity == record.identity,
                  Data(link.target.utf8) == record.payload else {
                throw HomebrewContainmentCoordinatorError.invalidState
            }
        }
    }

    private func anchoredDirectory(
        _ components: [String], inventory: ManifestInventory, root: Descriptor,
        resolution: inout ResolutionState
    ) throws -> Descriptor {
        var current = root
        var path: [String] = []
        for component in components {
            path.append(component)
            let key = path.joined(separator: "/")
            guard let expected = inventory.records[Data(key.utf8)], expected.kind == .directory else {
                throw HomebrewContainmentCoordinatorError.invalidState
            }
            try consumeResolutionWork(&resolution)
            let descriptor = try openDirectory(component, from: current)
            try consumeResolutionWork(&resolution)
            guard try identity(of: descriptor.rawValue) == expected.identity else {
                throw HomebrewContainmentCoordinatorError.invalidState
            }
            current = descriptor
        }
        return current
    }

    private func consumeResolutionWork(_ resolution: inout ResolutionState) throws {
        guard Date() <= resolution.deadline else { throw HomebrewContainmentCoordinatorError.invalidState }
        resolution.work += 1
        guard resolution.work <= Self.maximumEntries * 64 else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
    }

private static func greedyCaskPathComponents(of path: String) -> [String] {
    path.isEmpty ? [] : path.unicodeScalars.split(separator: "/").map(String.init)
}

    // Swift string equality and the volume can disagree about case and Unicode.
    // Walk each spelling without following links and compare the held directory.
    private func validateStagingLink(_ target: String, bundle: DescriptorBaseline) throws {
        let components = target.unicodeScalars.split(separator: "/", omittingEmptySubsequences: false)
            .map(String.init)
        guard target.utf8.first == 0x2F, components.dropFirst().allSatisfy({ !$0.isEmpty }) else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        let directory = try openAbsoluteDirectory(target)
        guard try identity(of: directory.rawValue) == bundle.identity
        else { throw HomebrewContainmentCoordinatorError.invalidState }
    }

    private static func linkTargetComponents(from bytes: Data) throws -> [String] {
        guard let target = String(data: bytes, encoding: .utf8), !target.isEmpty,
              target.utf8.first != 0x2F else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        let components = target.unicodeScalars.split(separator: "/", omittingEmptySubsequences: false)
            .map(String.init)
        guard !components.isEmpty,
              components.allSatisfy({ $0 == ".." || Self.safeGreedyCaskPathComponent($0) }) else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        return components
    }

    private struct ReadJSON {
        let object: [String: Any]
        let identity: FileIdentity
    }

    private func jsonObject(named name: String, from parent: Descriptor, deadline: Date) throws -> ReadJSON {
        let (data, identity) = try boundedData(
            named: name, from: parent, limit: Self.maximumMetadataBytes, deadline: deadline
        )
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        return ReadJSON(object: object, identity: identity)
    }

    private func boundedData(
        named name: String, from parent: Descriptor, limit: Int, deadline: Date
    ) throws -> (Data, FileIdentity) {
        let parentBefore = try identity(of: parent.rawValue)
        let descriptor = try openRegular(name, from: parent)
        let before = try identity(of: descriptor.rawValue)
        guard before.size >= 0, before.size <= off_t(limit) else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        let handle = FileHandle(fileDescriptor: descriptor.rawValue, closeOnDealloc: false)
        var output = Data()
        while let chunk = try handle.read(upToCount: 64 * 1_024), !chunk.isEmpty {
            guard Date() <= deadline, output.count <= limit - chunk.count else {
                throw HomebrewContainmentCoordinatorError.invalidState
            }
            output.append(chunk)
        }
        guard try identity(of: descriptor.rawValue) == before,
              try identity(of: parent.rawValue) == parentBefore else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        return (output, before)
    }

    private func stableFile(named name: String, from parent: Descriptor, expected: FileIdentity) throws {
        var current = stat()
        guard fstatat(parent.rawValue, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
              identity(current) == expected else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
    }

    private struct ObservationLocations {
        let prefix: DescriptorBaseline
        let cask: String
        let caskroom: DescriptorBaseline
        let caskDirectory: DescriptorBaseline
        let metadata: DescriptorBaseline
        let appDirectoryPath: String
        let appDirectory: DescriptorBaseline
        let bundle: DescriptorBaseline
        let appName: String
        let versionDirectory: DescriptorBaseline
        let version: String
    }

    private func stableLocations(_ locations: ObservationLocations) throws {
        let currentPrefix = try openAbsoluteDirectory(self.prefix.path)
        guard try identity(of: currentPrefix.rawValue) == locations.prefix.identity else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        let currentCaskroom = try openDirectory("Caskroom", from: currentPrefix)
        guard try identity(of: currentCaskroom.rawValue) == locations.caskroom.identity else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        let currentCaskDirectory = try openDirectory(locations.cask, from: currentCaskroom)
        guard try identity(of: currentCaskDirectory.rawValue) == locations.caskDirectory.identity else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        let currentMetadata = try openDirectory(".metadata", from: currentCaskDirectory)
        let currentVersion = try openDirectory(locations.version, from: currentCaskDirectory)
        guard try identity(of: currentMetadata.rawValue) == locations.metadata.identity,
              try identity(of: currentVersion.rawValue) == locations.versionDirectory.identity else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        let currentAppDirectory = try openAbsoluteDirectory(locations.appDirectoryPath)
        let currentBundle = try openDirectory(locations.appName, from: currentAppDirectory)
        guard try identity(of: currentAppDirectory.rawValue) == locations.appDirectory.identity,
              try identity(of: currentBundle.rawValue) == locations.bundle.identity else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
    }

    private func digest(_ descriptor: Descriptor, bytes: inout Int, deadline: Date) throws -> Data {
        let before = try identity(of: descriptor.rawValue)
        let handle = FileHandle(fileDescriptor: descriptor.rawValue, closeOnDealloc: false)
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 64 * 1_024), !chunk.isEmpty {
            guard Date() <= deadline, bytes <= Self.maximumBytes - chunk.count else {
                throw HomebrewContainmentCoordinatorError.invalidState
            }
            bytes += chunk.count
            hash.update(data: chunk)
        }
        guard try identity(of: descriptor.rawValue) == before else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        return Data(hash.finalize())
    }

    private func openAbsoluteDirectory(_ path: String) throws -> Descriptor {
        guard path.utf8.first == 0x2F else { throw HomebrewContainmentCoordinatorError.invalidState }
        var parent = try Descriptor(open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW))
        for component in path.unicodeScalars.split(separator: "/").map(String.init) {
            let child = try openDirectory(component, from: parent)
            parent = child
        }
        return parent
    }

    private func openDirectory(_ name: String, from parent: Descriptor) throws -> Descriptor {
        guard Self.safeGreedyCaskPathComponent(name) else { throw HomebrewContainmentCoordinatorError.invalidState }
        return try Descriptor(openat(parent.rawValue, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW))
    }

    private func openRegular(_ name: String, from parent: Descriptor) throws -> Descriptor {
        guard Self.safeGreedyCaskPathComponent(name) else { throw HomebrewContainmentCoordinatorError.invalidState }
        let descriptor = try Descriptor(openat(parent.rawValue, name, O_RDONLY | O_NOFOLLOW))
        guard (try identity(of: descriptor.rawValue).mode & S_IFMT) == S_IFREG else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        return descriptor
    }

    private func openRelativeRegular(_ target: String, from parent: Descriptor) throws -> Descriptor {
        var current = parent
        guard let final = target.unicodeScalars.split(separator: "/").map(String.init).last else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        for piece in target.unicodeScalars.split(separator: "/").map(String.init).dropLast() {
            current = try openDirectory(String(piece), from: current)
        }
        return try openRegular(String(final), from: current)
    }

    private func validateWrapperExecutable(_ executable: String, bundle: DescriptorBaseline) throws {
        guard executable.utf8.first == 0x2F else { throw HomebrewContainmentCoordinatorError.invalidState }
        var relative = executable.unicodeScalars.split(separator: "/").map(String.init)[...]
        var directory = try Descriptor(open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW))
        while relative.count > 3 {
            directory = try openDirectory(relative.removeFirst(), from: directory)
            if try identity(of: directory.rawValue) == bundle.identity {
                guard relative.starts(with: ["Contents", "MacOS"]) else { break }
                _ = try openRelativeRegular(relative.joined(separator: "/"), from: bundle.descriptor)
                return
            }
        }
        throw HomebrewContainmentCoordinatorError.invalidState
    }

    private struct LinkObservation {
        let target: String
        let identity: FileIdentity
    }

    private func readLink(_ name: String, from parent: Descriptor) throws -> LinkObservation {
        guard Self.safeGreedyCaskPathComponent(name) else { throw HomebrewContainmentCoordinatorError.invalidState }
        var before = stat()
        guard fstatat(parent.rawValue, name, &before, AT_SYMLINK_NOFOLLOW) == 0,
              (before.st_mode & S_IFMT) == S_IFLNK else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        var bytes = [CChar](repeating: 0, count: Int(PATH_MAX))
        let count = readlinkat(parent.rawValue, name, &bytes, bytes.count)
        guard count > 0, count < bytes.count,
              let target = String(bytes: bytes.prefix(Int(count)).map(UInt8.init(bitPattern:)), encoding: .utf8)
        else { throw HomebrewContainmentCoordinatorError.invalidState }
        var after = stat()
        guard fstatat(parent.rawValue, name, &after, AT_SYMLINK_NOFOLLOW) == 0,
              identity(before) == identity(after) else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        return LinkObservation(target: target, identity: identity(before))
    }

    private func readLink(
        _ name: String, from parent: Descriptor, resolution: inout ResolutionState
    ) throws -> LinkObservation {
        guard Self.safeGreedyCaskPathComponent(name) else { throw HomebrewContainmentCoordinatorError.invalidState }
        try consumeResolutionWork(&resolution)
        var before = stat()
        guard fstatat(parent.rawValue, name, &before, AT_SYMLINK_NOFOLLOW) == 0,
              (before.st_mode & S_IFMT) == S_IFLNK else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        var bytes = [CChar](repeating: 0, count: Int(PATH_MAX))
        try consumeResolutionWork(&resolution)
        let count = readlinkat(parent.rawValue, name, &bytes, bytes.count)
        guard count > 0, count < bytes.count,
              let target = String(bytes: bytes.prefix(Int(count)).map(UInt8.init(bitPattern:)), encoding: .utf8)
        else { throw HomebrewContainmentCoordinatorError.invalidState }
        try consumeResolutionWork(&resolution)
        var after = stat()
        guard fstatat(parent.rawValue, name, &after, AT_SYMLINK_NOFOLLOW) == 0,
              identity(before) == identity(after) else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        return LinkObservation(target: target, identity: identity(before))
    }

    private func stableLink(named name: String, from parent: Descriptor, expected: LinkObservation) throws {
        let current = try readLink(name, from: parent)
        guard current.identity == expected.identity, current.target.utf8.elementsEqual(expected.target.utf8) else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
    }

    private func directoryNames(from directory: Descriptor, deadline: Date) throws -> [String] {
        let before = try identity(of: directory.rawValue)
        let duplicate = Darwin.dup(directory.rawValue)
        guard duplicate >= 0, Darwin.lseek(duplicate, 0, SEEK_SET) >= 0,
              let stream = fdopendir(duplicate) else {
            if duplicate >= 0 { _ = Darwin.close(duplicate) }
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        defer { closedir(stream) }
        var names: [String] = []
        while true {
            errno = 0
            guard let item = readdir(stream) else {
                guard errno == 0 else { throw HomebrewContainmentCoordinatorError.invalidState }
                break
            }
            guard Date() <= deadline, let name = Self.directoryEntryName(item) else {
                throw HomebrewContainmentCoordinatorError.invalidState
            }
            guard name != ".", name != ".." else { continue }
            var info = stat()
            guard Self.safeGreedyCaskPathComponent(name), fstatat(directory.rawValue, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  (info.st_mode & S_IFMT) == S_IFDIR else { throw HomebrewContainmentCoordinatorError.invalidState }
            names.append(name)
        }
        guard try identity(of: directory.rawValue) == before else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        return names.sorted { Data($0.utf8).lexicographicallyPrecedes(Data($1.utf8)) }
    }

    private func baseline(_ descriptor: Descriptor) throws -> DescriptorBaseline {
        DescriptorBaseline(descriptor: descriptor, identity: try identity(of: descriptor.rawValue))
    }

    private func stable(_ baselines: [DescriptorBaseline]) throws {
        for baseline in baselines {
            guard try identity(of: baseline.descriptor.rawValue) == baseline.identity else {
                throw HomebrewContainmentCoordinatorError.invalidState
            }
        }
    }

    private func identity(of descriptor: Int32) throws -> FileIdentity {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw HomebrewContainmentCoordinatorError.invalidState }
        return identity(info)
    }

    private func identity(_ info: stat) -> FileIdentity {
        FileIdentity(device: UInt64(info.st_dev), inode: UInt64(info.st_ino), mode: info.st_mode,
                     size: info.st_size, modifiedAt: info.st_mtimespec, changedAt: info.st_ctimespec)
    }

    private func appendFrame(_ value: Data, to output: inout Data) throws {
        guard value.count <= Int(UInt32.max) else { throw HomebrewContainmentCoordinatorError.invalidState }
        var length = UInt32(value.count).bigEndian
        withUnsafeBytes(of: &length) { output.append(contentsOf: $0) }
        output.append(value)
    }

    private struct BinaryArtifactSpec {
        let sourceComponents: [String]
        let sourcePath: String
        let targetName: String
    }

    private enum SupportedReceiptShape {
        case app(appName: String, wrapperExecutables: [String])
        case binaries([BinaryArtifactSpec])
    }

    private static func supportedReceiptShape(from artifacts: [[String: Any]]) throws -> SupportedReceiptShape {
        var appNames: [String] = []
        var wrapperExecutables: [String] = []
        var binaries: [BinaryArtifactSpec] = []
        for artifact in artifacts {
            guard artifact.count == 1, let (key, value) = artifact.first else {
                throw HomebrewContainmentCoordinatorError.invalidState
            }
            switch key {
            case "app":
                guard let names = value as? [String], names.count == 1,
                      let name = names.first, Self.safeGreedyCaskArtifactName(name) else {
                    throw HomebrewContainmentCoordinatorError.invalidState
                }
                appNames.append(name)
            case "command_wrapper":
                guard let values = value as? [Any], let name = values.first as? String,
                      Self.safeGreedyCaskArtifactName(name), values.count == 2 else {
                    throw HomebrewContainmentCoordinatorError.invalidState
                }
                guard let descriptor = values[1] as? [String: Any], descriptor.count == 1,
                      let executable = descriptor["executable"] as? String,
                      executable.utf8.first == 0x2F else {
                    throw HomebrewContainmentCoordinatorError.invalidState
                }
                wrapperExecutables.append(executable)
            case "binary":
                binaries.append(try Self.parseBinaryArtifact(value))
            case "zap": guard value is [[String: Any]] else {
                throw HomebrewContainmentCoordinatorError.invalidState
            }
            default: throw HomebrewContainmentCoordinatorError.invalidState
            }
        }
        if !appNames.isEmpty {
            guard appNames.count == 1, let appName = appNames.first, binaries.isEmpty else {
                throw HomebrewContainmentCoordinatorError.invalidState
            }
            return .app(appName: appName, wrapperExecutables: wrapperExecutables)
        }
        guard !binaries.isEmpty, wrapperExecutables.isEmpty, binaries.count <= Self.maximumEntries else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        let targetKeys = Set(binaries.map { Data($0.targetName.utf8) })
        let sourceKeys = Set(binaries.map { Data($0.sourcePath.utf8) })
        guard targetKeys.count == binaries.count, sourceKeys.count == binaries.count else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        let sorted = binaries.sorted { lhs, rhs in
            let lhsTarget = Data(lhs.targetName.utf8)
            let rhsTarget = Data(rhs.targetName.utf8)
            if lhsTarget != rhsTarget { return lhsTarget.lexicographicallyPrecedes(rhsTarget) }
            return Data(lhs.sourcePath.utf8).lexicographicallyPrecedes(Data(rhs.sourcePath.utf8))
        }
        return .binaries(sorted)
    }

    private static func parseBinaryArtifact(_ value: Any) throws -> BinaryArtifactSpec {
        guard let values = value as? [Any],
              values.count == 1 || values.count == 2,
              let rawSource = values[0] as? String,
              !rawSource.isEmpty,
              rawSource.utf8.first != 0x2F,
              rawSource.utf8.first != 0x7E
        else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        let components = rawSource.unicodeScalars.split(separator: "/", omittingEmptySubsequences: false)
            .map(String.init)
        guard !components.isEmpty,
              components.count <= Self.maximumPhysicalDepth,
              rawSource.lengthOfBytes(using: .utf8) <= Self.maximumRelativePathBytes,
              components.allSatisfy(Self.safeGreedyCaskPathComponent),
              let defaultTarget = components.last
        else {
            throw HomebrewContainmentCoordinatorError.invalidState
        }
        let targetName: String
        if values.count == 2 {
            guard let options = values[1] as? [String: Any],
                  options.count == 1,
                  let explicitTarget = options["target"] as? String,
                  Self.safeGreedyCaskArtifactName(explicitTarget)
            else {
                throw HomebrewContainmentCoordinatorError.invalidState
            }
            targetName = explicitTarget
        } else {
            targetName = defaultTarget
        }
        return BinaryArtifactSpec(
            sourceComponents: components,
            sourcePath: rawSource,
            targetName: targetName
        )
    }

    private static func directoryEntryName(_ entry: UnsafeMutablePointer<dirent>) -> String? {
        let capacity = MemoryLayout.size(ofValue: entry.pointee.d_name)
        return withUnsafePointer(to: &entry.pointee.d_name) {
            $0.withMemoryRebound(to: UInt8.self, capacity: capacity) {
                let bytes = UnsafeBufferPointer(start: $0, count: capacity)
                guard let terminator = bytes.firstIndex(of: 0) else { return nil }
                return String(bytes: bytes[..<terminator], encoding: .utf8)
            }
        }
    }

private static func greedyCaskToken(from identity: String) -> String? {
    let parts = identity.unicodeScalars.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
    guard parts.count == 3, parts[0] == "homebrew", parts[1] == "cask", !parts[2].isEmpty,
          parts[2].allSatisfy({ $0.isLetter || $0.isNumber || $0 == "@" || $0 == "-" || $0 == "." || $0 == "+" })
    else { return nil }
    return String(parts[2])
}

static func safeGreedyCaskArtifactName(_ name: String) -> Bool {
    !name.isEmpty && !name.utf8.contains(0x2F) && !name.utf8.contains(0x5C) && !name.utf8.contains(0) && name != "." && name != ".."
}

private static func safeGreedyCaskPathComponent(_ value: String) -> Bool {
    Self.safeGreedyCaskArtifactName(value)
}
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

/// Why a forwarded local change ran nothing for a reason other than package
/// policy. The raw value is the executor's one-line answer to the daemon. It is
/// local IPC, not a protocol containment report outcome.
package enum HomebrewContainmentLocalAnswer: String, Equatable, Sendable {
    /// An installed formula with no newer version. Not recorded.
    case alreadyCurrent = "formula-already-current"
    /// An upgrade of a formula that is not installed. Not recorded.
    case notInstalled = "formula-not-installed"
    /// The selected customer mirror does not take this command-line change.
    case refusedByPackageMirror = "package-mirror-refused"
}

package struct HomebrewContainmentExecutionResult: Equatable, Sendable {
    package let outcome: HomebrewContainmentOutcomeV1
    package let report: HomebrewContainmentReportV1?
    package let reportDeliveryPending: Bool
    package let greedyCaskArtifactWitness: HomebrewGreedyCaskArtifactWitness
    package let mirrorRefusal: HomebrewMirrorLaunchRefusal?
    package let localWritesDenied: Bool
    package let localAnswer: HomebrewContainmentLocalAnswer?

    static let fleetLocalWritesRefusal = Self(outcome: .targetDenied, report: nil, localWritesDenied: true)

    init(pendingReport: HomebrewContainmentReportV1) {
        self.init(outcome: pendingReport.outcome, report: pendingReport, reportDeliveryPending: true)
    }

    package init(
        outcome: HomebrewContainmentOutcomeV1,
        report: HomebrewContainmentReportV1?,
        reportDeliveryPending: Bool = false,
        greedyCaskArtifactWitness: HomebrewGreedyCaskArtifactWitness = .notRequired,
        mirrorRefusal: HomebrewMirrorLaunchRefusal? = nil,
        localWritesDenied: Bool = false,
        localAnswer: HomebrewContainmentLocalAnswer? = nil
    ) {
        self.outcome = outcome
        self.report = report
        self.reportDeliveryPending = reportDeliveryPending
        self.greedyCaskArtifactWitness = greedyCaskArtifactWitness
        self.mirrorRefusal = mirrorRefusal
        self.localWritesDenied = localWritesDenied
        self.localAnswer = localAnswer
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
    case upgradeSafetyDeferred(retryAfterSeconds: UInt64, offerInvalidated: Bool)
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
    private let greedyCaskArtifactObserver: any HomebrewGreedyCaskArtifactObserving
    private let greedyCaskArtifactDiagnosticEmitter: any HomebrewGreedyCaskArtifactDiagnosticEmitting
    private let tapExecutor: TapOperationExecutor?
    private let tapEligibility: ManagedTapEligibility
    private let reportSink: any HomebrewContainmentReportSinking
    private let reportLatch: any HomebrewContainmentReportLatching
    private let endpointSecrets: any HomebrewEndpointSecretProviding
    private let licenceEvidenceCollector: HomebrewInstallCandidateLicenceEvidenceCollector?
    private let licenceEvidenceReporter: any HomebrewCandidateLicenceEvidenceReporting
    private let mirrorAdmission: any HomebrewMirrorAdmitting
    private let managedConfiguration: any HomebrewManagedConfigurationReading
    private let brewEnvironmentFiles: any HomebrewBrewEnvironmentFileChecking
    let upgradeSafetyGate: (any HomebrewUpgradeSafetyGating)?

    package init(
        policyProvider: any HomebrewPolicyEnforcementContextProviding,
        predictor: any HomebrewDependencyPlanPredicting,
        stateCollector: any HomebrewAuthoritativeStateCollecting,
        executor: any HomebrewFixedOperationExecuting,
        greedyCaskArtifactObserver: any HomebrewGreedyCaskArtifactObserving =
            DarwinHomebrewGreedyCaskArtifactObserver(),
        greedyCaskArtifactDiagnosticEmitter: any HomebrewGreedyCaskArtifactDiagnosticEmitting =
            DarwinHomebrewGreedyCaskArtifactDiagnosticEmitter(),
        tapExecutor: TapOperationExecutor? = nil,
        tapEligibility: ManagedTapEligibility = ManagedTapEligibility(),
        reportSink: any HomebrewContainmentReportSinking,
        endpointSecrets: any HomebrewEndpointSecretProviding = NoHomebrewEndpointSecrets(),
        licenceEvidenceCollector: HomebrewInstallCandidateLicenceEvidenceCollector? = nil,
        licenceEvidenceReporter: any HomebrewCandidateLicenceEvidenceReporting =
            NoCandidateLicenceEvidenceReporter(),
        reportLatch: any HomebrewContainmentReportLatching =
            VolatileHomebrewContainmentReportLatch(),
        // Required: every composition chooses its mirror admission, so no
        // production coordinator can silently run without one.
        mirrorAdmission: any HomebrewMirrorAdmitting,
        // The store the process runner projects into every brew child.
        managedConfiguration: any HomebrewManagedConfigurationReading = DarwinHomebrewConfigurationStore(),
        // The brew.env files Homebrew loads after the environment.
        brewEnvironmentFiles: any HomebrewBrewEnvironmentFileChecking = DarwinHomebrewBrewEnvironmentFileChecker(),
        upgradeSafetyGate: (any HomebrewUpgradeSafetyGating)? = nil
    ) {
        self.policyProvider = policyProvider
        self.predictor = predictor
        self.stateCollector = stateCollector
        self.executor = executor
        self.greedyCaskArtifactObserver = greedyCaskArtifactObserver
        self.greedyCaskArtifactDiagnosticEmitter = greedyCaskArtifactDiagnosticEmitter
        self.tapExecutor = tapExecutor
        self.tapEligibility = tapEligibility
        self.reportSink = reportSink
        self.endpointSecrets = endpointSecrets
        self.licenceEvidenceCollector = licenceEvidenceCollector
        self.licenceEvidenceReporter = licenceEvidenceReporter
        self.reportLatch = reportLatch
        self.mirrorAdmission = mirrorAdmission
        self.managedConfiguration = managedConfiguration
        self.brewEnvironmentFiles = brewEnvironmentFiles
        self.upgradeSafetyGate = upgradeSafetyGate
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

    // A managed script takes the same sole-operation gate as a package
    // mutation and runs only from the policy read inside it. It gains no
    // package authority: the plan's runner is a separate, non-root capability.
    package func executeNextManagedScript(
        _ plan: ManagedScriptRunPlan, excluding attempted: Set<String>
    ) async throws -> ManagedScriptRun? {
        guard !isOperationInProgress else { throw HomebrewContainmentCoordinatorError.operationInProgress }
        isOperationInProgress = true
        defer { isOperationInProgress = false }
        let policy = try await policyProvider.enforcementContext()
        guard let start = try await plan.startNext(in: policy, excluding: attempted, provider: policyProvider) else {
            return nil
        }
        let binding = ManagedScriptRunBinding(
            instanceId: policy.instanceId,
            deviceId: policy.deviceId,
            effectiveRevision: policy.effectiveRevision,
            runId: UUID().uuidString.lowercased(),
            startedAt: start.startedAt
        )
        let result = await Self.run(start.script, with: plan.runner)
        return ManagedScriptRun(binding: binding, result: result)
    }

    // Refuse unavailable contexts before handing anything to the runner.
    private static func run(
        _ script: ManagedScript, with runner: any ManagedScriptRunning
    ) async -> ManagedScriptResult {
        guard script.permitsServiceAccountExecution else {
            return ManagedScriptResult(script: script, outcome: .refused(.contextUnavailable))
        }
        return await runner.run(script)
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
        try reportLatch.retain(
            report,
            origin: .remote(operationID: UUID(uuidString: offer.operationId))
        )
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

    /// The forwarded batch holds the invocation lease. It must check the
    /// pending latch and cached policy even if there are no outdated targets.
    package func refusalBeforeCollectingTargets() async throws -> HomebrewContainmentExecutionResult? {
        if let pending = try reportLatch.pendingReport() {
            return HomebrewContainmentExecutionResult(pendingReport: pending)
        }
        guard let policy = try? await policyProvider.enforcementContext() else {
            return HomebrewContainmentExecutionResult(outcome: .policyUnavailableOrCorrupt, report: nil)
        }
        return policy.localHomebrewWrites == .deny ? .fleetLocalWritesRefusal : nil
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

        // A mutation request never doubles as a delivery attempt: the scheduled
        // run and remote recovery own delivery, each under the invocation gate.
        if let pendingReport = try reportLatch.pendingReport() {
            return HomebrewContainmentExecutionResult(pendingReport: pendingReport)
        }

        let forwardedLocal = !scheduledReconciliation && activeRemoteOperation == nil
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
        if forwardedLocal, policy.localHomebrewWrites == .deny { return .fleetLocalWritesRefusal }
        // The operation network boundary (owner decision P6). While a customer
        // mirror assignment is retained, every brew run of this operation (the
        // state reads, prediction, re-prediction, licence evidence and the
        // launch) is confined to the mirror by the process runner. Establish
        // it before the first of them, so a remote operation refuses with a
        // named reason rather than failing somewhere inside one of those runs.
        let mirrorRequest = activeRemoteOperation.map { remoteOperation in
            HomebrewMirrorAdmissionRequest(
                operationID: remoteOperation.operationID.uuidString.lowercased(),
                deliveryAttemptID: remoteOperation.deliveryAttemptID.uuidString.lowercased(),
                offerDigest: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
                    remoteOperation.canonicalOfferDigest
                ),
                operation: operation,
                target: target
            )
        }
        let networkBoundary: HomebrewNetworkBoundary
        if let mirrorRequest {
            networkBoundary = await mirrorAdmission.networkBoundary(for: mirrorRequest)
        } else {
            networkBoundary = await mirrorAdmission.networkBoundary(converging: false)
        }
        // The mirror is formula-bottle-only: a cask install or upgrade cannot
        // be served by it and is refused atomically (protocol batch
        // 2026-08-17 section 4). A managed configuration that would take
        // Homebrew off the mirror, or demands attestation verification the
        // boundary cannot carry, is refused the same way.
        let mirrorRefusesTarget: Bool
        if case .mirror = networkBoundary {
            mirrorRefusesTarget = (target.kind == .cask && (operation == .install || operation == .upgrade))
                || !managedConfigurationRunsUnderMirror(operation)
        } else {
            mirrorRefusesTarget = false
        }
        if let mirrorRequest {
            if networkBoundary == .unavailable {
                return try await refuseUnavailableMirror(for: mirrorRequest)
            }
            if mirrorRefusesTarget {
                return try await persistRemotePrelaunchFailure(
                    .mirrorAdmissionRefused,
                    outcome: .targetDenied
                )
            }
        }
        var preState: HomebrewAuthoritativePackageState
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

        // As Homebrew answers it: an upgrade with nothing to upgrade is not a
        // policy decision, so none is recorded. A package the policy does not
        // admit is left to the authorisation below.
        if forwardedLocal, operation == .upgrade, target.kind == .formula,
           admission(for: target, using: policy) == .admitted
        {
            let entry = preState.entries.first { $0.reference == target }
            if entry == nil {
                return HomebrewContainmentExecutionResult(
                    outcome: .preStateChanged, report: nil, localAnswer: .notInstalled
                )
            }
            if entry?.isOutdated == false {
                return HomebrewContainmentExecutionResult(
                    outcome: .executedContained, report: nil, localAnswer: .alreadyCurrent
                )
            }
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
            if let remoteOperation = activeRemoteOperation {
                await upgradeSafetyGate?.closeOfferIfActive(
                    operation: remoteOperation,
                    currentPolicy: policy,
                    fallbackReason: .supersededOperationInvalidated
                )
            }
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
        // A scheduled or local install has no operation tuple the control
        // plane could admit, so a selected customer mirror refuses it rather
        // than letting Homebrew fetch upstream (macos-agent #284).
        if activeRemoteOperation == nil,
           !(await mirrorAdmission.localOperationPermitted(operation: operation, target: target))
        {
            return Self.refusedByPackageMirror(try await record(
                outcome: .targetDenied,
                executionID: executionID,
                operation: operation,
                target: target,
                policy: policy,
                planDigest: targetOnlyPlanDigest,
                preState: preState
            ))
        }
        if activeRemoteOperation == nil, networkBoundary == .unavailable || mirrorRefusesTarget {
            let result = try await record(
                outcome: mirrorRefusesTarget ? .targetDenied : .containmentUnknown,
                executionID: executionID,
                operation: operation,
                target: target,
                policy: policy,
                planDigest: targetOnlyPlanDigest,
                preState: preState
            )
            return mirrorRefusesTarget ? Self.refusedByPackageMirror(result) : result
        }

        // Homebrew would start, fail and leave only a generic failure, so refuse first. The report has
        // no field for the cause, so the log carries it.
        if operation == .upgrade, target.kind == .cask,
           let refusal = greedyCaskArtifactObserver.replacementRefusal(target: target)
        {
            if let remoteOperation = activeRemoteOperation {
                await upgradeSafetyGate?.closeOfferIfActive(
                    operation: remoteOperation,
                    currentPolicy: policy,
                    fallbackReason: .supersededOperationInvalidated
                )
            }
            Logger(subsystem: "app.brewmdm", category: "containment").error(
                """
                cask-upgrade-refused reason=app-not-replaceable cask=\(target.identity, privacy: .public) \
                app=\(refusal.appName, privacy: .public) blocked=\(refusal.blockedItem, privacy: .public) \
                owner_uid=\(refusal.ownerUID, privacy: .public)
                """
            )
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

        if Self.requiresGreedyCaskArtifactEvidence(
            operation: operation,
            target: target,
            preState: preState,
            caskUpgradePolicy: caskUpgradePolicy
        ), !greedyCaskArtifactObserver.canObserve(target: target) {
            if let remoteOperation = activeRemoteOperation {
                await upgradeSafetyGate?.closeOfferIfActive(
                    operation: remoteOperation,
                    currentPolicy: policy,
                    fallbackReason: .supersededOperationInvalidated
                )
            }
            greedyCaskArtifactDiagnosticEmitter.emit(
                HomebrewGreedyCaskArtifactWitness.unavailable.nativeDiagnostic
            )
            return try await record(
                outcome: .predictionUnavailableOrAmbiguous,
                executionID: executionID,
                operation: operation,
                target: target,
                policy: policy,
                planDigest: targetOnlyPlanDigest,
                preState: preState,
                greedyCaskArtifactWitness: .unavailable
            )
        }

        var upgradeSafetyToken: HomebrewUpgradeSafetyProceedToken?
        if let remoteOperation = activeRemoteOperation {
            upgradeSafetyToken = try await evaluateUpgradeSafetyBeforePreflight(
                operation: remoteOperation,
                policy: policy
            )
        }

        // Every refusal above comes first, and a mirrored Mac clones nothing
        // from a public remote.
        if networkBoundary == .publicDefault,
           await addTrustedTapIfAbsent(operation: operation, target: target, policy: policy)
        {
            // A new tap can change what Homebrew reports as outdated.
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
        let admittedCeilings = policy.versionCeilings
        let planAuthorized = planIsAuthorized(
            plan,
            requestedOperation: requestedOperation,
            policy: policy,
            state: preState,
            scheduledReconciliation: scheduledReconciliation
        )
        guard planAuthorized, let initialExecutor = await executorForPlan(plan, policy: policy) else {
            // A failed probe exits before the normal second policy read. Use
            // the current local refusal, never retry or admit the failed plan.
            if forwardedLocal, planAuthorized, admittedCeilings != nil {
                let revalidate = policyRevalidation(policy, forwardedLocal: true)
                do {
                    try await revalidate()
                } catch PolicyLaunchGuard.Refusal.localWritesDenied {
                    return .fleetLocalWritesRefusal
                } catch {
                    return HomebrewContainmentExecutionResult(outcome: .policyUnavailableOrCorrupt, report: nil)
                }
            }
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
        if forwardedLocal, policy.localHomebrewWrites == .deny { return .fleetLocalWritesRefusal }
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

        // Changed limits need a fresh resolution, not a verdict based on
        // versions checked against the superseded limits.
        guard policy.versionCeilings == admittedCeilings else {
            return try await record(
                outcome: .policyUnavailableOrCorrupt, executionID: executionID, operation: operation,
                target: target, policy: policy, planDigest: planDigest, preState: preState
            )
        }

        // Local and scheduled requests can be reauthorised under a newer
        // envelope. Both the final resolution and the spawn must use that
        // decision. A remote request remains bound to its exact offer.
        let admittedExecutor: any HomebrewFixedOperationExecuting
        if activeRemoteOperation == nil, let native = initialExecutor as? MacOSHomebrewFixedOperationExecutor {
            admittedExecutor = native.binding(
                policy.launchGuard, revalidatePolicy: policyRevalidation(policy, forwardedLocal: forwardedLocal)
            )
        } else {
            admittedExecutor = initialExecutor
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

        // The control plane binds the grant to this delivery attempt before
        // start. Keep it in memory for the post-start checks and actual spawn.
        var admittedMirror: HomebrewVerifiedMirrorAdmission?
        if let mirrorRequest {
            switch await mirrorAdmission.admit(mirrorRequest) {
            case .noMirror:
                // An assignment withdrawn during prediction does not authorise
                // a switch to a public formula install or upgrade in this run.
                if case .mirror = networkBoundary,
                   target.kind == .formula, operation == .install || operation == .upgrade
                {
                    return try await persistRemotePrelaunchFailure(
                        .mirrorAdmissionUnavailable,
                        outcome: .containmentUnknown
                    )
                }
            case .admitted(let admission):
                // Identical URLs can serve a new assignment and plan. Only an
                // admission under the assignment used for prediction can proceed.
                guard networkBoundary == .mirror(admission.boundary),
                      executor is any HomebrewLaunchBoundFixedOperationCapturing
                else {
                    return try await persistRemotePrelaunchFailure(
                        .mirrorAdmissionUnavailable,
                        outcome: .containmentUnknown
                    )
                }
                do {
                    try admission.revalidate(for: mirrorRequest)
                } catch HomebrewMirrorLaunchRefusal.refused {
                    return try await persistRemotePrelaunchFailure(.mirrorAdmissionRefused, outcome: .targetDenied)
                } catch {
                    return try await refuseUnavailableMirror(for: mirrorRequest)
                }
                admittedMirror = admission
            case .refused:
                return try await persistRemotePrelaunchFailure(
                    .mirrorAdmissionRefused,
                    outcome: .targetDenied
                )
            case .unavailable:
                return try await refuseUnavailableMirror(for: mirrorRequest)
            }
        }

        if let remoteOperation = activeRemoteOperation,
           let activeRemoteCommitter
        {
            if upgradeSafetyToken != nil {
                upgradeSafetyToken = try await recheckUpgradeSafetyBeforeStart(
                    operation: remoteOperation,
                    policy: policy
                )
            }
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
            await recordUpgradeSafetyStarted(
                operation: remoteOperation,
                token: upgradeSafetyToken,
                committer: activeRemoteCommitter
            )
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
            try reportLatch.retain(reservedReport, origin: retainedReportOrigin)
        } catch {
            if isRemoteStartAccepted {
                return try await persistRemoteTerminalFailure(
                    .reportConstructionOrReservationUnavailable
                )
            }
            throw error
        }

        let requiresGreedyCaskArtifactEvidence = Self.requiresGreedyCaskArtifactEvidence(
            operation: operation,
            target: target,
            preState: immediatePreState,
            caskUpgradePolicy: caskUpgradePolicy
        )
        var greedyCaskArtifactWitness: HomebrewGreedyCaskArtifactWitness =
            requiresGreedyCaskArtifactEvidence ? .unavailable : .notRequired

        let executionSucceeded: Bool
        if let activeRemoteCommitter,
           let captureExecutor = admittedExecutor as? any HomebrewFixedOperationOutputCapturing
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
                  launchPolicy.versionCeilings == admittedCeilings,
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
                // Secrets are delivered only after the start, so a binding
                // that would take Homebrew off the mirror ends the operation
                // here as a denial, and nothing launches.
                let staged = try? await endpointSecrets.stage(for: remoteOperation)
                if case .mirror = networkBoundary, let staged,
                   HomebrewMirrorNetworkBoundary.refusal(secretBindingNames: staged.environment.keys) != nil
                {
                    return try await record(
                        outcome: .targetDenied,
                        executionID: executionID,
                        operation: operation,
                        target: target,
                        policy: policy,
                        planDigest: planDigest,
                        preState: preState,
                        reservedReport: reservedReport
                    )
                }
                do {
                    guard let staged else { throw HomebrewEndpointSecretContextError.invalidDelivery }
                    secretContext = try staged.addingMirrorAdmission(admittedMirror)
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
            let launchObservation = requiresGreedyCaskArtifactEvidence
                ? HomebrewGreedyCaskArtifactLaunchObservationRequest(
                    target: target, observer: greedyCaskArtifactObserver
                )
                : nil
            if let launchBoundExecutor = admittedExecutor as? any HomebrewLaunchBoundFixedOperationCapturing {
                let result: HomebrewFixedOperationCaptureResult
                do {
                    if let mirrorRequest { try admittedMirror?.revalidate(for: mirrorRequest) }
                    result = await launchBoundExecutor.executeCapturing(
                        operation: operation,
                        target: target,
                        caskUpgradePolicy: caskUpgradePolicy,
                        secretContext: secretContext,
                        launchObservation: launchObservation
                    )
                } catch {
                    let refusal = (error as? HomebrewMirrorLaunchRefusal) ?? .unavailable
                    result = .init(capture: .init(mirrorRefusal: refusal), greedyCaskArtifactWitness: .notRequired)
                }
                activeRemoteOutputCapture = result.capture
                executionSucceeded = result.capture.succeeded
                greedyCaskArtifactWitness = result.greedyCaskArtifactWitness
            } else {
                // A legacy capture executor cannot bind evidence to its child launch.
                // It may run, but a required witness stays unavailable and cannot pass.
                let capture = await captureExecutor.executeCapturing(
                    operation: operation,
                    target: target,
                    caskUpgradePolicy: caskUpgradePolicy,
                    secretContext: secretContext
                )
                activeRemoteOutputCapture = capture
                executionSucceeded = capture.succeeded
            }
        } else {
            do {
                try await admittedExecutor.execute(
                    operation: operation,
                    target: target,
                    caskUpgradePolicy: caskUpgradePolicy
                )
                executionSucceeded = true
            } catch HomebrewMutationProcessError.invalidDependencyPlan {
                return try await record(
                    outcome: .predictedMemberDenied, executionID: executionID, operation: operation,
                    target: target, policy: policy, planDigest: planDigest, preState: preState, reservedReport: reservedReport
                )
            } catch let refusal as PolicyLaunchGuard.Refusal {
                // No process started. Finish the reserved report rather than
                // misreporting a policy transition as a failed brew child.
                // A newly selected ceiling invalidates the old authorisation
                // but cannot prohibit removing a package.
                let stale = refusal == .unavailable || (refusal == .localWritesDenied && !forwardedLocal)
                    || (refusal == .packageDenied && operation == .uninstall)
                let result = try await record(
                    outcome: stale ? .policyUnavailableOrCorrupt : .targetDenied,
                    executionID: executionID, operation: operation, target: target, policy: policy,
                    planDigest: planDigest, preState: preState, reservedReport: reservedReport
                )
                guard forwardedLocal, refusal == .localWritesDenied, !result.reportDeliveryPending else { return result }
                return HomebrewContainmentExecutionResult(outcome: result.outcome, report: result.report, localWritesDenied: true)
            } catch {
                executionSucceeded = false
            }
        }

        if let refusal = activeRemoteOutputCapture?.policyRefusal {
            return try await record(
                outcome: refusal == .memberDenied ? .predictedMemberDenied : .policyUnavailableOrCorrupt,
                executionID: executionID, operation: operation, target: target, policy: policy,
                planDigest: planDigest, preState: preState, reservedReport: reservedReport
            )
        }

        if let refusal = activeRemoteOutputCapture?.mirrorRefusal {
            // The failure wire vocabulary reserves mirror reasons for prestart.
            // Keep the exact name locally; finish the existing terminal report,
            // output and result sequence once start has been accepted.
            Logger(subsystem: "app.brewmdm", category: "containment").notice(
                "\(refusal.rawValue, privacy: .public)"
            )
            return try await record(
                outcome: refusal == .refused ? .targetDenied : .containmentUnknown,
                executionID: executionID,
                operation: operation,
                target: target,
                policy: policy,
                planDigest: planDigest,
                preState: preState,
                reservedReport: reservedReport
            )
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
                greedyCaskArtifactWitness: requiresGreedyCaskArtifactEvidence ? .unavailable : .notRequired,
                reservedReport: reservedReport
            )
        }

        if requiresGreedyCaskArtifactEvidence {
            greedyCaskArtifactDiagnosticEmitter.emit(greedyCaskArtifactWitness.nativeDiagnostic)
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
        } else if greedyCaskArtifactWitness == .unavailable {
            outcome = .containmentUnknown
        } else if executionSucceeded, targetPostconditionSatisfied,
                  Self.greedyCaskArtifactEvidenceAllowsSuccess(greedyCaskArtifactWitness),
                  !unexpectedChanges.isEmpty
        {
            outcome = .executedWithAdmittedDivergence
        } else if executionSucceeded, targetPostconditionSatisfied,
                  Self.greedyCaskArtifactEvidenceAllowsSuccess(greedyCaskArtifactWitness) {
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
            greedyCaskArtifactWitness: greedyCaskArtifactWitness,
            reservedReport: reservedReport
        )
    }

    package func flushPendingReport() async throws -> HomebrewContainmentExecutionResult? {
        guard !isOperationInProgress else {
            throw HomebrewContainmentCoordinatorError.operationInProgress
        }
        isOperationInProgress = true
        defer { isOperationInProgress = false }
        return try await flushPendingReportWithoutLease(remoteCommitter: nil)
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

    private var retainedReportOrigin: HomebrewContainmentReportOrigin {
        if let activeRemoteOperation {
            return .remote(operationID: activeRemoteOperation.operationID)
        }
        return .localOrScheduled
    }

    private func flushPendingReportWithoutLease(
        remoteCommitter: (any HomebrewContainmentRemoteExecutionCommitting)?
    ) async throws -> HomebrewContainmentExecutionResult?
    {
        guard let pendingRecord = try reportLatch.pendingRecord() else { return nil }
        let pendingReport = pendingRecord.report
        let pendingResult = HomebrewContainmentExecutionResult(
            outcome: pendingReport.outcome,
            report: pendingReport,
            reportDeliveryPending: true
        )
        if pendingRecord.origin == .localOrScheduled {
            // No remote result depends on this report, so the receipt alone
            // settles it. The caller holds the invocation gate.
            do {
                try await reportSink.submit(pendingReport)
            } catch {
                return pendingResult
            }
            try reportLatch.clear(pendingReport)
            return nil
        }
        // A remote report, or a record with no origin, is delivered only with
        // its journal witness so the result-commit ordering cannot be bypassed.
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

    /// The containment report stays as recorded; only the local answer says
    /// that the mirror, not package policy, refused the change.
    private static func refusedByPackageMirror(
        _ result: HomebrewContainmentExecutionResult
    ) -> HomebrewContainmentExecutionResult {
        guard !result.reportDeliveryPending else { return result }
        return HomebrewContainmentExecutionResult(
            outcome: result.outcome, report: result.report, localAnswer: .refusedByPackageMirror
        )
    }

    /// Homebrew will not dry-run a formula from a tap it does not have. Add a
    /// tap the signed policy trusts, from the remote that policy signed. Only an
    /// absent tap: Homebrew refuses to add over an existing repository. A failed
    /// add is left for the prediction to report. True when an add was tried.
    private func addTrustedTapIfAbsent(
        operation: HomebrewPolicyOperationV1,
        target: HomebrewPackageReferenceV1,
        policy: PolicyEnforcementContext
    ) async -> Bool {
        let components = target.identity.unicodeScalars.split(separator: "/").map(String.init)
        guard let tapExecutor, target.kind == .formula, operation == .install || operation == .upgrade,
              components.count == 3, components[0] != "homebrew"
        else { return false }
        let name = "\(components[0])/\(components[1])"
        guard let entry = policy.tapTrust?.first(where: { $0.identity == name }),
              tapEligibility.reference(for: entry) != nil,
              tapEligibility.installedRemote(name) == .notInstalled
        else { return false }
        try? await tapExecutor.execute(name: name, remote: entry.remote)
        return true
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

    private func executorForPlan(
        _ plan: HomebrewDependencyPlanV2, policy: PolicyEnforcementContext
    ) async -> (any HomebrewFixedOperationExecuting)? {
        // Bind even an unconstrained admission: a first ceiling may arrive
        // during setup. Non-native executors cannot resolve capped versions.
        guard let native = executor as? MacOSHomebrewFixedOperationExecutor else {
            return policy.versionCeilings == nil || plan.operation == .uninstall ? executor : nil
        }
        let bound = native.binding(policy.launchGuard)
        guard let ceilings = policy.versionCeilings, plan.operation != .uninstall else { return bound }
        return try? await bound.admitting(
            plan: plan, ceilings: ceilings, revalidatePolicy: policyRevalidation(policy, forwardedLocal: false)
        )
    }

    private func policyRevalidation(
        _ admitted: PolicyEnforcementContext, forwardedLocal: Bool
    ) -> @Sendable () async throws -> Void {
        { [policyProvider] in
            guard let latest = try? await policyProvider.enforcementContext() else {
                throw PolicyLaunchGuard.Refusal.unavailable
            }
            if forwardedLocal, latest.localHomebrewWrites == .deny { throw PolicyLaunchGuard.Refusal.localWritesDenied }
            guard latest.authenticatedEnvelopeDigest == admitted.authenticatedEnvelopeDigest else {
                throw PolicyLaunchGuard.Refusal.unavailable
            }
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

    private static func requiresGreedyCaskArtifactEvidence(
        operation: HomebrewPolicyOperationV1,
        target: HomebrewPackageReferenceV1,
        preState: HomebrewAuthoritativePackageState,
        caskUpgradePolicy: HomebrewCaskUpgradePolicyV1?
    ) -> Bool {
        guard operation == .upgrade,
              target.kind == .cask,
              caskUpgradePolicy == .includeSelfUpdating,
              let preEntry = preState.entries.first(where: { $0.reference == target })
        else { return false }
        return !preEntry.isOutdated && preEntry.isOutdatedGreedy
    }

    private static func greedyCaskArtifactEvidenceAllowsSuccess(
        _ witness: HomebrewGreedyCaskArtifactWitness
    ) -> Bool {
        switch witness {
        case .notRequired, .changed:
            true
        case .unavailable, .unchanged:
            false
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
        greedyCaskArtifactWitness: HomebrewGreedyCaskArtifactWitness = .notRequired,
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
                        reportDeliveryPending: true,
                        greedyCaskArtifactWitness: greedyCaskArtifactWitness,
                        mirrorRefusal: activeRemoteOutputCapture?.mirrorRefusal
                    )
                }
            }
        } else {
            do {
                try reportLatch.retain(report, origin: retainedReportOrigin)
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
            reportDeliveryPending: true,
            greedyCaskArtifactWitness: greedyCaskArtifactWitness,
            mirrorRefusal: activeRemoteOutputCapture?.mirrorRefusal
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
        return HomebrewContainmentExecutionResult(
            outcome: outcome,
            report: report,
            greedyCaskArtifactWitness: greedyCaskArtifactWitness,
            mirrorRefusal: activeRemoteOutputCapture?.mirrorRefusal
        )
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

    private func refuseUnavailableMirror(
        for request: HomebrewMirrorAdmissionRequest
    ) async throws -> HomebrewContainmentExecutionResult {
        let result = try await persistRemotePrelaunchFailure(.mirrorAdmissionUnavailable, outcome: .containmentUnknown)
        await mirrorAdmission.completeWithdrawalAfterRefusal(for: request)
        return result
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

    /// Whether the managed Homebrew configuration can run this operation
    /// under a mirror boundary. A configuration that cannot be read is not
    /// assumed safe.
    private func managedConfigurationRunsUnderMirror(_ operation: HomebrewPolicyOperationV1) -> Bool {
        guard let environment = try? managedConfiguration.managedEnvironment() else { return false }
        return HomebrewMirrorNetworkBoundary.refusal(managedConfiguration: environment, operation: operation) == nil
            && brewEnvironmentFiles.refusal(managedEnvironment: environment) == nil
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
