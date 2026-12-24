import BrewMDMProtocol
import BrewMDMBuild
import Foundation

public enum BrewMDMDaemonStatusState: String, Equatable, Sendable {
  case starting
  /// Unenrolled, with neither a configuration file nor a forced managed preference.
  case notConfigured = "not-configured"
  case awaitingApproval = "awaiting-approval"
  case enrolled
  case enrolledNotConverging = "enrolled-not-converging"
  case failedClosed = "failed-closed"
}

/// Public, non-secret provenance suitable for companion presentation.
public enum BrewMDMEnrollmentApprovalSource: String, Equatable, Sendable {
  case interactive
  case organisationalAuthorisation = "organisational-authorisation"
}

public enum BrewMDMDaemonBlockingReason: String, Equatable, Sendable {
  case policyTrustUnavailable = "policy-trust-unavailable"
  case policyAuthorityChanged = "policy-authority-changed"
  case inventoryPublicationUnavailable = "inventory-publication-unavailable"
  /// The server has not accepted a change report, so package work waits.
  case reportDeliveryWaiting = "report-delivery-waiting"
}

public enum BrewMDMDaemonStatusError: Error, Equatable, Sendable {
  case invalidSnapshot
  case invalidMachServiceName
}

public enum BrewMDMDaemonComplianceState: String, Equatable, Sendable {
  case notEvaluated = "not-evaluated"
  case compliant
  case nonCompliant = "non-compliant"
}

public enum BrewMDMDaemonEndpointLogStreamState: String, Equatable, Sendable {
  case disabled
  case enabled
  case expired
  case neverConfigured = "never-configured"
  case constructionFailed = "construction-failed"
  case statusUnavailable = "status-unavailable"
}

public struct BrewMDMDaemonEndpointLogStreamStatus: Equatable, Sendable {
  public let state: BrewMDMDaemonEndpointLogStreamState
  public let expiresAt: UInt64?
  public let deliveryHealth: EndpointLogDeliveryHealthStateV1
  public let lastAcknowledgedSequence: UInt64

  public init(
    state: BrewMDMDaemonEndpointLogStreamState,
    expiresAt: UInt64? = nil,
    deliveryHealth: EndpointLogDeliveryHealthStateV1 = .healthy,
    lastAcknowledgedSequence: UInt64 = 0
  ) throws {
    let stateHasExpectedExpiry: Bool
    switch state {
    case .disabled, .neverConfigured, .constructionFailed, .statusUnavailable:
      stateHasExpectedExpiry = expiresAt == nil
    case .enabled, .expired:
      stateHasExpectedExpiry = expiresAt != nil
    }
    guard
      stateHasExpectedExpiry,
      ![.neverConfigured, .constructionFailed, .statusUnavailable].contains(state)
        || (deliveryHealth == .healthy && lastAcknowledgedSequence == 0),
      expiresAt.map({ $0 <= DeviceEnrollmentCommitmentV1Limits.maximumUnixSeconds }) ?? true
    else {
      throw BrewMDMDaemonStatusError.invalidSnapshot
    }
    self.state = state
    self.expiresAt = expiresAt
    self.deliveryHealth = deliveryHealth
    self.lastAcknowledgedSequence = lastAcknowledgedSequence
  }

  private static func validatedConstant(
    _ state: BrewMDMDaemonEndpointLogStreamState
  ) -> Self {
    do {
      return try Self(state: state)
    } catch {
      preconditionFailure("the constant daemon status must be valid: \(error)")
    }
  }

  public static let disabled = validatedConstant(.disabled)

  public static let neverConfigured = validatedConstant(.neverConfigured)

  public static let constructionFailed = validatedConstant(.constructionFailed)

  public static let statusUnavailable = validatedConstant(.statusUnavailable)

  public var health: EndpointLogDeliveryHealthStateV1 { deliveryHealth }

  public var lastAcknowledgedSequenceString: String {
    String(lastAcknowledgedSequence)
  }
}

public enum BrewMDMDaemonOperationState: String, Equatable, Sendable {
  case offered
  case running
  case succeeded
  case failed
  case cancelled
  case expired
  case denied

  public var isTerminal: Bool {
    switch self {
    case .offered, .running:
      false
    case .succeeded, .failed, .cancelled, .expired, .denied:
      true
    }
  }
}

public struct BrewMDMDaemonOperationSummary: Equatable, Sendable {
  /// Daemon-local opaque identity. It is never a remote operation or journal ID.
  public let presentationID: UUID
  public let operation: HomebrewPolicyOperationV1
  public let targetKind: HomebrewPackageKindV1
  public let targetIdentity: String
  public let state: BrewMDMDaemonOperationState
  public let finishedAt: UInt64?

  public init(
    presentationID: UUID,
    operation: HomebrewPolicyOperationV1,
    targetKind: HomebrewPackageKindV1,
    targetIdentity: String,
    state: BrewMDMDaemonOperationState,
    finishedAt: UInt64?
  ) throws {
    guard !targetIdentity.isEmpty,
      UInt64(targetIdentity.utf8.count) <= CommandLimitsV1.packageIdentityUtf8Bytes,
      targetKind != .cask || operation == .uninstall || operation == .upgrade,
      finishedAt.map({ $0 <= DeviceEnrollmentCommitmentV1Limits.maximumUnixSeconds })
        ?? true,
      state.isTerminal == (finishedAt != nil)
    else {
      throw BrewMDMDaemonStatusError.invalidSnapshot
    }
    self.presentationID = presentationID
    self.operation = operation
    self.targetKind = targetKind
    self.targetIdentity = targetIdentity
    self.state = state
    self.finishedAt = finishedAt
  }
}

/// A daemon-local Homebrew inventory version projected to the read-only companion.
public struct BrewMDMDaemonInstalledVersion: Equatable, Sendable {
  public let kind: HomebrewPackageKindV1
  public let identity: String
  public let version: String

  public init(kind: HomebrewPackageKindV1, identity: String, version: String) throws {
    guard version.utf8.count <= CompanionAppRuntimeLimitsV1.installedVersionStringBytes,
      (try? canonicalizeHomebrewPackageReferencesV1([
        HomebrewPackageReferenceV1(kind: kind, identity: identity)
      ])) == [HomebrewPackageReferenceV1(kind: kind, identity: identity)]
    else { throw BrewMDMDaemonStatusError.invalidSnapshot }
    self.kind = kind
    self.identity = identity
    self.version = version
  }
}

public struct BrewMDMDaemonStatusSnapshot: Equatable, Sendable {
  public let buildVariant: BrewMDMAgentBuildVariant
  public let state: BrewMDMDaemonStatusState
  public let blockingReason: BrewMDMDaemonBlockingReason?
  public let verificationURI: String?
  public let locatorCode: String?
  public let expiresAt: UInt64?
  public let locatorRotated: Bool
  public let lastCheckInAt: UInt64?
  public let compliance: BrewMDMDaemonComplianceState
  public let complianceOutcome: HomebrewContainmentOutcomeV1?
  public let activeOperation: BrewMDMDaemonOperationSummary?
  public let recentOperation: BrewMDMDaemonOperationSummary?
  public let operationHistory: [BrewMDMDaemonOperationSummary]
  public let installedVersions: [BrewMDMDaemonInstalledVersion]
  public let administratorContact: BrewMDMDaemonAdministratorContact?
  public let endpointLogStream: BrewMDMDaemonEndpointLogStreamStatus
  public let enrollmentApprovalSource: BrewMDMEnrollmentApprovalSource?
  /// Local observations only. Neither is an input to a policy decision.
  public package(set) var scriptRunning = false
  public package(set) var daemonVersion: String?
  public let upgradeDeferrals: [BrewMDMDaemonUpgradeDeferralSummary]

  public init(
    state: BrewMDMDaemonStatusState,
    enrollmentApprovalSource: BrewMDMEnrollmentApprovalSource? = nil
  ) {
    precondition(state != .awaitingApproval && state != .enrolledNotConverging)
    buildVariant = BrewMDMAgentBuild.variant
    self.state = state
    blockingReason = nil
    verificationURI = nil
    locatorCode = nil
    expiresAt = nil
    locatorRotated = false
    lastCheckInAt = nil
    compliance = .notEvaluated
    complianceOutcome = nil
    activeOperation = nil
    recentOperation = nil
    operationHistory = []
    installedVersions = []
    administratorContact = nil
    endpointLogStream = .statusUnavailable
    self.enrollmentApprovalSource = enrollmentApprovalSource
    upgradeDeferrals = []
  }

