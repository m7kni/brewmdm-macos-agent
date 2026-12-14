import BrewMDMProtocol
import Foundation

public enum BrewMDMDaemonUpgradeDeferralState: String, Equatable, Sendable {
  case deferredBlockingProcess = "deferred-blocking-process"
  case deferredQuietHours = "deferred-quiet-hours"
  case notificationGrace = "notification-grace"
  case detectionUnavailable = "detection-unavailable"
  case deadlineBlockedDetectionUnavailable = "deadline-blocked-detection-unavailable"
  case deadlineForced = "deadline-forced"
  case deadlineStarted = "deadline-started"

  public var isActionable: Bool {
    switch self {
    case .deferredBlockingProcess, .deferredQuietHours, .notificationGrace,
         .detectionUnavailable, .deadlineBlockedDetectionUnavailable, .deadlineForced:
      true
    case .deadlineStarted:
      false
    }
  }
}

public enum BrewMDMDaemonUpgradeDeadlineDisposition: String, Equatable, Sendable {
  case notReached = "not-reached"
  case blockedDetectionUnavailable = "blocked-detection-unavailable"
  case forced
}

/// Read-only daemon-local summary of a deferred or post-deadline upgrade.
/// Never carries remote operation, delivery-attempt, deferral, or requirement IDs.
public struct BrewMDMDaemonUpgradeDeferralSummary: Equatable, Sendable {
  /// Daemon-local opaque identity. Never a remote operation, deferral, or requirement ID.
  public let presentationID: UUID
  public let targetKind: HomebrewPackageKindV1
  public let targetIdentity: String
  public let targetVersion: String
  public let state: BrewMDMDaemonUpgradeDeferralState
  public let deadlineDisposition: BrewMDMDaemonUpgradeDeadlineDisposition
  public let deadlineAt: UInt64?
  public let deferralCount: UInt64
  public let observedBlockingProcessCount: UInt64?
  public let nextEvaluationAt: UInt64?
  public let notificationGraceEndsAt: UInt64?
  public let observedAt: UInt64

  public init(
    presentationID: UUID,
    targetKind: HomebrewPackageKindV1,
    targetIdentity: String,
    targetVersion: String,
    state: BrewMDMDaemonUpgradeDeferralState,
    deadlineDisposition: BrewMDMDaemonUpgradeDeadlineDisposition,
    deadlineAt: UInt64? = nil,
    deferralCount: UInt64 = 0,
    observedBlockingProcessCount: UInt64? = nil,
    nextEvaluationAt: UInt64? = nil,
    notificationGraceEndsAt: UInt64? = nil,
    observedAt: UInt64
  ) throws {
    let maxUnix = UpgradeSafetyLimitsV1.maximumUnixSeconds
    let reference = HomebrewPackageReferenceV1(kind: targetKind, identity: targetIdentity)
    guard !targetIdentity.isEmpty,
      UInt64(targetIdentity.utf8.count) <= CommandLimitsV1.packageIdentityUtf8Bytes,
      (try? canonicalizeHomebrewPackageReferencesV1([reference])) == [reference],
      !targetVersion.isEmpty,
      UInt64(targetVersion.utf8.count) <= UpgradeSafetyPolicyLimitsV2.upgradeSafetyTargetVersionUtf8Bytes,
      deferralCount <= UpgradeSafetyLimitsV1.maximumDeferralCount,
      observedBlockingProcessCount.map({
        $0 <= UpgradeSafetyPolicyLimitsV2.blockingProcessIdentifiersPerPackage
      }) ?? true,
      deadlineAt.map({ $0 <= maxUnix }) ?? true,
      nextEvaluationAt.map({ $0 <= maxUnix }) ?? true,
      notificationGraceEndsAt.map({ $0 <= maxUnix }) ?? true,
      observedAt <= maxUnix
    else {
      throw BrewMDMDaemonStatusError.invalidSnapshot
    }
    if deadlineAt == nil {
      guard deadlineDisposition == .notReached,
        state != .deadlineForced,
        state != .deadlineBlockedDetectionUnavailable,
        state != .deadlineStarted
      else {
        throw BrewMDMDaemonStatusError.invalidSnapshot
      }
    }
    if state == .deadlineForced || state == .deadlineStarted {
      guard deadlineDisposition == .forced else {
        throw BrewMDMDaemonStatusError.invalidSnapshot
      }
    }
    if state == .deadlineBlockedDetectionUnavailable {
      guard deadlineDisposition != .notReached else {
        throw BrewMDMDaemonStatusError.invalidSnapshot
      }
    }
    self.presentationID = presentationID
    self.targetKind = targetKind
    self.targetIdentity = targetIdentity
    self.targetVersion = targetVersion
    self.state = state
    self.deadlineDisposition = deadlineDisposition
    self.deadlineAt = deadlineAt
    self.deferralCount = deferralCount
    self.observedBlockingProcessCount = observedBlockingProcessCount
    self.nextEvaluationAt = nextEvaluationAt
    self.notificationGraceEndsAt = notificationGraceEndsAt
    self.observedAt = observedAt
  }
}

extension BrewMDMDaemonStatusXPCReply {
  static func decodeUpgradeDeferrals(
    _ coder: NSCoder
  ) -> [BrewMDMDaemonUpgradeDeferralSummary]? {
    guard coder.containsValue(forKey: "upgradeDeferrals.count") else {
      return []
    }
    let count = coder.decodeInteger(forKey: "upgradeDeferrals.count")
    guard count >= 0, count <= Int(CompanionAppRuntimeLimitsV1.operationHistoryEntryCount) else {
      return nil
    }
    var values: [BrewMDMDaemonUpgradeDeferralSummary] = []
    values.reserveCapacity(count)
    for index in 0 ..< count {
      guard let item = decodeUpgradeDeferral(coder, prefix: "upgradeDeferrals.\(index)") else {
        return nil
      }
      values.append(item)
    }
    return values
  }

