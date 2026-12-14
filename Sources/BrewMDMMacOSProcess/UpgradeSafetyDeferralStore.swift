import BrewMDMProtocol
import CryptoKit
import Darwin
import Foundation
import Synchronization

package struct UpgradeSafetyOfferBinding: Codable, Equatable, Sendable {
    package let instanceID: String
    package let deviceID: String
    package let operationID: String
    package let deliveryAttemptID: String
    package let offerDigest: String
    package let policyIdentity: UpgradeSafetyPolicyIdentityV1
    package let package: UpgradeSafetyPackageReferenceV1
    package let targetVersion: String
    package let upgradeRequirementID: String
    package let deadlineAt: UInt64?

    package init(
        instanceID: String,
        deviceID: String,
        operationID: String,
        deliveryAttemptID: String,
        offerDigest: String,
        policyIdentity: UpgradeSafetyPolicyIdentityV1,
        package: UpgradeSafetyPackageReferenceV1,
        targetVersion: String,
        upgradeRequirementID: String,
        deadlineAt: UInt64?
    ) {
        self.instanceID = instanceID
        self.deviceID = deviceID
        self.operationID = operationID
        self.deliveryAttemptID = deliveryAttemptID
        self.offerDigest = offerDigest
        self.policyIdentity = policyIdentity
        self.package = package
        self.targetVersion = targetVersion
        self.upgradeRequirementID = upgradeRequirementID
        self.deadlineAt = deadlineAt
    }
}

package struct UpgradeSafetyStatusInput: Sendable {
    package let deferralID: String
    package let sequence: UInt64
    package let previousStatusDigest: String?
    package let binding: UpgradeSafetyOfferBinding
    package let deadlineDisposition: UpgradeSafetyDeadlineDispositionV1
    package let state: UpgradeSafetyStateV1
    package let deferralCount: UInt64
    package let observedBlockingProcesses: [UpgradeSafetyObservedBlockingProcessV1]?
    package let observedAt: UInt64
    package let nextEvaluationAt: UInt64?
    package let notificationGraceStartedAt: UInt64?
    package let operationStartReceiptAcceptedAt: UInt64?

    package init(
        deferralID: String,
        sequence: UInt64,
        previousStatusDigest: String?,
        binding: UpgradeSafetyOfferBinding,
        deadlineDisposition: UpgradeSafetyDeadlineDispositionV1,
        state: UpgradeSafetyStateV1,
        deferralCount: UInt64,
        observedBlockingProcesses: [UpgradeSafetyObservedBlockingProcessV1]?,
        observedAt: UInt64,
        nextEvaluationAt: UInt64?,
        notificationGraceStartedAt: UInt64?,
        operationStartReceiptAcceptedAt: UInt64?
    ) {
        self.deferralID = deferralID
        self.sequence = sequence
        self.previousStatusDigest = previousStatusDigest
        self.binding = binding
        self.deadlineDisposition = deadlineDisposition
        self.state = state
        self.deferralCount = deferralCount
        self.observedBlockingProcesses = observedBlockingProcesses
        self.observedAt = observedAt
        self.nextEvaluationAt = nextEvaluationAt
        self.notificationGraceStartedAt = notificationGraceStartedAt
        self.operationStartReceiptAcceptedAt = operationStartReceiptAcceptedAt
    }
}

package enum UpgradeSafetyStatusWireEncoder {
    package static let schemaID = "urn:brewmdm:protocol:upgrade-safety-status:v1"

    /// Encodes one upgrade-safety status into canonical wire bytes, computing its
    /// `statusDigest` and validating the result with `UpgradeSafetyProtocolV1.decodeStatus`.
    package static func encode(
        _ input: UpgradeSafetyStatusInput
    ) throws -> (status: UpgradeSafetyStatusV1, wireBytes: Data) {
        let null = NSNull()
        let processes: Any = input.observedBlockingProcesses?.map {
            ["kind": $0.kind, "value": $0.value]
        } ?? null
        let processCount: Any = input.observedBlockingProcesses.map { UInt64($0.count) } ?? null

        var object: [String: Any] = [
            "schemaId": schemaID,
            "protocolVersion": UpgradeSafetyLimitsV1.protocolVersion,
            "deferralId": input.deferralID,
            "sequence": input.sequence,
            "previousStatusDigest": input.previousStatusDigest ?? null,
            "instanceId": input.binding.instanceID,
            "deviceId": input.binding.deviceID,
            "operationId": input.binding.operationID,
            "deliveryAttemptId": input.binding.deliveryAttemptID,
            "offerDigest": input.binding.offerDigest,
            "policyIdentity": [
                "effectiveRevision": input.binding.policyIdentity.effectiveRevision,
                "authenticatedEnvelopeDigest": input.binding.policyIdentity.authenticatedEnvelopeDigest,
            ],
            "package": [
                "kind": input.binding.package.kind.rawValue,
                "identity": input.binding.package.identity,
            ],
            "targetVersion": input.binding.targetVersion,
            "upgradeRequirementId": input.binding.upgradeRequirementID,
            "deadlineAt": input.binding.deadlineAt ?? null,
            "deadlineDisposition": input.deadlineDisposition.rawValue,
            "state": input.state.rawValue,
            "deferralCount": input.deferralCount,
            "observedBlockingProcesses": processes,
            "observedBlockingProcessCount": processCount,
            "observedAt": input.observedAt,
            "nextEvaluationAt": input.nextEvaluationAt ?? null,
            "notificationGraceStartedAt": input.notificationGraceStartedAt ?? null,
            "operationStartReceiptAcceptedAt": input.operationStartReceiptAcceptedAt ?? null,
        ]
        let preimage = try JSONSerialization.data(
            withJSONObject: object,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )
        let digest = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
            Data(SHA256.hash(data: preimage))
        )
        object["statusDigest"] = digest
        let wireBytes = try JSONSerialization.data(
            withJSONObject: object,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )
        let decoded = try UpgradeSafetyProtocolV1.decodeStatus(wireBytes)
        return (decoded, wireBytes)
    }
}