  public static func enrolled(
    lastCheckInAt: UInt64?,
    compliance: BrewMDMDaemonComplianceState,
    complianceOutcome: HomebrewContainmentOutcomeV1? = nil,
    activeOperation: BrewMDMDaemonOperationSummary?,
    recentOperation: BrewMDMDaemonOperationSummary?,
    operationHistory: [BrewMDMDaemonOperationSummary] = [],
    installedVersions: [BrewMDMDaemonInstalledVersion] = [],
    administratorContact: BrewMDMDaemonAdministratorContact? = nil,
    endpointLogStream: BrewMDMDaemonEndpointLogStreamStatus = .statusUnavailable,
    enrollmentApprovalSource: BrewMDMEnrollmentApprovalSource? = nil,
    upgradeDeferrals: [BrewMDMDaemonUpgradeDeferralSummary] = []
  ) throws -> Self {
    try status(
      state: .enrolled,
      lastCheckInAt: lastCheckInAt,
      compliance: compliance,
      complianceOutcome: complianceOutcome,
      activeOperation: activeOperation,
      recentOperation: recentOperation,
      operationHistory: operationHistory,
      installedVersions: installedVersions,
      administratorContact: administratorContact,
      endpointLogStream: endpointLogStream,
      enrollmentApprovalSource: enrollmentApprovalSource,
      upgradeDeferrals: upgradeDeferrals
    )
  }

  public static func notConverging(
    reason: BrewMDMDaemonBlockingReason
  ) throws -> Self {
    try status(
      state: .enrolledNotConverging,
      blockingReason: reason,
      lastCheckInAt: nil,
      compliance: .notEvaluated,
      activeOperation: nil,
      recentOperation: nil,
      operationHistory: [],
      installedVersions: []
    )
  }

  public static func status(
    state: BrewMDMDaemonStatusState,
    blockingReason: BrewMDMDaemonBlockingReason? = nil,
    lastCheckInAt: UInt64?,
    compliance: BrewMDMDaemonComplianceState,
    complianceOutcome: HomebrewContainmentOutcomeV1? = nil,
    activeOperation: BrewMDMDaemonOperationSummary?,
    recentOperation: BrewMDMDaemonOperationSummary?,
    operationHistory: [BrewMDMDaemonOperationSummary] = [],
    installedVersions: [BrewMDMDaemonInstalledVersion] = [],
    administratorContact: BrewMDMDaemonAdministratorContact? = nil,
    endpointLogStream: BrewMDMDaemonEndpointLogStreamStatus = .statusUnavailable,
    enrollmentApprovalSource: BrewMDMEnrollmentApprovalSource? = nil,
    upgradeDeferrals: [BrewMDMDaemonUpgradeDeferralSummary] = []
  ) throws -> Self {
    guard state != .awaitingApproval,
      (state == .enrolledNotConverging) == (blockingReason != nil),
      lastCheckInAt.map({ $0 <= DeviceEnrollmentCommitmentV1Limits.maximumUnixSeconds })
        ?? true,
      activeOperation?.state.isTerminal != true,
      recentOperation?.state.isTerminal != false,
      activeOperation == nil || recentOperation == nil
        || activeOperation?.presentationID != recentOperation?.presentationID,
      operationHistory.count <= Int(CompanionAppRuntimeLimitsV1.operationHistoryEntryCount),
      operationHistory.allSatisfy(\.state.isTerminal),
      Set(operationHistory.map(\.presentationID)).count == operationHistory.count,
      installedVersions.count <= Int(CompanionAppRuntimeLimitsV1.installedVersionEntryCount),
      upgradeDeferrals.count <= Int(CompanionAppRuntimeLimitsV1.operationHistoryEntryCount),
      Set(upgradeDeferrals.map(\.presentationID)).count == upgradeDeferrals.count,
      (administratorContact.map {
        $0.email.utf8.count <= EffectivePolicyV2Generated.administratorContactEmailUTF8Bytes
      } ?? true)
    else {
      throw BrewMDMDaemonStatusError.invalidSnapshot
    }
    return Self(
      state: state,
      blockingReason: blockingReason,
      lastCheckInAt: lastCheckInAt,
      compliance: compliance,
      complianceOutcome: complianceOutcome,
      activeOperation: activeOperation,
      recentOperation: recentOperation,
      operationHistory: operationHistory,
      installedVersions: installedVersions,
      administratorContact: administratorContact,
      endpointLogStream: endpointLogStream,
      enrollmentApprovalSource: enrollmentApprovalSource,
      upgradeDeferrals: upgradeDeferrals
    )
  }

  public static func awaitingApproval(
    verificationURI: String,
    locatorCode: String,
    expiresAt: UInt64,
    locatorRotated: Bool,
    endpointLogStream: BrewMDMDaemonEndpointLogStreamStatus = .statusUnavailable
  ) throws -> Self {
    guard
      verificationURI.utf8.count
        <= DeviceAuthenticationV2Limits.verificationUriUtf8Bytes,
      let uri = URL(string: verificationURI),
      uri.absoluteString == verificationURI,
      let components = URLComponents(url: uri, resolvingAgainstBaseURL: false),
      components.scheme?.lowercased() == "https",
      components.host?.isEmpty == false,
      components.user == nil,
      components.password == nil,
      components.fragment == nil,
      locatorCode.count == DeviceAuthenticationV2Limits.locatorCodeCharacters,
      locatorCode.range(
        of: "^[0-9A-HJKMNP-TV-Z]{\(DeviceAuthenticationV2Limits.locatorCodeCharacters)}$",
        options: .regularExpression
      ) != nil,
      expiresAt <= UInt64(DeviceAuthenticationV2Limits.maximumUnixSeconds)
    else {
      throw BrewMDMDaemonStatusError.invalidSnapshot
    }
    return Self(
      state: .awaitingApproval,
      verificationURI: verificationURI,
      locatorCode: locatorCode,
      expiresAt: expiresAt,
      locatorRotated: locatorRotated,
      endpointLogStream: endpointLogStream
    )
  }

  public var hasNoAuthorityMaterial: Bool { true }

  private init(
    state: BrewMDMDaemonStatusState,
    verificationURI: String,
    locatorCode: String,
    expiresAt: UInt64,
    locatorRotated: Bool,
    endpointLogStream: BrewMDMDaemonEndpointLogStreamStatus
  ) {
    buildVariant = BrewMDMAgentBuild.variant
    self.state = state
    blockingReason = nil
    self.verificationURI = verificationURI
    self.locatorCode = locatorCode
    self.expiresAt = expiresAt
    self.locatorRotated = locatorRotated
    lastCheckInAt = nil
    compliance = .notEvaluated
    complianceOutcome = nil
    activeOperation = nil
    recentOperation = nil
    operationHistory = []
    installedVersions = []
    administratorContact = nil
    self.endpointLogStream = endpointLogStream
    enrollmentApprovalSource = nil
    upgradeDeferrals = []
  }

  private init(
    state: BrewMDMDaemonStatusState,
    blockingReason: BrewMDMDaemonBlockingReason?,
    lastCheckInAt: UInt64?,
    compliance: BrewMDMDaemonComplianceState,
    complianceOutcome: HomebrewContainmentOutcomeV1?,
    activeOperation: BrewMDMDaemonOperationSummary?,
    recentOperation: BrewMDMDaemonOperationSummary?,
    operationHistory: [BrewMDMDaemonOperationSummary],
    installedVersions: [BrewMDMDaemonInstalledVersion],
    administratorContact: BrewMDMDaemonAdministratorContact?,
    endpointLogStream: BrewMDMDaemonEndpointLogStreamStatus,
    enrollmentApprovalSource: BrewMDMEnrollmentApprovalSource?,
    upgradeDeferrals: [BrewMDMDaemonUpgradeDeferralSummary]
  ) {
    buildVariant = BrewMDMAgentBuild.variant
    self.state = state
    self.blockingReason = blockingReason
    verificationURI = nil
    locatorCode = nil
    expiresAt = nil
    locatorRotated = false
    self.lastCheckInAt = lastCheckInAt
    self.compliance = compliance
    self.complianceOutcome = complianceOutcome
    self.activeOperation = activeOperation
    self.recentOperation = recentOperation
    self.operationHistory = operationHistory
    self.installedVersions = installedVersions
    self.administratorContact = administratorContact
    self.endpointLogStream = endpointLogStream
    self.enrollmentApprovalSource = enrollmentApprovalSource
    self.upgradeDeferrals = upgradeDeferrals
  }
}

public struct BrewMDMDaemonAdministratorContact: Equatable, Sendable {
  public let email: String

  public init(email: String) {
    self.email = email
  }
}

public struct BrewMDMDaemonStatusReply: Equatable, Sendable {
  public let requestIdentifier: UUID
  public let snapshot: BrewMDMDaemonStatusSnapshot
  /// Present only when the request asked for it and the daemon could provide one.
  public let diagnosticsLog: BrewMDMDaemonDiagnosticsLogExcerpt?
  /// Display-only persisted effective revision. Never included in a plain status poll.
  public let appliedPolicyRevision: UInt64?
  public let setupProgress: BrewMDMSetupProgress?
  /// Display only. Present only when the request asked for it.
  public let policyState: BrewMDMDaemonPolicyState?

  public init(
    requestIdentifier: UUID,
    snapshot: BrewMDMDaemonStatusSnapshot,
    diagnosticsLog: BrewMDMDaemonDiagnosticsLogExcerpt? = nil,
    appliedPolicyRevision: UInt64? = nil,
    setupProgress: BrewMDMSetupProgress? = nil,
    policyState: BrewMDMDaemonPolicyState? = nil
  ) {
    self.requestIdentifier = requestIdentifier
    self.snapshot = snapshot
    self.diagnosticsLog = diagnosticsLog
    self.appliedPolicyRevision = appliedPolicyRevision
    self.setupProgress = setupProgress
    self.policyState = policyState
  }
}