  static func encodeUpgradeDeferrals(
    _ values: [BrewMDMDaemonUpgradeDeferralSummary],
    coder: NSCoder
  ) {
    coder.encode(values.count, forKey: "upgradeDeferrals.count")
    for (index, item) in values.enumerated() {
      encodeUpgradeDeferral(item, coder: coder, prefix: "upgradeDeferrals.\(index)")
    }
  }

  private static func decodeUpgradeDeferral(
    _ coder: NSCoder,
    prefix: String
  ) -> BrewMDMDaemonUpgradeDeferralSummary? {
    guard
      let presentationID = coder.decodeObject(
        of: NSUUID.self,
        forKey: "\(prefix).presentationID"
      ) as UUID?,
      let rawKind = coder.decodeObject(
        of: NSString.self,
        forKey: "\(prefix).targetKind"
      ) as String?,
      let targetKind = HomebrewPackageKindV1(rawValue: rawKind),
      let targetIdentity = coder.decodeObject(
        of: NSString.self,
        forKey: "\(prefix).targetIdentity"
      ) as String?,
      let targetVersion = coder.decodeObject(
        of: NSString.self,
        forKey: "\(prefix).targetVersion"
      ) as String?,
      let rawState = coder.decodeObject(
        of: NSString.self,
        forKey: "\(prefix).state"
      ) as String?,
      let state = BrewMDMDaemonUpgradeDeferralState(rawValue: rawState),
      let rawDisposition = coder.decodeObject(
        of: NSString.self,
        forKey: "\(prefix).deadlineDisposition"
      ) as String?,
      let deadlineDisposition = BrewMDMDaemonUpgradeDeadlineDisposition(rawValue: rawDisposition),
      let deferralCount = decodeRequiredUnsigned(coder, key: "\(prefix).deferralCount"),
      let observedAt = decodeRequiredUnsigned(coder, key: "\(prefix).observedAt"),
      let deadlineAt = decodeOptionalUnsigned(coder, key: "\(prefix).deadlineAt"),
      let blockingCount = decodeOptionalUnsigned(
        coder,
        key: "\(prefix).observedBlockingProcessCount"
      ),
      let nextEvaluationAt = decodeOptionalUnsigned(coder, key: "\(prefix).nextEvaluationAt"),
      let graceEndsAt = decodeOptionalUnsigned(coder, key: "\(prefix).notificationGraceEndsAt")
    else {
      return nil
    }
    return try? BrewMDMDaemonUpgradeDeferralSummary(
      presentationID: presentationID,
      targetKind: targetKind,
      targetIdentity: targetIdentity,
      targetVersion: targetVersion,
      state: state,
      deadlineDisposition: deadlineDisposition,
      deadlineAt: deadlineAt,
      deferralCount: deferralCount,
      observedBlockingProcessCount: blockingCount,
      nextEvaluationAt: nextEvaluationAt,
      notificationGraceEndsAt: graceEndsAt,
      observedAt: observedAt
    )
  }

  private static func encodeUpgradeDeferral(
    _ item: BrewMDMDaemonUpgradeDeferralSummary,
    coder: NSCoder,
    prefix: String
  ) {
    coder.encode(item.presentationID as NSUUID, forKey: "\(prefix).presentationID")
    coder.encode(item.targetKind.rawValue as NSString, forKey: "\(prefix).targetKind")
    coder.encode(item.targetIdentity as NSString, forKey: "\(prefix).targetIdentity")
    coder.encode(item.targetVersion as NSString, forKey: "\(prefix).targetVersion")
    coder.encode(item.state.rawValue as NSString, forKey: "\(prefix).state")
    coder.encode(
      item.deadlineDisposition.rawValue as NSString,
      forKey: "\(prefix).deadlineDisposition"
    )
    coder.encode(NSNumber(value: item.deferralCount), forKey: "\(prefix).deferralCount")
    coder.encode(NSNumber(value: item.observedAt), forKey: "\(prefix).observedAt")
    if let deadlineAt = item.deadlineAt {
      coder.encode(NSNumber(value: deadlineAt), forKey: "\(prefix).deadlineAt")
    }
    if let blockingCount = item.observedBlockingProcessCount {
      coder.encode(
        NSNumber(value: blockingCount),
        forKey: "\(prefix).observedBlockingProcessCount"
      )
    }
    if let nextEvaluationAt = item.nextEvaluationAt {
      coder.encode(NSNumber(value: nextEvaluationAt), forKey: "\(prefix).nextEvaluationAt")
    }
    if let graceEndsAt = item.notificationGraceEndsAt {
      coder.encode(NSNumber(value: graceEndsAt), forKey: "\(prefix).notificationGraceEndsAt")
    }
  }

  private static func decodeRequiredUnsigned(_ coder: NSCoder, key: String) -> UInt64? {
    guard coder.containsValue(forKey: key),
      let number = coder.decodeObject(of: NSNumber.self, forKey: key),
      CFGetTypeID(number) != CFBooleanGetTypeID()
    else { return nil }
    let raw = number.stringValue
    guard let value = UInt64(raw), String(value) == raw else { return nil }
    return value
  }

  private static func decodeOptionalUnsigned(_ coder: NSCoder, key: String) -> UInt64?? {
    guard coder.containsValue(forKey: key) else { return .some(nil) }
    guard let value = decodeRequiredUnsigned(coder, key: key) else { return nil }
    return .some(value)
  }
}