package enum UpgradeSafetyTimeZoneClock {
    /// Returns the local minute of day (`0...1439`) in the named IANA timezone,
    /// or `nil` when the timezone identifier is unknown so quiet hours fail closed.
    package static func minuteOfDay(
        at unixSeconds: UInt64,
        timeZoneIdentifier: String
    ) -> UInt64? {
        guard let timeZone = TimeZone(identifier: timeZoneIdentifier) else {
            return nil
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let date = Date(timeIntervalSince1970: TimeInterval(unixSeconds))
        let components = calendar.dateComponents([.hour, .minute], from: date)
        guard let hour = components.hour,
              let minute = components.minute,
              (0 ... 23).contains(hour),
              (0 ... 59).contains(minute)
        else {
            return nil
        }
        return UInt64(hour * 60 + minute)
    }
}

package struct UpgradeSafetyPendingDelivery: Codable, Equatable, Sendable {
    package let deferralID: String
    package let sequence: UInt64
    package let state: UpgradeSafetyStateV1
    package let statusDigest: String
    package let wireBytes: Data
}

package struct UpgradeSafetyActiveChainRecord: Codable, Equatable, Sendable {
    package let deferralID: String
    package let binding: UpgradeSafetyOfferBinding
    package var sequence: UInt64
    package var lastState: UpgradeSafetyStateV1
    package var lastStatusDigest: String
    package var deadlineDisposition: UpgradeSafetyDeadlineDispositionV1
    package var deferralCount: UInt64
    package var notificationGraceStartedAt: UInt64?
    package var nextLocalEvaluationAt: UInt64?
    package var lastObservedBlockingProcesses: [UpgradeSafetyObservedBlockingProcessV1]?
    package var lastObservedAt: UInt64
    package var conflictExhausted: Bool
}

package struct UpgradeSafetyRequirementRecord: Codable, Equatable, Sendable {
    package let presentationID: UUID
    package let packageKind: UpgradeSafetyPackageKindV1
    package let packageIdentity: String
    package var targetVersion: String
    package var upgradeRequirementID: String
    package var semanticDigest: String
    package var deadlineAt: UInt64?
    package var deadlineDisposition: UpgradeSafetyDeadlineDispositionV1
    package var deferralCount: UInt64
    package var notificationGraceStartedAt: UInt64?
    package var lastState: UpgradeSafetyStateV1
    package var lastObservedBlockingProcessCount: UInt64?
    package var lastObservedAt: UInt64
    package var nextLocalEvaluationAt: UInt64?
    package var activeChain: UpgradeSafetyActiveChainRecord?
}

package enum UpgradeSafetyCompanionDeferralState: String, Equatable, Sendable {
    case deferredBlockingProcess = "deferred-blocking-process"
    case deferredQuietHours = "deferred-quiet-hours"
    case notificationGrace = "notification-grace"
    case detectionUnavailable = "detection-unavailable"
    case deadlineBlockedDetectionUnavailable = "deadline-blocked-detection-unavailable"
    case deadlineForced = "deadline-forced"
    case deadlineStarted = "deadline-started"
}

package struct UpgradeSafetyCompanionProjection: Equatable, Sendable {
    package let presentationID: UUID
    package let targetKind: HomebrewPackageKindV1
    package let targetIdentity: String
    package let targetVersion: String
    package let state: UpgradeSafetyCompanionDeferralState
    package let deadlineDisposition: UpgradeSafetyDeadlineDispositionV1
    package let deadlineAt: UInt64?
    package let deferralCount: UInt64
    package let observedBlockingProcessCount: UInt64?
    package let nextEvaluationAt: UInt64?
    package let notificationGraceEndsAt: UInt64?
    package let observedAt: UInt64
}

package struct UpgradeSafetyDeferralStoreState: Codable, Equatable, Sendable {
    package var schemaVersion: UInt64 = 1
    package var requirements: [String: UpgradeSafetyRequirementRecord] = [:]
    package var pendingDeliveries: [UpgradeSafetyPendingDelivery] = []

    package init(
        schemaVersion: UInt64 = 1,
        requirements: [String: UpgradeSafetyRequirementRecord] = [:],
        pendingDeliveries: [UpgradeSafetyPendingDelivery] = []
    ) {
        self.schemaVersion = schemaVersion
        self.requirements = requirements
        self.pendingDeliveries = pendingDeliveries
    }

    package func companionProjections(
        now: UInt64
    ) -> [UpgradeSafetyCompanionProjection] {
        let items: [UpgradeSafetyCompanionProjection] = requirements.values.compactMap { record in
            let projectedState = Self.companionState(for: record, now: now)
            guard let projectedState,
                  let targetKind = HomebrewPackageKindV1(rawValue: record.packageKind.rawValue)
            else {
                return nil
            }
            let graceEndsAt: UInt64?
            if let graceStart = record.notificationGraceStartedAt {
                let sum = graceStart.addingReportingOverflow(
                    UpgradeSafetyPolicyLimitsV2.notifyThenProceedGraceSeconds
                )
                graceEndsAt = min(
                    sum.overflow ? UInt64.max : sum.partialValue,
                    UpgradeSafetyLimitsV1.maximumUnixSeconds
                )
            } else {
                graceEndsAt = nil
            }
            return UpgradeSafetyCompanionProjection(
                presentationID: record.presentationID,
                targetKind: targetKind,
                targetIdentity: record.packageIdentity,
                targetVersion: record.targetVersion,
                state: projectedState,
                deadlineDisposition: record.deadlineDisposition,
                deadlineAt: record.deadlineAt,
                deferralCount: record.deferralCount,
                observedBlockingProcessCount: record.lastObservedBlockingProcessCount,
                nextEvaluationAt: record.nextLocalEvaluationAt,
                notificationGraceEndsAt: graceEndsAt,
                observedAt: record.lastObservedAt
            )
        }
        return Array(
            items.sorted { lhs, rhs in
                let leftDeadline = lhs.deadlineAt ?? UInt64.max
                let rightDeadline = rhs.deadlineAt ?? UInt64.max
                if leftDeadline != rightDeadline { return leftDeadline < rightDeadline }
                return lhs.targetIdentity < rhs.targetIdentity
            }.prefix(Int(CompanionAppRuntimeLimitsV1.operationHistoryEntryCount))
        )
    }

    private static func companionState(
        for record: UpgradeSafetyRequirementRecord,
        now: UInt64
    ) -> UpgradeSafetyCompanionDeferralState? {
        switch record.lastState {
        case .deferredBlockingProcess:
            return .deferredBlockingProcess
        case .deferredQuietHours:
            return .deferredQuietHours
        case .notificationGrace:
            // A policy change can clear the old grace before the replacement offer arrives.
            return record.notificationGraceStartedAt == nil ? nil : .notificationGrace
        case .detectionUnavailable:
            return .detectionUnavailable
        case .deadlineBlockedDetectionUnavailable:
            return .deadlineBlockedDetectionUnavailable
        case .deadlineForced:
            return .deadlineForced
        case .started where record.deadlineDisposition == .forced:
            return .deadlineStarted
        case .evaluating:
            if let graceStart = record.notificationGraceStartedAt {
                let sum = graceStart.addingReportingOverflow(
                    UpgradeSafetyPolicyLimitsV2.notifyThenProceedGraceSeconds
                )
                let graceEnd = sum.overflow ? UInt64.max : sum.partialValue
                if now < graceEnd {
                    return .notificationGrace
                }
            }
            return nil
        case .ready, .started, .supersededPolicyChanged,
             .cancelledRequirementRemoved, .supersededOperationInvalidated:
            return nil
        }
    }
}

package enum UpgradeSafetyDeferralStoreError: Error, Equatable, Sendable {
    case unreadable
    case persistenceFailure
}

package protocol UpgradeSafetyDeferralPersisting: Sendable {
    func load() throws -> UpgradeSafetyDeferralStoreState?
    func save(_ state: UpgradeSafetyDeferralStoreState) throws
}

/// Durable upgrade-safety deferral store in the service-account home.
/// Uses atomic sync-before-rename replacement matching `DarwinHomebrewMirrorAssignmentStore`.
package final class DarwinUpgradeSafetyDeferralStore: UpgradeSafetyDeferralPersisting, Sendable {
    private static let recordName = "upgrade-safety-deferrals.v1.json"
    private static let temporaryName = ".upgrade-safety-deferrals.v1.json.tmp"
    private static let maximumRecordBytes = 2 * 1024 * 1024
    private let directory: String
    private let lock = Mutex(())

    package init(directory: String = "/private/var/db/brewmdm") {
        self.directory = directory
    }

    package func load() throws -> UpgradeSafetyDeferralStoreState? {
        try lock.withLock { _ in
            guard let bytes = try readBytes() else { return nil }
            do {
                let state = try JSONDecoder().decode(UpgradeSafetyDeferralStoreState.self, from: bytes)
                guard state.schemaVersion == 1 else {
                    throw UpgradeSafetyDeferralStoreError.unreadable
                }
                return state
            } catch {
                throw UpgradeSafetyDeferralStoreError.unreadable
            }
        }
    }

    package func save(_ state: UpgradeSafetyDeferralStoreState) throws {
        try lock.withLock { _ in
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let bytes = try encoder.encode(state)
            guard bytes.count <= Self.maximumRecordBytes else {
                throw UpgradeSafetyDeferralStoreError.persistenceFailure
            }
            try persist(bytes)
        }
    }

    package func companionProjections(now: UInt64) -> [UpgradeSafetyCompanionProjection] {
        guard let state = try? load() else { return [] }
        return state.companionProjections(now: now)
    }

    private func persist(_ bytes: Data) throws {
        let directoryFD = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directoryFD >= 0 else {
            throw UpgradeSafetyDeferralStoreError.persistenceFailure
        }
        defer { _ = close(directoryFD) }
        _ = unlinkat(directoryFD, Self.temporaryName, 0)
        let fileFD = openat(
            directoryFD, Self.temporaryName,
            O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW | O_RESOLVE_BENEATH,
            S_IRUSR | S_IWUSR
        )
        guard fileFD >= 0 else {
            throw UpgradeSafetyDeferralStoreError.persistenceFailure
        }
        var published = false
        defer {
            _ = close(fileFD)
            if !published { _ = unlinkat(directoryFD, Self.temporaryName, 0) }
        }
        guard fchmod(fileFD, S_IRUSR | S_IWUSR) == 0 else {
            throw UpgradeSafetyDeferralStoreError.persistenceFailure
        }
        try bytes.withUnsafeBytes { raw in
            guard let baseAddress = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(
                    fileFD,
                    baseAddress.advanced(by: offset),
                    raw.count - offset
                )
                if written < 0, errno == EINTR { continue }
                guard written > 0 else {
                    throw UpgradeSafetyDeferralStoreError.persistenceFailure
                }
                offset += written
            }
        }
        guard fsync(fileFD) == 0,
              renameat(directoryFD, Self.temporaryName, directoryFD, Self.recordName) == 0
        else {
            throw UpgradeSafetyDeferralStoreError.persistenceFailure
        }
        published = true
        _ = fsync(directoryFD)
    }

    private func readBytes() throws -> Data? {
        let directoryFD = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directoryFD >= 0 else {
            if errno == ENOENT { return nil }
            throw UpgradeSafetyDeferralStoreError.unreadable
        }
        defer { _ = close(directoryFD) }
        let fileFD = openat(
            directoryFD, Self.recordName,
            O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW | O_RESOLVE_BENEATH
        )
        if fileFD < 0 {
            if errno == ENOENT { return nil }
            throw UpgradeSafetyDeferralStoreError.unreadable
        }
        defer { _ = close(fileFD) }
        var status = stat()
        guard fstat(fileFD, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFREG,
              status.st_size > 0,
              status.st_size <= Self.maximumRecordBytes
        else {
            throw UpgradeSafetyDeferralStoreError.unreadable
        }
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = Darwin.read(fileFD, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw UpgradeSafetyDeferralStoreError.unreadable }
            if count == 0 { break }
            guard bytes.count <= Self.maximumRecordBytes - count else {
                throw UpgradeSafetyDeferralStoreError.unreadable
            }
            bytes.append(buffer, count: count)
        }
        return bytes
    }
}

package final class InMemoryUpgradeSafetyDeferralStore: UpgradeSafetyDeferralPersisting, Sendable {
    private let state: Mutex<UpgradeSafetyDeferralStoreState?>

    package init(initial: UpgradeSafetyDeferralStoreState? = nil) {
        state = Mutex(initial)
    }

    package func load() throws -> UpgradeSafetyDeferralStoreState? {
        state.withLock { $0 }
    }

    package func save(_ value: UpgradeSafetyDeferralStoreState) throws {
        state.withLock { $0 = value }
    }
}