public enum BrewMDMDaemonStatusClientError: Error, Equatable, Sendable {
  case connectionUnavailable
  case replyMismatch
  case invalidReply
}

public enum BrewMDMDaemonSelfInstallClientError: Error, Equatable, Sendable {
  case connectionUnavailable
  case replyMismatch
  case invalidReply
  case denied
  case conflict
  case rateLimited
}

public enum BrewMDMDaemonStatusReplyValidator {
  public static func validate(
    _ reply: BrewMDMDaemonStatusReply,
    for requestIdentifier: UUID
  ) throws -> BrewMDMDaemonStatusSnapshot {
    guard reply.requestIdentifier == requestIdentifier else {
      throw BrewMDMDaemonStatusClientError.replyMismatch
    }
    return reply.snapshot
  }
}

public struct BrewMDMDaemonStatusMachServiceName: Equatable, Sendable {
  public let rawValue: String

  public init(_ rawValue: String) throws {
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-"))
    guard !rawValue.isEmpty,
      rawValue.unicodeScalars.allSatisfy(allowed.contains)
    else {
      throw BrewMDMDaemonStatusError.invalidMachServiceName
    }
    self.rawValue = rawValue
  }
}

public enum BrewMDMDaemonStatusContract {
  public static let machServiceName =
    "\(BrewMDMAgentBuild.variant.productIdentifierPrefix).daemon.status"
}

public struct BrewMDMLocalMacOSUser: Equatable, Sendable {
  public let uid: UInt64
  public let auditSessionID: Int64

  public init(uid: UInt64, auditSessionID: Int64) {
    self.uid = uid
    self.auditSessionID = auditSessionID
  }
}

public struct BrewMDMDaemonSelfInstallSubmission: Equatable, Sendable {
  public let requestIdentifier: UUID
  public let packageKind: HomebrewPackageKindV1
  public let packageIdentity: String
  public let localUser: BrewMDMLocalMacOSUser

  public init(
    requestIdentifier: UUID,
    packageKind: HomebrewPackageKindV1,
    packageIdentity: String,
    localUser: BrewMDMLocalMacOSUser
  ) {
    self.requestIdentifier = requestIdentifier
    self.packageKind = packageKind
    self.packageIdentity = packageIdentity
    self.localUser = localUser
  }
}

public enum BrewMDMDaemonSelfInstallResult: Equatable, Sendable {
  case accepted(operationIdentifier: UUID)
  case denied
  case conflict
  case rateLimited
  case unavailable
}

public protocol BrewMDMDaemonSelfInstallSubmitting: Sendable {
  func submitSelfInstall(
    _ submission: BrewMDMDaemonSelfInstallSubmission
  ) async -> BrewMDMDaemonSelfInstallResult
}

public protocol BrewMDMDaemonSelfInstallRequesting: Sendable {
  func selfInstall(
    packageKind: HomebrewPackageKindV1,
    packageIdentity: String
  ) async throws -> UUID
}

public protocol BrewMDMDaemonStatusRequesting: Sendable {
  func status() async throws -> BrewMDMDaemonStatusSnapshot
}

public protocol BrewMDMDaemonStatusProviding: Sendable {
  func daemonStatus() -> BrewMDMDaemonStatusSnapshot
}

@objc public protocol BrewMDMDaemonStatusXPCProtocol {
  func status(
    _ request: BrewMDMDaemonStatusXPCRequest,
    reply: @escaping (BrewMDMDaemonStatusXPCReply) -> Void
  )

  func commandLineTools(
    _ requestIdentifier: NSUUID,
    reply: @escaping (BrewMDMCommandLineToolsXPCReply) -> Void
  )

  func selfInstall(
    _ request: BrewMDMDaemonSelfInstallXPCRequest,
    reply: @escaping (BrewMDMDaemonSelfInstallXPCReply) -> Void
  )

  func catalogue(
    _ request: BrewMDMDaemonCatalogueXPCRequest,
    reply: @escaping (BrewMDMDaemonCatalogueXPCReply) -> Void
  )

  func catalogueRequest(
    _ request: BrewMDMDaemonCatalogueRequestXPCRequest,
    reply: @escaping (BrewMDMDaemonCatalogueXPCReply) -> Void
  )

  func managedCatalogue(
    _ request: BrewMDMManagedCatalogueQueryXPC,
    reply: @escaping (BrewMDMDaemonCatalogueXPCReply) -> Void
  )

  func managedCatalogueRequest(
    _ request: BrewMDMManagedCatalogueSelectionXPC,
    reply: @escaping (BrewMDMDaemonCatalogueXPCReply) -> Void
  )

  func managedCatalogueStoreRequest(
    _ request: BrewMDMManagedCatalogueStoreSelectionXPC,
    reply: @escaping (BrewMDMDaemonCatalogueXPCReply) -> Void
  )

  func companionNotices(reply: @escaping (Data?) -> Void)
  func pendingNativeUpdates(reply: @escaping (Data?) -> Void)

  func companionNoticeReceipt(
    _ messageIdentifier: NSUUID,
    acknowledged: Bool,
    reply: @escaping (Data?) -> Void
  )

  func localHomebrew(
    _ request: BrewMDMDaemonLocalHomebrewXPCRequest,
    reply: @escaping (BrewMDMDaemonLocalHomebrewXPCReply) -> Void
  )

  func localHomebrewRead(
    _ request: BrewMDMDaemonLocalHomebrewReadXPCRequest,
    reply: @escaping (BrewMDMDaemonLocalHomebrewReadXPCReply) -> Void
  )
}

public final class BrewMDMDaemonSelfInstallXPCRequest: NSObject, NSSecureCoding {
  public static let supportsSecureCoding = true
  public let requestIdentifier: UUID
  public let packageKind: HomebrewPackageKindV1
  public let packageIdentity: String

  public init(
    requestIdentifier: UUID,
    packageKind: HomebrewPackageKindV1,
    packageIdentity: String
  ) {
    self.requestIdentifier = requestIdentifier
    self.packageKind = packageKind
    self.packageIdentity = packageIdentity
  }

  public required init?(coder: NSCoder) {
    guard
      let identifier = coder.decodeObject(
        of: NSUUID.self,
        forKey: "requestIdentifier"
      ) as UUID?,
      let rawKind = coder.decodeObject(
        of: NSString.self,
        forKey: "packageKind"
      ) as String?,
      let kind = HomebrewPackageKindV1(rawValue: rawKind),
      let identity = coder.decodeObject(
        of: NSString.self,
        forKey: "packageIdentity"
      ) as String?,
      Self.validIdentity(identity)
    else {
      return nil
    }
    requestIdentifier = identifier
    packageKind = kind
    packageIdentity = identity
  }

  public func encode(with coder: NSCoder) {
    coder.encode(requestIdentifier as NSUUID, forKey: "requestIdentifier")
    coder.encode(packageKind.rawValue as NSString, forKey: "packageKind")
    coder.encode(packageIdentity as NSString, forKey: "packageIdentity")
  }

  public static func validIdentity(_ identity: String) -> Bool {
    !identity.isEmpty
      && UInt64(identity.utf8.count) <= CommandLimitsV1.packageIdentityUtf8Bytes
  }
}

public enum BrewMDMDaemonSelfInstallXPCOutcome: String, Equatable, Sendable {
  case accepted
  case denied
  case conflict
  case rateLimited = "rate-limited"
  case unavailable
}

public final class BrewMDMDaemonSelfInstallXPCReply: NSObject, NSSecureCoding {
  public static let supportsSecureCoding = true
  public let requestIdentifier: UUID
  public let outcome: BrewMDMDaemonSelfInstallXPCOutcome
  public let operationIdentifier: UUID?

  public init(
    requestIdentifier: UUID,
    outcome: BrewMDMDaemonSelfInstallXPCOutcome,
    operationIdentifier: UUID?
  ) {
    self.requestIdentifier = requestIdentifier
    self.outcome = outcome
    self.operationIdentifier = operationIdentifier
  }

  public required init?(coder: NSCoder) {
    guard
      let identifier = coder.decodeObject(
        of: NSUUID.self,
        forKey: "requestIdentifier"
      ) as UUID?,
      let rawOutcome = coder.decodeObject(
        of: NSString.self,
        forKey: "outcome"
      ) as String?,
      let outcome = BrewMDMDaemonSelfInstallXPCOutcome(rawValue: rawOutcome)
    else {
      return nil
    }
    let operationIdentifier =
      coder.decodeObject(
        of: NSUUID.self,
        forKey: "operationIdentifier"
      ) as UUID?
    guard (outcome == .accepted) == (operationIdentifier != nil) else { return nil }
    requestIdentifier = identifier
    self.outcome = outcome
    self.operationIdentifier = operationIdentifier
  }

  public func encode(with coder: NSCoder) {
    coder.encode(requestIdentifier as NSUUID, forKey: "requestIdentifier")
    coder.encode(outcome.rawValue as NSString, forKey: "outcome")
    coder.encode(operationIdentifier as NSUUID?, forKey: "operationIdentifier")
  }
}

public enum BrewMDMDaemonSelfInstallReplyValidator {
  public static func validate(
    _ reply: BrewMDMDaemonSelfInstallXPCReply,
    for requestIdentifier: UUID
  ) throws -> UUID {
    guard reply.requestIdentifier == requestIdentifier else {
      throw BrewMDMDaemonSelfInstallClientError.replyMismatch
    }
    switch reply.outcome {
    case .accepted:
      guard let operationIdentifier = reply.operationIdentifier else {
        throw BrewMDMDaemonSelfInstallClientError.invalidReply
      }
      return operationIdentifier
    case .denied:
      throw BrewMDMDaemonSelfInstallClientError.denied
    case .conflict:
      throw BrewMDMDaemonSelfInstallClientError.conflict
    case .rateLimited:
      throw BrewMDMDaemonSelfInstallClientError.rateLimited
    case .unavailable:
      throw BrewMDMDaemonSelfInstallClientError.connectionUnavailable
    }
  }
}

public final class BrewMDMDaemonStatusXPCRequest: NSObject, NSSecureCoding {
  public static let supportsSecureCoding = true
  public let requestIdentifier: UUID
  /// Asks the daemon to add its bounded, redacted log excerpt to the reply. Absent means no excerpt:
  /// the periodic status poll never triggers a log read.
  public let includeDiagnosticsLog: Bool
  public let includeSetupProgress: Bool
  public let includePolicyState: Bool

  public init(
    requestIdentifier: UUID,
    includeDiagnosticsLog: Bool = false,
    includeSetupProgress: Bool = false,
    includePolicyState: Bool = false
  ) {
    self.requestIdentifier = requestIdentifier
    self.includeDiagnosticsLog = includeDiagnosticsLog
    self.includeSetupProgress = includeSetupProgress
    self.includePolicyState = includePolicyState
  }

  public required init?(coder: NSCoder) {
    guard
      let identifier = coder.decodeObject(
        of: NSUUID.self,
        forKey: "requestIdentifier"
      ) as UUID?
    else {
      return nil
    }
    // Encoded only when true, as a number; any other shape under the key refuses the request.
    if coder.containsValue(forKey: "includeDiagnosticsLog") {
      guard
        let flag = coder.decodeObject(of: NSNumber.self, forKey: "includeDiagnosticsLog"),
        flag == NSNumber(value: true)
      else {
        return nil
      }
      includeDiagnosticsLog = true
    } else {
      includeDiagnosticsLog = false
    }
    if coder.containsValue(forKey: "includeSetupProgress") {
      guard let flag = coder.decodeObject(of: NSNumber.self, forKey: "includeSetupProgress"),
        flag == NSNumber(value: true), !includeDiagnosticsLog
      else { return nil }
      includeSetupProgress = true
    } else {
      includeSetupProgress = false
    }
    if coder.containsValue(forKey: "includePolicyState") {
      guard let flag = coder.decodeObject(of: NSNumber.self, forKey: "includePolicyState"),
        flag == NSNumber(value: true), !includeDiagnosticsLog, !includeSetupProgress
      else { return nil }
      includePolicyState = true
    } else {
      includePolicyState = false
    }
    requestIdentifier = identifier
  }

  public func encode(with coder: NSCoder) {
    coder.encode(requestIdentifier as NSUUID, forKey: "requestIdentifier")
    if includeDiagnosticsLog {
      coder.encode(NSNumber(value: true), forKey: "includeDiagnosticsLog")
    }
    if includeSetupProgress {
      coder.encode(NSNumber(value: true), forKey: "includeSetupProgress")
    }
    if includePolicyState {
      coder.encode(NSNumber(value: true), forKey: "includePolicyState")
    }
  }
}

public final class BrewMDMDaemonStatusXPCReply: NSObject, NSSecureCoding {
  public static let supportsSecureCoding = true
  public let requestIdentifier: UUID
  public let snapshot: BrewMDMDaemonStatusSnapshot
  public let diagnosticsLog: BrewMDMDaemonDiagnosticsLogExcerpt?
  public let appliedPolicyRevision: UInt64?
  public let setupProgress: BrewMDMSetupProgress?
  public let policyState: BrewMDMDaemonPolicyState?

  public init(
    requestIdentifier: UUID,
    snapshot: BrewMDMDaemonStatusSnapshot,
    diagnosticsLog: BrewMDMDaemonDiagnosticsLogExcerpt? = nil,
    appliedPolicyRevision: UInt64? = nil,
    setupProgress: BrewMDMSetupProgress? = nil,
    policyState: BrewMDMDaemonPolicyState? = nil
  ) {
    self.requestIdentifier = requestIdentifier
    self.snapshot = snapshot
    self.diagnosticsLog = diagnosticsLog
    self.appliedPolicyRevision = appliedPolicyRevision
    self.policyState = policyState
    self.setupProgress = snapshot.state.canReadSetupProgress ? setupProgress : nil
  }

  public required init?(coder: NSCoder) {
    let rawComplianceOutcome = coder.decodeObject(
      of: NSString.self,
      forKey: "complianceOutcome"
    ) as String?
    let rawEndpointLogStreamState = coder.decodeObject(
      of: NSString.self,
      forKey: "endpointLogStream.state"
    ) as String?
    let rawEndpointLogDeliveryHealth = coder.decodeObject(
      of: NSString.self,
      forKey: "endpointLogStream.deliveryHealth"
    ) as String?
    let rawEndpointLogLastAcknowledgedSequence = coder.decodeObject(
      of: NSString.self,
      forKey: "endpointLogStream.lastAcknowledgedSequence"
    ) as String?
    guard
      let identifier = coder.decodeObject(
        of: NSUUID.self,
        forKey: "requestIdentifier"
      ) as UUID?,
      let rawBuildVariant = coder.decodeObject(
        of: NSString.self,
        forKey: "buildVariant"
      ) as String?,
      let buildVariant = BrewMDMAgentBuildVariant(rawValue: rawBuildVariant),
      buildVariant == BrewMDMAgentBuild.variant,
      let rawState = coder.decodeObject(of: NSString.self, forKey: "state") as String?,
      let state = BrewMDMDaemonStatusState(rawValue: rawState),
      let rawCompliance = coder.decodeObject(
        of: NSString.self,
        forKey: "compliance"
      ) as String?,
      let compliance = BrewMDMDaemonComplianceState(rawValue: rawCompliance),
      let activeOperation = Self.decodeOperation(coder, prefix: "activeOperation"),
      let recentOperation = Self.decodeOperation(coder, prefix: "recentOperation"),
      let operationHistory = Self.decodeOperationHistory(coder),
      let installedVersions = Self.decodeInstalledVersions(coder),
      let upgradeDeferrals = Self.decodeUpgradeDeferrals(coder),
      let rawEndpointLogStreamState,
      let endpointLogStreamState = BrewMDMDaemonEndpointLogStreamState(
        rawValue: rawEndpointLogStreamState
      ),
      let rawEndpointLogDeliveryHealth,
      let endpointLogDeliveryHealth = EndpointLogDeliveryHealthStateV1(
        rawValue: rawEndpointLogDeliveryHealth
      ),
      let rawEndpointLogLastAcknowledgedSequence,
      let endpointLogLastAcknowledgedSequence = Self.decodeCanonicalUInt64(
        rawEndpointLogLastAcknowledgedSequence
      )
    else {
      return nil
    }
    let endpointLogStreamExpiresAt: UInt64?
    if coder.containsValue(forKey: "endpointLogStream.expiresAt") {
      guard
        let rawEndpointLogStreamExpiresAt = coder.decodeObject(
          of: NSNumber.self,
          forKey: "endpointLogStream.expiresAt"
        ),
        let decodedEndpointLogStreamExpiresAt = Self.decodeCanonicalUInt64(
          rawEndpointLogStreamExpiresAt
        )
      else {
        return nil
      }
      endpointLogStreamExpiresAt = decodedEndpointLogStreamExpiresAt
    } else {
      endpointLogStreamExpiresAt = nil
    }
    guard
      let endpointLogStream = try? BrewMDMDaemonEndpointLogStreamStatus(
        state: endpointLogStreamState,
        expiresAt: endpointLogStreamExpiresAt,
        deliveryHealth: endpointLogDeliveryHealth,
        lastAcknowledgedSequence: endpointLogLastAcknowledgedSequence
      )
    else {
      return nil
    }
    let complianceOutcome = rawComplianceOutcome.flatMap {
      HomebrewContainmentOutcomeV1(rawValue: $0)
    }
    let administratorContact = Self.decodeAdministratorContact(coder)
    guard rawComplianceOutcome == nil || complianceOutcome != nil else { return nil }
    let lastCheckInAt = coder.decodeObject(
      of: NSNumber.self,
      forKey: "lastCheckInAt"
    )?.uint64Value
    let rawBlockingReason = coder.decodeObject(
      of: NSString.self,
      forKey: "blockingReason"
    ) as String?
    let blockingReason = rawBlockingReason.flatMap(BrewMDMDaemonBlockingReason.init(rawValue:))
    guard rawBlockingReason == nil || blockingReason != nil else { return nil }
    let rawEnrollmentApprovalSource = coder.decodeObject(
      of: NSString.self,
      forKey: "enrollmentApprovalSource"
    ) as String?
    let enrollmentApprovalSource = rawEnrollmentApprovalSource.flatMap(
      BrewMDMEnrollmentApprovalSource.init(rawValue:)
    )
    guard rawEnrollmentApprovalSource == nil || enrollmentApprovalSource != nil else { return nil }
    var decoded: BrewMDMDaemonStatusSnapshot
    if state == .awaitingApproval {
      guard
        let uri = coder.decodeObject(
          of: NSString.self,
          forKey: "verificationURI"
        ) as String?,
        let code = coder.decodeObject(
          of: NSString.self,
          forKey: "locatorCode"
        ) as String?,
        let expiry = coder.decodeObject(of: NSNumber.self, forKey: "expiresAt"),
        lastCheckInAt == nil,
        blockingReason == nil,
        compliance == .notEvaluated,
        complianceOutcome == nil,
        activeOperation == nil,
        recentOperation == nil,
        operationHistory.isEmpty,
        upgradeDeferrals.isEmpty,
        administratorContact == nil,
        enrollmentApprovalSource == nil
      else {
        return nil
      }
      guard
        let snapshot = try? BrewMDMDaemonStatusSnapshot.awaitingApproval(
          verificationURI: uri,
          locatorCode: code,
          expiresAt: expiry.uint64Value,
          locatorRotated: coder.decodeBool(forKey: "locatorRotated"),
          endpointLogStream: endpointLogStream
        )
      else {
        return nil
      }
      decoded = snapshot
    } else {
      guard !coder.containsValue(forKey: "verificationURI"),
        !coder.containsValue(forKey: "locatorCode"),
        !coder.containsValue(forKey: "expiresAt"),
        !coder.decodeBool(forKey: "locatorRotated"),
        let snapshot = try? BrewMDMDaemonStatusSnapshot.status(
          state: state,
          blockingReason: blockingReason,
          lastCheckInAt: lastCheckInAt,
          compliance: compliance,
          complianceOutcome: complianceOutcome,
          activeOperation: activeOperation,
          recentOperation: recentOperation,
          operationHistory: operationHistory,
          installedVersions: installedVersions,
          administratorContact: administratorContact,
          endpointLogStream: endpointLogStream,
          enrollmentApprovalSource: enrollmentApprovalSource,
          upgradeDeferrals: upgradeDeferrals
        )
      else {
        return nil
      }
      decoded = snapshot
    }
    guard let diagnostics = Self.decodeDiagnostics(coder) else { return nil }
    if coder.containsValue(forKey: "policyState") {
      guard
        let raw = coder.decodeObject(of: NSString.self, forKey: "policyState") as String?,
        let decodedPolicyState = BrewMDMDaemonPolicyState(rawValue: raw)
      else { return nil }
      policyState = decodedPolicyState
    } else {
      policyState = nil
    }
    requestIdentifier = identifier
    decoded.scriptRunning = coder.containsValue(forKey: "scriptRunning") && coder.decodeBool(forKey: "scriptRunning")
    if coder.containsValue(forKey: "daemonVersion"),
      let version = coder.decodeObject(of: NSString.self, forKey: "daemonVersion") as String?,
      BrewMDMDiagnosticMetadata.isVersion(version)
    {
      decoded.daemonVersion = version
    }
    snapshot = decoded
    diagnosticsLog = diagnostics.log
    appliedPolicyRevision = diagnostics.appliedPolicyRevision
    let progressKey = BrewMDMSetupProgress.archiveKey
    if state.canReadSetupProgress, coder.containsValue(forKey: progressKey),
      let data = coder.decodeObject(of: NSData.self, forKey: progressKey) as Data?
    {
      setupProgress = try? BrewMDMSetupProgress.decodeArchive(data)
    } else {
      setupProgress = nil
    }
  }

  public func encode(with coder: NSCoder) {
    coder.encode(requestIdentifier as NSUUID, forKey: "requestIdentifier")
    coder.encode(snapshot.buildVariant.rawValue as NSString, forKey: "buildVariant")
    coder.encode(snapshot.state.rawValue as NSString, forKey: "state")
    coder.encode(snapshot.blockingReason?.rawValue as NSString?, forKey: "blockingReason")
    coder.encode(snapshot.compliance.rawValue as NSString, forKey: "compliance")
    coder.encode(snapshot.complianceOutcome?.rawValue as NSString?, forKey: "complianceOutcome")
    coder.encode(
      snapshot.enrollmentApprovalSource?.rawValue as NSString?,
      forKey: "enrollmentApprovalSource"
    )
    coder.encode(snapshot.lastCheckInAt.map(NSNumber.init(value:)), forKey: "lastCheckInAt")
    Self.encodeOperation(snapshot.activeOperation, coder: coder, prefix: "activeOperation")
    Self.encodeOperation(snapshot.recentOperation, coder: coder, prefix: "recentOperation")
    Self.encodeOperationHistory(snapshot.operationHistory, coder: coder)
    Self.encodeInstalledVersions(snapshot.installedVersions, coder: coder)
    Self.encodeUpgradeDeferrals(snapshot.upgradeDeferrals, coder: coder)
    if snapshot.scriptRunning { coder.encode(true, forKey: "scriptRunning") }
    if let version = snapshot.daemonVersion, BrewMDMDiagnosticMetadata.isVersion(version) {
      coder.encode(version as NSString, forKey: "daemonVersion")
    }
    coder.encode(snapshot.administratorContact?.email as NSString?, forKey: "administratorContact.email")
    coder.encode(
      snapshot.endpointLogStream.state.rawValue as NSString,
      forKey: "endpointLogStream.state"
    )
    coder.encode(
      snapshot.endpointLogStream.deliveryHealth.rawValue as NSString,
      forKey: "endpointLogStream.deliveryHealth"
    )
    coder.encode(
      snapshot.endpointLogStream.lastAcknowledgedSequenceString as NSString,
      forKey: "endpointLogStream.lastAcknowledgedSequence"
    )
    if let expiresAt = snapshot.endpointLogStream.expiresAt {
      coder.encode(NSNumber(value: expiresAt), forKey: "endpointLogStream.expiresAt")
    }
    if snapshot.state == .awaitingApproval {
      coder.encode(snapshot.verificationURI as NSString?, forKey: "verificationURI")
      coder.encode(snapshot.locatorCode as NSString?, forKey: "locatorCode")
      coder.encode(snapshot.expiresAt.map(NSNumber.init(value:)), forKey: "expiresAt")
      coder.encode(snapshot.locatorRotated, forKey: "locatorRotated")
    }
    if let diagnosticsLog {
      coder.encode(diagnosticsLog.level.rawValue as NSString, forKey: "diagnosticsLog.level")
      coder.encode(diagnosticsLog.text as NSString, forKey: "diagnosticsLog.text")
    }
    if let appliedPolicyRevision {
      coder.encode(String(appliedPolicyRevision) as NSString, forKey: "diagnostics.appliedPolicyRevision")
    }
    if let policyState {
      coder.encode(policyState.rawValue as NSString, forKey: "policyState")
    }
    if let setupProgress, let data = try? JSONEncoder().encode(setupProgress),
      data.count <= BrewMDMSetupProgress.maximumArchiveBytes
    {
      coder.encode(data as NSData, forKey: BrewMDMSetupProgress.archiveKey)
    }
  }

  private static func decodeDiagnostics(_ coder: NSCoder) -> BrewMDMDaemonDiagnostics? {
    guard let log = Self.decodeDiagnosticsLog(coder) else { return nil }
    let revisionKey = "diagnostics.appliedPolicyRevision"
    guard coder.containsValue(forKey: revisionKey) else { return .init(log: log.value) }
    guard
      let raw = coder.decodeObject(of: NSString.self, forKey: revisionKey) as String?,
      let revision = Self.decodeCanonicalUInt64(raw)
    else { return nil }
    return .init(log: log.value, appliedPolicyRevision: revision)
  }

  /// Both keys or neither. A level without text, text without a level, an unknown level, text over the
  /// byte bound and text the redaction would still change each refuse the whole reply.
  private static func decodeDiagnosticsLog(
    _ coder: NSCoder
  ) -> DecodedDiagnosticsLog? {
    let hasLevel = coder.containsValue(forKey: "diagnosticsLog.level")
    let hasText = coder.containsValue(forKey: "diagnosticsLog.text")
    guard hasLevel || hasText else { return DecodedDiagnosticsLog(value: nil) }
    guard
      hasLevel, hasText,
      let rawLevel = coder.decodeObject(of: NSString.self, forKey: "diagnosticsLog.level") as String?,
      let level = BrewMDMDaemonDiagnosticsLevel(rawValue: rawLevel),
      let text = coder.decodeObject(of: NSString.self, forKey: "diagnosticsLog.text") as String?,
      let excerpt = try? BrewMDMDaemonDiagnosticsLogExcerpt(level: level, text: text)
    else {
      return nil
    }
    return DecodedDiagnosticsLog(value: excerpt)
  }

  private struct DecodedDiagnosticsLog {
    let value: BrewMDMDaemonDiagnosticsLogExcerpt?
  }

  private static func decodeCanonicalUInt64(_ number: NSNumber) -> UInt64? {
    guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
    let raw = number.stringValue
    guard let value = UInt64(raw), String(value) == raw else { return nil }
    return value
  }

  private static func decodeCanonicalUInt64(_ raw: String) -> UInt64? {
    guard let value = UInt64(raw), String(value) == raw else { return nil }
    return value
  }

  private static func decodeOperation(
    _ coder: NSCoder,
    prefix: String
  ) -> BrewMDMDaemonOperationSummary?? {
    let identifierKey = "\(prefix).identifier"
    let operationKey = "\(prefix).operation"
    let targetKindKey = "\(prefix).targetKind"
    let targetIdentityKey = "\(prefix).targetIdentity"
    let stateKey = "\(prefix).state"
    let finishedAtKey = "\(prefix).finishedAt"
    let keys = [
      identifierKey,
      operationKey,
      targetKindKey,
      targetIdentityKey,
      stateKey,
      finishedAtKey,
    ]
    guard keys.contains(where: coder.containsValue(forKey:)) else { return .some(nil) }
    guard
      let identifier = coder.decodeObject(
        of: NSUUID.self,
        forKey: identifierKey
      ) as UUID?,
      let rawOperation = coder.decodeObject(
        of: NSString.self,
        forKey: operationKey
      ) as String?,
      let operation = HomebrewPolicyOperationV1(rawValue: rawOperation),
      let rawTargetKind = coder.decodeObject(
        of: NSString.self,
        forKey: targetKindKey
      ) as String?,
      let targetKind = HomebrewPackageKindV1(rawValue: rawTargetKind),
      let targetIdentity = coder.decodeObject(
        of: NSString.self,
        forKey: targetIdentityKey
      ) as String?,
      let rawOperationState = coder.decodeObject(
        of: NSString.self,
        forKey: stateKey
      ) as String?,
      let operationState = BrewMDMDaemonOperationState(rawValue: rawOperationState)
    else {
      return nil
    }
    let finishedAt = coder.decodeObject(
      of: NSNumber.self,
      forKey: finishedAtKey
    )?.uint64Value
    guard
      let summary = try? BrewMDMDaemonOperationSummary(
        presentationID: identifier,
        operation: operation,
        targetKind: targetKind,
        targetIdentity: targetIdentity,
        state: operationState,
        finishedAt: finishedAt
      )
    else {
      return nil
    }
    return .some(summary)
  }

  private static func encodeOperation(
    _ operation: BrewMDMDaemonOperationSummary?,
    coder: NSCoder,
    prefix: String
  ) {
    guard let operation else { return }
    coder.encode(operation.presentationID as NSUUID, forKey: "\(prefix).identifier")
    coder.encode(operation.operation.rawValue as NSString, forKey: "\(prefix).operation")
    coder.encode(operation.targetKind.rawValue as NSString, forKey: "\(prefix).targetKind")
    coder.encode(operation.targetIdentity as NSString, forKey: "\(prefix).targetIdentity")
    coder.encode(operation.state.rawValue as NSString, forKey: "\(prefix).state")
    coder.encode(operation.finishedAt.map(NSNumber.init(value:)), forKey: "\(prefix).finishedAt")
  }

  private static func decodeOperationHistory(
    _ coder: NSCoder
  ) -> [BrewMDMDaemonOperationSummary]? {
    let count = coder.decodeInteger(forKey: "operationHistory.count")
    guard count >= 0, count <= Int(CompanionAppRuntimeLimitsV1.operationHistoryEntryCount) else {
      return nil
    }
    var values: [BrewMDMDaemonOperationSummary] = []
    for index in 0..<count {
      guard let value = decodeOperation(coder, prefix: "operationHistory.\(index)") else { return nil }
      guard let value else { return nil }
      values.append(value)
    }
    return values
  }

  private static func encodeOperationHistory(
    _ history: [BrewMDMDaemonOperationSummary], coder: NSCoder
  ) {
    coder.encode(history.count, forKey: "operationHistory.count")
    for (index, operation) in history.enumerated() {
      encodeOperation(operation, coder: coder, prefix: "operationHistory.\(index)")
    }
  }

  private static func decodeInstalledVersions(
    _ coder: NSCoder
  ) -> [BrewMDMDaemonInstalledVersion]? {
    let count = coder.decodeInteger(forKey: "installedVersions.count")
    guard count >= 0, count <= Int(CompanionAppRuntimeLimitsV1.installedVersionEntryCount) else {
      return nil
    }
    var values: [BrewMDMDaemonInstalledVersion] = []
    for index in 0..<count {
      guard let rawKind = coder.decodeObject(of: NSString.self, forKey: "installedVersions.\(index).kind") as String?,
        let kind = HomebrewPackageKindV1(rawValue: rawKind),
        let identity = coder.decodeObject(of: NSString.self, forKey: "installedVersions.\(index).identity") as String?,
        let version = coder.decodeObject(of: NSString.self, forKey: "installedVersions.\(index).version") as String?
      else { return nil }
      guard let value = try? BrewMDMDaemonInstalledVersion(kind: kind, identity: identity, version: version) else {
        return nil
      }
      values.append(value)
    }
    return values
  }

  private static func encodeInstalledVersions(
    _ values: [BrewMDMDaemonInstalledVersion], coder: NSCoder
  ) {
    coder.encode(values.count, forKey: "installedVersions.count")
    for (index, value) in values.enumerated() {
      coder.encode(value.kind.rawValue as NSString, forKey: "installedVersions.\(index).kind")
      coder.encode(value.identity as NSString, forKey: "installedVersions.\(index).identity")
      coder.encode(value.version as NSString, forKey: "installedVersions.\(index).version")
    }
  }

  private static func decodeAdministratorContact(
    _ coder: NSCoder
  ) -> BrewMDMDaemonAdministratorContact? {
    guard coder.containsValue(forKey: "administratorContact.email") else { return nil }
    guard let email = coder.decodeObject(
      of: NSString.self,
      forKey: "administratorContact.email"
    ) as String?,
      email.utf8.count <= EffectivePolicyV2Generated.administratorContactEmailUTF8Bytes
    else {
      return nil
    }
    return BrewMDMDaemonAdministratorContact(email: email)
  }

  public var reply: BrewMDMDaemonStatusReply {
    BrewMDMDaemonStatusReply(
      requestIdentifier: requestIdentifier,
      snapshot: snapshot,
      diagnosticsLog: diagnosticsLog,
      appliedPolicyRevision: appliedPolicyRevision,
      setupProgress: setupProgress,
      policyState: policyState
    )
  }
}

public final class BrewMDMDaemonStatusService: NSObject, BrewMDMDaemonStatusXPCProtocol,
  @unchecked Sendable
{
  private let provider: any BrewMDMDaemonStatusProviding
  private let selfInstallSubmitter: (any BrewMDMDaemonSelfInstallSubmitting)?
  private let catalogueSubmitter: (any BrewMDMDaemonCatalogueSubmitting)?
  private let noticesService: (any BrewMDMCompanionNoticesServing)?
  private let peer: BrewMDMTrustedPeerIdentity?
  private let permitsSelfInstall: Bool
  private let diagnosticsLogProvider: (any BrewMDMDaemonDiagnosticsLogProviding)?
  private let diagnosticsPolicyRevision: (@Sendable () -> UInt64?)?
  private let readCommandLineTools: (@Sendable () -> BrewMDMCommandLineToolsStatus?)?
  private let readSetupProgress: (@Sendable () async -> BrewMDMSetupProgress?)?
  private let readPolicyState: (@Sendable () -> BrewMDMDaemonPolicyState)?
  private let localHomebrewRunner: (any BrewMDMDaemonLocalHomebrewRunning)?
  private let localHomebrewReader: (any BrewMDMDaemonLocalHomebrewReading)?
  private let permitsLocalHomebrew: Bool

  public init(
    provider: any BrewMDMDaemonStatusProviding,
    diagnosticsLog: (any BrewMDMDaemonDiagnosticsLogProviding)? = nil,
    diagnosticsPolicyRevision: (@Sendable () -> UInt64?)? = nil,
    readCommandLineTools: (@Sendable () -> BrewMDMCommandLineToolsStatus?)? = nil,
    readSetupProgress: (@Sendable () async -> BrewMDMSetupProgress?)? = nil,
    readPolicyState: (@Sendable () -> BrewMDMDaemonPolicyState)? = nil
  ) {
    self.provider = provider
    selfInstallSubmitter = nil
    catalogueSubmitter = nil
    noticesService = nil
    peer = nil
    permitsSelfInstall = false
    diagnosticsLogProvider = diagnosticsLog
    self.diagnosticsPolicyRevision = diagnosticsPolicyRevision
    self.readCommandLineTools = readCommandLineTools
    self.readSetupProgress = readSetupProgress
    self.readPolicyState = readPolicyState
    localHomebrewRunner = nil
    localHomebrewReader = nil
    permitsLocalHomebrew = false
  }

  public init(
    provider: any BrewMDMDaemonStatusProviding,
    selfInstallSubmitter: any BrewMDMDaemonSelfInstallSubmitting,
    peer: BrewMDMTrustedPeerIdentity,
    permitsSelfInstall: Bool,
    diagnosticsLog: (any BrewMDMDaemonDiagnosticsLogProviding)? = nil,
    diagnosticsPolicyRevision: (@Sendable () -> UInt64?)? = nil
  ) {
    self.provider = provider
    self.selfInstallSubmitter = selfInstallSubmitter
    catalogueSubmitter = nil
    noticesService = nil
    self.peer = peer
    self.permitsSelfInstall = permitsSelfInstall
    diagnosticsLogProvider = diagnosticsLog
    self.diagnosticsPolicyRevision = diagnosticsPolicyRevision
    readCommandLineTools = nil
    readSetupProgress = nil
    readPolicyState = nil
    localHomebrewRunner = nil
    localHomebrewReader = nil
    permitsLocalHomebrew = false
  }

  public init(
    provider: any BrewMDMDaemonStatusProviding,
    selfInstallSubmitter: any BrewMDMDaemonSelfInstallSubmitting,
    catalogueSubmitter: any BrewMDMDaemonCatalogueSubmitting,
    noticesService: (any BrewMDMCompanionNoticesServing)? = nil,
    peer: BrewMDMTrustedPeerIdentity,
    permitsSelfInstall: Bool,
    diagnosticsLog: (any BrewMDMDaemonDiagnosticsLogProviding)? = nil,
    diagnosticsPolicyRevision: (@Sendable () -> UInt64?)? = nil,
    readCommandLineTools: (@Sendable () -> BrewMDMCommandLineToolsStatus?)? = nil,
    readSetupProgress: (@Sendable () async -> BrewMDMSetupProgress?)? = nil,
    readPolicyState: (@Sendable () -> BrewMDMDaemonPolicyState)? = nil,
    localHomebrewRunner: (any BrewMDMDaemonLocalHomebrewRunning)? = nil,
    localHomebrewReader: (any BrewMDMDaemonLocalHomebrewReading)? = nil,
    permitsLocalHomebrew: Bool = false
  ) {
    self.provider = provider
    self.selfInstallSubmitter = selfInstallSubmitter
    self.catalogueSubmitter = catalogueSubmitter
    self.noticesService = noticesService
    self.peer = peer
    self.permitsSelfInstall = permitsSelfInstall
    diagnosticsLogProvider = diagnosticsLog
    self.diagnosticsPolicyRevision = diagnosticsPolicyRevision
    self.readCommandLineTools = readCommandLineTools
    self.readSetupProgress = readSetupProgress
    self.readPolicyState = readPolicyState
    self.localHomebrewRunner = localHomebrewRunner
    self.localHomebrewReader = localHomebrewReader
    self.permitsLocalHomebrew = permitsLocalHomebrew
  }

  public func status(
    _ request: BrewMDMDaemonStatusXPCRequest,
    reply: @escaping (BrewMDMDaemonStatusXPCReply) -> Void
  ) {
    let requestIdentifier = request.requestIdentifier
    let snapshot = provider.daemonStatus()
    if request.includeSetupProgress, !request.includeDiagnosticsLog,
      snapshot.state.canReadSetupProgress, let readSetupProgress
    {
      let replySink = BrewMDMDaemonStatusReplySink(reply)
      Task { [provider] in
        let progress = await readSetupProgress()
        replySink.send(BrewMDMDaemonStatusXPCReply(
          requestIdentifier: requestIdentifier,
          snapshot: provider.daemonStatus(),
          setupProgress: progress
        ))
      }
      return
    }
    // Like diagnostics, an opt-in read of the service home off the XPC delivery
    // thread. The periodic poll never asks for it.
    if request.includePolicyState, let readPolicyState {
      let replySink = BrewMDMDaemonStatusReplySink(reply)
      DispatchQueue.global(qos: .utility).async {
        replySink.send(BrewMDMDaemonStatusXPCReply(
          requestIdentifier: requestIdentifier,
          snapshot: snapshot,
          policyState: readPolicyState()
        ))
      }
      return
    }
    // Only diagnostics requests read the applied revision or run the bounded
    // log read, off the XPC delivery thread. The excerpt and revision are read-only and convey no policy authority.
    guard request.includeDiagnosticsLog,
      diagnosticsLogProvider != nil || diagnosticsPolicyRevision != nil || readPolicyState != nil
    else {
      reply(
        BrewMDMDaemonStatusXPCReply(
          requestIdentifier: requestIdentifier,
          snapshot: snapshot
        ))
      return
    }
    let replySink = BrewMDMDaemonStatusReplySink(reply)
    DispatchQueue.global(qos: .utility).async { [diagnosticsLogProvider, diagnosticsPolicyRevision, readPolicyState] in
      replySink.send(
        BrewMDMDaemonStatusXPCReply(
          requestIdentifier: requestIdentifier,
          snapshot: snapshot,
          diagnosticsLog: diagnosticsLogProvider?.diagnosticsLog(),
          appliedPolicyRevision: diagnosticsPolicyRevision?(),
          policyState: readPolicyState?()
        ))
    }
  }

  public func commandLineTools(
    _ requestIdentifier: NSUUID,
    reply: @escaping (BrewMDMCommandLineToolsXPCReply) -> Void
  ) {
    let identifier = requestIdentifier as UUID
    let replySink = BrewMDMDaemonStatusReplySink(reply)
    DispatchQueue.global(qos: .utility).async { [readCommandLineTools] in
      replySink.send(.init(requestIdentifier: identifier, observation: readCommandLineTools?()))
    }
  }

  public func selfInstall(
    _ request: BrewMDMDaemonSelfInstallXPCRequest,
    reply: @escaping (BrewMDMDaemonSelfInstallXPCReply) -> Void
  ) {
    guard permitsSelfInstall,
      let selfInstallSubmitter,
      let peer,
      BrewMDMDaemonSelfInstallXPCRequest.validIdentity(request.packageIdentity)
    else {
      reply(Self.selfInstallReply(request.requestIdentifier, result: .denied))
      return
    }
    let submission = BrewMDMDaemonSelfInstallSubmission(
      requestIdentifier: request.requestIdentifier,
      packageKind: request.packageKind,
      packageIdentity: request.packageIdentity,
      localUser: BrewMDMLocalMacOSUser(
        uid: UInt64(peer.effectiveUserIdentifier),
        auditSessionID: Int64(peer.auditSessionIdentifier)
      )
    )
    let requestIdentifier = request.requestIdentifier
    let replySink = BrewMDMDaemonSelfInstallReplySink(reply)
    Task {
      let result = await selfInstallSubmitter.submitSelfInstall(submission)
      replySink.send(Self.selfInstallReply(requestIdentifier, result: result))
    }
  }

  public func catalogue(
    _ request: BrewMDMDaemonCatalogueXPCRequest,
    reply: @escaping (BrewMDMDaemonCatalogueXPCReply) -> Void
  ) {
    guard permitsSelfInstall, let catalogueSubmitter, let peer else {
      reply(Self.catalogueReply(request.requestIdentifier, result: .denied))
      return
    }
    let requestIdentifier = request.requestIdentifier
    let replySink = BrewMDMDaemonCatalogueReplySink(reply)
    Task {
      let result = await catalogueSubmitter.catalogue(for: Self.localUser(peer))
      replySink.send(Self.catalogueReply(requestIdentifier, result: result))
    }
  }

  public func catalogueRequest(
    _ request: BrewMDMDaemonCatalogueRequestXPCRequest,
    reply: @escaping (BrewMDMDaemonCatalogueXPCReply) -> Void
  ) {
    guard permitsSelfInstall,
      let catalogueSubmitter,
      let peer,
      BrewMDMDaemonCatalogueRequestXPCRequest.valid(
        packageIdentity: request.packageIdentity,
        justification: request.justification
      )
    else {
      reply(Self.catalogueReply(request.requestIdentifier, result: .denied))
      return
    }
    let submission = BrewMDMDaemonCatalogueRequestSubmission(
      requestIdentifier: request.requestIdentifier,
      packageKind: request.packageKind,
      packageIdentity: request.packageIdentity,
      justification: request.justification,
      localUser: Self.localUser(peer)
    )
    let requestIdentifier = request.requestIdentifier
    let replySink = BrewMDMDaemonCatalogueReplySink(reply)
    Task {
      let result = await catalogueSubmitter.submitCatalogueRequest(submission)
      replySink.send(Self.catalogueReply(requestIdentifier, result: result))
    }
  }

  public func managedCatalogue(
    _ request: BrewMDMManagedCatalogueQueryXPC,
    reply: @escaping (BrewMDMDaemonCatalogueXPCReply) -> Void
  ) {
    let query = request.query
    performManagedCatalogue(request.identifier, reply: reply) { submitter, user in
      await submitter.managedCatalogue(query, for: user)
    }
  }

  public func managedCatalogueRequest(
    _ request: BrewMDMManagedCatalogueSelectionXPC,
    reply: @escaping (BrewMDMDaemonCatalogueXPCReply) -> Void
  ) {
    let selection = request.selection
    let key = request.key
    performManagedCatalogue(request.identifier, reply: reply) { submitter, user in
      await submitter.requestManagedPackage(selection, key: key, for: user)
    }
  }

  public func managedCatalogueStoreRequest(
    _ request: BrewMDMManagedCatalogueStoreSelectionXPC,
    reply: @escaping (BrewMDMDaemonCatalogueXPCReply) -> Void
  ) {
    let selection = request.selection
    let key = request.key
    performManagedCatalogue(request.identifier, reply: reply) { submitter, user in
      await submitter.requestManagedStoreApp(selection, key: key, for: user)
    }
  }

  private func performManagedCatalogue(
    _ identifier: UUID,
    reply: @escaping (BrewMDMDaemonCatalogueXPCReply) -> Void,
    operation: @escaping @Sendable (any BrewMDMManagedCatalogueSubmitting, BrewMDMLocalMacOSUser) async
      -> BrewMDMDaemonCataloguePayloadResult
  ) {
    guard permitsSelfInstall, let peer,
      let submitter = catalogueSubmitter as? any BrewMDMManagedCatalogueSubmitting
    else {
      reply(Self.catalogueReply(identifier, result: .denied))
      return
    }
    let user = Self.localUser(peer)
    let replySink = BrewMDMDaemonCatalogueReplySink(reply)
    Task {
      let result = await operation(submitter, user)
      replySink.send(Self.catalogueReply(identifier, result: result))
    }
  }

  public func companionNotices(reply: @escaping (Data?) -> Void) {
    performNoticeRequest(reply: reply) { service, user in
      try await service.notices(for: user)
    }
  }

  public func pendingNativeUpdates(reply: @escaping (Data?) -> Void) {
    performNoticeRequest(reply: reply) { service, _ in
      guard let reader = service as? any BrewMDMPendingNativeUpdatesServing else {
        throw BrewMDMDaemonStatusClientError.invalidReply
      }
      return try await reader.pendingNativeUpdates()
    }
  }

  public func companionNoticeReceipt(
    _ messageIdentifier: NSUUID,
    acknowledged: Bool,
    reply: @escaping (Data?) -> Void
  ) {
    let id = messageIdentifier.uuidString.lowercased()
    performNoticeRequest(reply: reply) { service, user in
      try await service.reportNotice(id, event: acknowledged ? .acknowledged : .displayed, for: user)
    }
  }

  private func performNoticeRequest(
    reply: @escaping (Data?) -> Void,
    operation: @escaping @Sendable (any BrewMDMCompanionNoticesServing, BrewMDMLocalMacOSUser) async throws -> Data
  ) {
    // The listener's companion-specific authorisation also gates the catalogue.
    // No notice selector accepts a user claim from the caller.
    guard permitsSelfInstall, let noticesService, let peer else {
      reply(nil)
      return
    }
    let user = Self.localUser(peer)
    let replySink = BrewMDMDaemonStatusReplySink(reply)
    Task {
      replySink.send(try? await operation(noticesService, user))
    }
  }

  /// A signed-in user's mutating `brew` command, forwarded by the signed CLI.
  /// The listener decides `permitsLocalHomebrew` from the connection's code
  /// signature and kernel peer credentials; nothing in the request names a
  /// user, path, environment or argument. The runner executes the one fixed
  /// containment invocation for the validated request.
  public func localHomebrew(
    _ request: BrewMDMDaemonLocalHomebrewXPCRequest,
    reply: @escaping (BrewMDMDaemonLocalHomebrewXPCReply) -> Void
  ) {
    let requestIdentifier = request.requestIdentifier
    guard permitsLocalHomebrew, let localHomebrewRunner else {
      reply(BrewMDMDaemonLocalHomebrewXPCReply(requestIdentifier: requestIdentifier, outcome: .notPermitted))
      return
    }
    let localRequest = request.request
    let replySink = BrewMDMDaemonStatusReplySink(reply)
    Task {
      let outcome = await localHomebrewRunner.run(localRequest)
      replySink.send(BrewMDMDaemonLocalHomebrewXPCReply(requestIdentifier: requestIdentifier, outcome: outcome))
    }
  }

  /// A signed-in user's read-only `brew` command, under the same peer check.
  /// It changes no package, so it takes no containment lease.
  public func localHomebrewRead(
    _ request: BrewMDMDaemonLocalHomebrewReadXPCRequest,
    reply: @escaping (BrewMDMDaemonLocalHomebrewReadXPCReply) -> Void
  ) {
    let requestIdentifier = request.requestIdentifier
    guard permitsLocalHomebrew, let localHomebrewReader else {
      reply(BrewMDMDaemonLocalHomebrewReadXPCReply(
        requestIdentifier: requestIdentifier, result: .refused(.notPermitted)
      ))
      return
    }
    let read = request.request
    let replySink = BrewMDMDaemonStatusReplySink(reply)
    Task {
      let result = await localHomebrewReader.read(read)
      replySink.send(BrewMDMDaemonLocalHomebrewReadXPCReply(requestIdentifier: requestIdentifier, result: result))
    }
  }

  private static func selfInstallReply(
    _ requestIdentifier: UUID,
    result: BrewMDMDaemonSelfInstallResult
  ) -> BrewMDMDaemonSelfInstallXPCReply {
    switch result {
    case .accepted(let operationIdentifier):
      BrewMDMDaemonSelfInstallXPCReply(
        requestIdentifier: requestIdentifier,
        outcome: .accepted,
        operationIdentifier: operationIdentifier
      )
    case .denied:
      BrewMDMDaemonSelfInstallXPCReply(
        requestIdentifier: requestIdentifier,
        outcome: .denied,
        operationIdentifier: nil
      )
    case .conflict:
      BrewMDMDaemonSelfInstallXPCReply(
        requestIdentifier: requestIdentifier,
        outcome: .conflict,
        operationIdentifier: nil
      )
    case .rateLimited:
      BrewMDMDaemonSelfInstallXPCReply(
        requestIdentifier: requestIdentifier,
        outcome: .rateLimited,
        operationIdentifier: nil
      )
    case .unavailable:
      BrewMDMDaemonSelfInstallXPCReply(
        requestIdentifier: requestIdentifier,
        outcome: .unavailable,
        operationIdentifier: nil
      )
    }
  }

  private static func catalogueReply(
    _ requestIdentifier: UUID,
    result: BrewMDMDaemonCataloguePayloadResult
  ) -> BrewMDMDaemonCatalogueXPCReply {
    switch result {
    case .available(let payload):
      BrewMDMDaemonCatalogueXPCReply(
        requestIdentifier: requestIdentifier,
        outcome: .available,
        payload: payload
      )
    case .denied:
      BrewMDMDaemonCatalogueXPCReply(
        requestIdentifier: requestIdentifier,
        outcome: .denied,
        payload: nil
      )
    case .unavailable(let failureReason):
      BrewMDMDaemonCatalogueXPCReply(
        requestIdentifier: requestIdentifier,
        outcome: .unavailable,
        payload: nil,
        failureReason: failureReason
      )
    }
  }

  private static func localUser(_ peer: BrewMDMTrustedPeerIdentity) -> BrewMDMLocalMacOSUser {
    BrewMDMLocalMacOSUser(
      uid: UInt64(peer.effectiveUserIdentifier),
      auditSessionID: Int64(peer.auditSessionIdentifier)
    )
  }
}

private final class BrewMDMDaemonStatusReplySink<Value>: @unchecked Sendable {
  private let reply: (Value) -> Void

  init(_ reply: @escaping (Value) -> Void) {
    self.reply = reply
  }

  func send(_ value: Value) {
    reply(value)
  }
}

private final class BrewMDMDaemonSelfInstallReplySink: @unchecked Sendable {
  private let reply: (BrewMDMDaemonSelfInstallXPCReply) -> Void

  init(_ reply: @escaping (BrewMDMDaemonSelfInstallXPCReply) -> Void) {
    self.reply = reply
  }

  func send(_ value: BrewMDMDaemonSelfInstallXPCReply) {
    reply(value)
  }
}

private final class BrewMDMDaemonCatalogueReplySink: @unchecked Sendable {
  private let reply: (BrewMDMDaemonCatalogueXPCReply) -> Void

  init(_ reply: @escaping (BrewMDMDaemonCatalogueXPCReply) -> Void) {
    self.reply = reply
  }

  func send(_ value: BrewMDMDaemonCatalogueXPCReply) {
    reply(value)
  }
}
