import Accessibility
import BrewMDMProtocol
import BrewMDMXPC
import Foundation

typealias BrewMDMResultAnnouncementPoster = @MainActor (String) -> Void

enum BrewMDMAppStatus: Equatable, Sendable {
  case starting
  case notConfigured
  case awaitingApproval(BrewMDMEnrollmentPresentation)
  case enrolled
  case notConverging(BrewMDMDaemonBlockingReason)
  case failedClosed
  case unavailable

  /// A waiting report holds package changes only; the Mac stays enrolled.
  var isEnrolled: Bool {
    self == .enrolled || self == .notConverging(.reportDeliveryWaiting)
  }

  init(snapshot: BrewMDMDaemonStatusSnapshot) {
    switch snapshot.state {
    case .starting:
      self = .starting
    case .notConfigured:
      self = .notConfigured
    case .enrolled:
      self = .enrolled
    case .enrolledNotConverging:
      guard let reason = snapshot.blockingReason else {
        self = .unavailable
        return
      }
      self = .notConverging(reason)
    case .failedClosed:
      self = .failedClosed
    case .awaitingApproval:
      guard let locatorCode = snapshot.locatorCode,
        let verificationURI = snapshot.verificationURI,
        let expiresAt = snapshot.expiresAt
      else {
        self = .unavailable
        return
      }
      self = .awaitingApproval(
        BrewMDMEnrollmentPresentation(
          locatorCode: locatorCode,
          verificationURI: verificationURI,
          expiresAt: expiresAt,
          locatorRotated: snapshot.locatorRotated
        ))
    }
  }
}

struct BrewMDMEnrollmentPresentation: Equatable, Sendable {
  let locatorCode: String
  let verificationURI: String
  let expiresAt: UInt64
  let locatorRotated: Bool

  func currentCode(at now: Date) -> String? {
    BrewMDMEnrollmentAccessibility.remaining(expiresAt: expiresAt, now: now) > 0 ? locatorCode : nil
  }

  var verificationURL: URL? { URL(string: verificationURI) }
}

enum BrewMDMEnrollmentAccessibility {
  static let fiveMinutesAnnouncement = "Enrollment code expires in five minutes."
  static let oneMinuteAnnouncement = "Enrollment code expires in one minute."
  static let expiredAnnouncement = "Enrollment code expired."

  static func spelledOut(_ value: String) -> String {
    value.map { $0 == "-" ? "dash" : String($0) }.joined(separator: ", ")
  }

  static func remaining(expiresAt: UInt64, now: Date) -> UInt64 {
    let nowSeconds = UInt64(max(0, now.timeIntervalSince1970.rounded(.down)))
    return expiresAt > nowSeconds ? expiresAt - nowSeconds : 0
  }

  static func countdown(expiresAt: UInt64, now: Date) -> String {
    let remaining = remaining(expiresAt: expiresAt, now: now)
    return "\(remaining / 60)m \(remaining % 60)s"
  }

  static func label(code: String, expiresAt: UInt64, now: Date) -> String {
    guard remaining(expiresAt: expiresAt, now: now) > 0 else { return expiredAnnouncement }
    return "Enrollment code, \(spelledOut(code)), expires in \(countdown(expiresAt: expiresAt, now: now))"
  }

  static func announcement(previousRemaining: UInt64?, remaining: UInt64) -> String? {
    guard let previousRemaining else { return nil }
    let thresholds: [(UInt64, String)] = [
      (0, expiredAnnouncement),
      (60, oneMinuteAnnouncement),
      (300, fiveMinutesAnnouncement),
    ]
    return thresholds.first { threshold, _ in
      previousRemaining > threshold && remaining <= threshold
    }?.1
  }
}

enum BrewMDMOperationAccessibility {
  static func announcements(
    previous: BrewMDMDaemonStatusSnapshot?,
    current: BrewMDMDaemonStatusSnapshot
  ) -> [String] {
    guard let previous else { return [] }
    var values: [String] = []

    if let recent = current.recentOperation,
      previous.recentOperation?.presentationID != recent.presentationID
        || previous.recentOperation?.state != recent.state
    {
      values.append(
        "\(recent.targetIdentity), \(BrewMDMNativePresentation.operationState(recent).title)"
      )
    }

    if let active = current.activeOperation,
      active.state == .running,
      previous.activeOperation?.presentationID != active.presentationID
        || previous.activeOperation?.state != active.state
    {
      values.append(BrewMDMNativePresentation.operationTitle(active))
    }

    return values
  }
}

enum BrewMDMDaemonConnectionPresentation: Equatable, Sendable {
  case connected
  case disconnected
}

enum BrewMDMCompliancePresentation: Equatable, Sendable {
  case unavailable
  case notEvaluated
  case compliant
  // Keeping the reason optional prevents the app from inventing a cause when
  // an older control plane omits the additive receipt outcome.
  case needsAttention(reason: String?)
}

enum BrewMDMCataloguePresentation: Equatable, Sendable {
  case loading
  case available(
    entries: [CatalogueEntryV1],
    requests: [CatalogueRequestV1],
    justificationUTF8BytesMaximum: UInt64
  )
  case unavailable(reason: String)
}

/// Counts deliberately distinguish an unavailable installed inventory from zero:
/// the catalogue response does not carry installed state.
struct BrewMDMCatalogueCountsPresentation: Equatable, Sendable {
  let available: Int
  let installed: Int?
  let isStale: Bool
}

/// Kept only for this running companion process; it is intentionally absent from XPC.
struct BrewMDMStatusTransition: Equatable, Sendable {
  let id: UUID
  let text: String

  init?(_ text: String, id: UUID = UUID()) {
    guard text.utf8.count <= CompanionAppRuntimeLimitsV1.statusTransitionTextBytes else {
      return nil
    }
    self.id = id
    self.text = text
  }
}

enum BrewMDMCatalogueAction: Equatable, Sendable {
  case selfInstall
  case softwareRequest
}

enum BrewMDMCatalogueActionOutcome: Equatable, Sendable {
  case success
  case failure
}

struct BrewMDMCatalogueActionPresentation: Equatable, Sendable {
  let action: BrewMDMCatalogueAction
  let outcome: BrewMDMCatalogueActionOutcome
  let message: String

  var title: String {
    switch (action, outcome) {
    case (.selfInstall, .success):
      "Install requested"
    case (.selfInstall, .failure):
      "Install request failed"
    case (.softwareRequest, .success):
      "Software request submitted"
    case (.softwareRequest, .failure):
      "Software request failed"
    }
  }
}

struct BrewMDMSoftwareRequestDraft: Equatable {
  var kind: CataloguePackageKindV1 = .formula
  var identity = ""
  var justification = ""

  var hasText: Bool { !identity.isEmpty || !justification.isEmpty }
}

@MainActor
final class BrewMDMStatusViewModel: ObservableObject {
  @Published private(set) var status: BrewMDMAppStatus = .unavailable
  @Published private(set) var snapshot: BrewMDMDaemonStatusSnapshot?
  @Published private(set) var isSnapshotStale = false
  @Published private(set) var isRefreshing = false
  @Published private(set) var setupProgress: BrewMDMSetupProgress?
  @Published private(set) var setupProgressReadID = 0
  @Published private(set) var cataloguePresentation: BrewMDMCataloguePresentation =
    .unavailable(reason: "The daemon did not provide a policy-derived catalogue.")
  @Published private(set) var catalogueActionMessage: BrewMDMCatalogueActionPresentation?
  @Published private(set) var isCatalogueActionRunning = false
  @Published var requestDraft = BrewMDMSoftwareRequestDraft()
  @Published var homebrewCatalogueSearch = ""
  @Published var managedCatalogueSearch = ""
  @Published private var isReplacementReady = false
  @Published private(set) var catalogueCounts: BrewMDMCatalogueCountsPresentation?
  @Published private(set) var statusTransitions: [BrewMDMStatusTransition] = []

  private var currentStatusBanners: Set<String>?
  private var currentApprovals: Set<String>?
  private var currentUpgradeBanners: Set<String>?
  private let client: any BrewMDMDaemonStatusRequesting
  // The app owns this status owner and its fixed client for one companion
  // process. Each XPC exchange still lets the daemon attest the caller.
  let managedCatalogueModel: BrewMDMManagedCatalogueModel?
  let notices: BrewMDMNoticesModel
  let commandLineTools: BrewMDMCommandLineToolsModel
  private let postResultAnnouncement: BrewMDMResultAnnouncementPoster
  private let catalogueClient: (any BrewMDMDaemonCatalogueRequesting)?
  private let selfInstallClient: (any BrewMDMDaemonSelfInstallRequesting)?
  private let notifications: any BrewMDMNotificationDelivering
  private let sleep: @Sendable (UInt64) async throws -> Void
  private let now: @Sendable () -> Date
  private let installedAgentVersion: () -> String?
  private let previousAgentVersion: () -> String?
  private let recordAgentVersion: (String) -> Void
  private var refreshGeneration = 0
  private var setupProgressInFlight: Int?
  private var lastObservedSnapshot: BrewMDMDaemonStatusSnapshot?
  private var lastObservedRequests: [String: CatalogueRequestV1] = [:]
  private var enrollmentExpiryObservation:
    (
      expiresAt: UInt64,
      remaining: UInt64,
      announced: Set<String>
    )?
  private var catalogueSnapshotCache: (snapshot: BrewMDMDaemonCatalogueSnapshot, fetchedAt: Date)?
  private var didEvaluateInstalledVersion = false
  private var isPreparingNotifications = false
  private var deferralNotificationTracker = BrewMDMUpgradeDeferralNotificationTracker()

  static let statusRefreshIntervalSeconds = UInt64(
    CompanionAppRuntimeLimitsV1.statusRefreshIntervalSeconds
  )

  init(
    client: any BrewMDMDaemonStatusRequesting,
    catalogueClient: (any BrewMDMDaemonCatalogueRequesting)? = nil,
    selfInstallClient: (any BrewMDMDaemonSelfInstallRequesting)? = nil,
    notifications: any BrewMDMNotificationDelivering = BrewMDMNoopNotificationDelivery(),
    postResultAnnouncement: @escaping BrewMDMResultAnnouncementPoster = { _ in },
    now: @escaping @Sendable () -> Date = Date.init,
    installedAgentVersion: @escaping () -> String? = {
      Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    },
    previousAgentVersion: @escaping () -> String? = {
      UserDefaults.standard.string(forKey: "notifications.lastAgentVersion")
    },
    recordAgentVersion: @escaping (String) -> Void = {
      UserDefaults.standard.set($0, forKey: "notifications.lastAgentVersion")
    },
    sleep: @escaping @Sendable (UInt64) async throws -> Void = { seconds in
      try await Task.sleep(for: .seconds(Int64(seconds)))
    }
  ) {
    self.client = client
    self.postResultAnnouncement = postResultAnnouncement
    managedCatalogueModel = (client as? any BrewMDMManagedCatalogueRequesting).map {
      BrewMDMManagedCatalogueModel(client: $0, postResultAnnouncement: postResultAnnouncement)
    }
    self.catalogueClient =
      catalogueClient
      ?? (client as? any BrewMDMDaemonCatalogueRequesting)
    self.selfInstallClient =
      selfInstallClient
      ?? (client as? any BrewMDMDaemonSelfInstallRequesting)
    self.notifications = notifications
    notices = BrewMDMNoticesModel(
      client: client as? any BrewMDMCompanionNoticesRequesting, notifications: notifications,
      postResultAnnouncement: postResultAnnouncement, now: now
    )
    commandLineTools = BrewMDMCommandLineToolsModel(
      read: { [statusClient = client as? BrewMDMDaemonStatusClient] in
        try? await statusClient?.commandLineTools()
      },
      postResultAnnouncement: postResultAnnouncement
    )
    self.now = now
    self.installedAgentVersion = installedAgentVersion
    self.previousAgentVersion = previousAgentVersion
    self.recordAgentVersion = recordAgentVersion
    self.sleep = sleep
  }

  var isDaemonReachable: Bool { daemonConnection == .connected }

  var pendingNativeUpdatesClient: (any BrewMDMPendingNativeUpdatesRequesting)? {
    guard status.isEnrolled, isDaemonReachable else { return nil }
    return client as? any BrewMDMPendingNativeUpdatesRequesting
  }

  var daemonConnection: BrewMDMDaemonConnectionPresentation {
    snapshot == nil || isSnapshotStale ? .disconnected : .connected
  }

  var activeOperation: BrewMDMDaemonOperationSummary? { snapshot?.activeOperation }

  var upgradeDeferrals: [BrewMDMDaemonUpgradeDeferralSummary] {
    snapshot?.upgradeDeferrals ?? []
  }

  var activeUpgradeDeferrals: [BrewMDMDaemonUpgradeDeferralSummary] {
    upgradeDeferrals.filter(\.state.isActionable)
  }

  var administratorContact: BrewMDMDaemonAdministratorContact? {
    snapshot?.administratorContact
  }

  var administratorContactActionURL: URL? {
    administratorContact.flatMap { URL(string: "mailto:\($0.email)") }
  }

  var endpointLogStreamStatus: BrewMDMDaemonEndpointLogStreamStatus? {
    snapshot?.endpointLogStream
  }

  var endpointLogStreamStateText: String {
    guard let endpointLogStreamStatus else { return "not-supplied" }
    return Self.endpointLogStreamStateText(endpointLogStreamStatus)
  }

  var endpointLogStreamExpiresAtText: String? {
    guard let expiresAt = endpointLogStreamStatus?.expiresAt else { return nil }
    return String(expiresAt)
  }

  var endpointLogStreamExpiresAtDisplayText: String? {
    guard let expiresAt = endpointLogStreamStatus?.expiresAt else { return nil }
    return Date(timeIntervalSince1970: TimeInterval(expiresAt)).formatted(
      date: .abbreviated,
      time: .standard
    )
  }

  var endpointLogStreamDeliveryHealthText: String {
    guard let status = endpointLogStreamStatus else { return "not-supplied" }
    switch status.state {
    case .neverConfigured, .constructionFailed, .statusUnavailable:
      return "not-applicable"
    case .disabled, .enabled, .expired:
      return status.deliveryHealth.rawValue
    }
  }

  var endpointLogStreamLastAcknowledgedSequenceText: String {
    endpointLogStreamStatus?.lastAcknowledgedSequenceString ?? "not-supplied"
  }

  var diagnosticsText: String {
    var lines = [
      BrewMDMNativePresentation.diagnosticsText(
        status: status,
        snapshot: snapshot,
        connection: daemonConnection,
        isSnapshotStale: isSnapshotStale
      ),
      "endpointLogStreamState: \(endpointLogStreamStateText)",
      "endpointLogStreamDeliveryHealth: \(endpointLogStreamDeliveryHealthText)",
      "endpointLogStreamLastAcknowledgedSequence: \(endpointLogStreamLastAcknowledgedSequenceText)",
      "upgradeDeferralCount: \(upgradeDeferrals.count)",
    ]
    if let expiresAt = endpointLogStreamExpiresAtText {
      lines.append("endpointLogStreamExpiresAt: \(expiresAt)")
    }
    return lines.joined(separator: "\n")
  }

  static func endpointLogStreamStateText(
    _ status: BrewMDMDaemonEndpointLogStreamStatus
  ) -> String {
    switch status.state {
    case .disabled:
      "disabled"
    case .enabled:
      "enabled"
    case .expired:
      "expired"
    case .neverConfigured:
      "never-configured"
    case .constructionFailed:
      "construction-failed"
    case .statusUnavailable:
      "status-unavailable"
    }
  }

  var completedOperations: [BrewMDMDaemonOperationSummary] {
    snapshot?.operationHistory ?? []
  }

  func installedVersionPresentation(for entry: CatalogueEntryV1) -> String? {
    let values = snapshot?.installedVersions.compactMap { installed -> String? in
      installed.kind.rawValue == entry.kind.rawValue && installed.identity == entry.identity
        ? installed.version : nil
    } ?? []
    guard !values.isEmpty else { return nil }
    return Array(Set(values)).sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }.joined(separator: ", ")
  }

  var compliancePresentation: BrewMDMCompliancePresentation {
    guard let compliance = snapshot?.compliance else { return .unavailable }
    switch compliance {
    case .notEvaluated:
      return .notEvaluated
    case .compliant:
      return .compliant
    case .nonCompliant:
      return .needsAttention(reason: snapshot?.complianceOutcome.map(Self.complianceReason))
    }
  }

  var complianceReason: String? {
    guard case .needsAttention(let reason) = compliancePresentation else { return nil }
    return reason
  }

  private static func complianceReason(_ outcome: HomebrewContainmentOutcomeV1) -> String {
    switch outcome {
    case .policyUnavailableOrCorrupt: "The containment policy was unavailable or corrupt."
    case .targetDenied: "The requested software was denied by policy."
    case .predictionUnavailableOrAmbiguous: "The predicted changes were unavailable or ambiguous."
    case .predictedMemberDenied: "A predicted change was denied by policy."
    case .preStateChanged: "The software state changed before execution."
    case .executedContained: "The operation completed within containment."
    case .executedWithAdmittedDivergence: "The operation completed with admitted divergence."
    case .executionFailedContained: "The operation failed but remained contained."
    case .containmentBreach: "The operation breached containment."
    case .containmentUnknown: "Containment could not be verified."
    }
  }

  var menuBarPresentation: BrewMDMMenuBarPresentation {
    BrewMDMNativePresentation.menuBar(
      status: status,
      snapshot: snapshot,
      connection: daemonConnection
    )
  }

  var statusLabel: String {
    switch status {
    case .starting:
      "Starting"
    case .notConfigured:
      "Not configured"
    case .awaitingApproval:
      "Waiting for approval"
    case .enrolled:
      "Enrolled"
    case .notConverging(.reportDeliveryWaiting):
      "Enrolled · changes waiting"
    case .notConverging:
      "Needs attention"
    case .failedClosed:
      "Blocked"
    case .unavailable:
      "Status is unavailable"
    }
  }

  var hasUnsavedText: Bool {
    requestDraft.hasText || !homebrewCatalogueSearch.isEmpty || !managedCatalogueSearch.isEmpty
  }

  var isRelaunchWaitingForText: Bool { isReplacementReady && hasUnsavedText }

  var hasUserWorkInFlight: Bool {
    hasUnsavedText || isCatalogueActionRunning || managedCatalogueModel?.isRequestInFlight == true
      || isPreparingNotifications || notices.isPreparingNotifications || !notices.acknowledgementInFlight.isEmpty
  }

  func setReplacementReady(_ ready: Bool) {
    if isReplacementReady != ready { isReplacementReady = ready }
  }

  func discardDraftAndSearches() {
    requestDraft = BrewMDMSoftwareRequestDraft(kind: requestDraft.kind)
    homebrewCatalogueSearch = ""
    managedCatalogueSearch = ""
  }

  func prepareNotifications() async {
    guard !isPreparingNotifications else { return }
    isPreparingNotifications = true
    defer { isPreparingNotifications = false }
    await notifications.prepare()
  }

  func enrollmentExpiryAnnouncement(expiresAt: UInt64, now: Date) -> String? {
    let remaining = BrewMDMEnrollmentAccessibility.remaining(expiresAt: expiresAt, now: now)
    guard var previous = enrollmentExpiryObservation, previous.expiresAt == expiresAt else {
      enrollmentExpiryObservation = (expiresAt, remaining, [])
      return nil
    }
    let monotonicRemaining = min(previous.remaining, remaining)
    let announcement = BrewMDMEnrollmentAccessibility.announcement(
      previousRemaining: previous.remaining,
      remaining: monotonicRemaining
    )
    previous.remaining = monotonicRemaining
    guard let announcement, previous.announced.insert(announcement).inserted else {
      enrollmentExpiryObservation = previous
      return nil
    }
    enrollmentExpiryObservation = previous
    return announcement
  }

  func postEnrollmentExpiryAnnouncement(expiresAt: UInt64, now: Date) {
    guard let announcement = enrollmentExpiryAnnouncement(expiresAt: expiresAt, now: now) else {
      return
    }
    AccessibilityNotification.Announcement(announcement).post()
  }

  func run() async {
    while !Task.isCancelled {
      await refresh()
      do {
        try await sleep(Self.statusRefreshIntervalSeconds)
      } catch {
        return
      }
    }
  }

  func refresh() async {
    refreshGeneration &+= 1
    let generation = refreshGeneration
    isRefreshing = true
    do {
      let refreshedSnapshot = try await client.status()
      guard generation == refreshGeneration else { return }
      let previousSnapshot = lastObservedSnapshot
      let wasDisconnected = isSnapshotStale
      lastObservedSnapshot = refreshedSnapshot
      snapshot = refreshedSnapshot
      isSnapshotStale = false
      status = BrewMDMAppStatus(snapshot: refreshedSnapshot)
      let canReadCatalogue = refreshedSnapshot.state == .enrolled
        || refreshedSnapshot.blockingReason == .reportDeliveryWaiting
      if !canReadCatalogue {
        invalidateCatalogue(reason: "The catalogue becomes available after enrollment.")
      }
      if refreshedSnapshot.state.canReadSetupProgress {
        // Ordinary status replies should schedule the next read, not cancel one
        // that is still waiting on the daemon or its control plane.
        if setupProgressInFlight == nil {
          setupProgressReadID = generation
        }
      } else {
        invalidateSetupProgressRead()
      }
      recordTransitions(
        previous: previousSnapshot,
        current: refreshedSnapshot,
        wasDisconnected: wasDisconnected
      )
      for announcement in BrewMDMOperationAccessibility.announcements(
        previous: previousSnapshot,
        current: refreshedSnapshot
      ) {
        AccessibilityNotification.Announcement(announcement).post()
      }
      guard await deliverStatusNotifications(
        previous: previousSnapshot,
        current: refreshedSnapshot,
        canReadCatalogue: canReadCatalogue,
        generation: generation
      ), await deliverDeferralNotifications(for: refreshedSnapshot, generation: generation) else { return }
      if !didEvaluateInstalledVersion, let installedVersion = installedAgentVersion() {
        didEvaluateInstalledVersion = true
        let previousVersion = previousAgentVersion()
        recordAgentVersion(installedVersion)
        if let previousVersion, previousVersion != installedVersion {
          await notifications.deliver(BrewMDMCompanionNotification(
            category: .updates,
            title: "BrewMDM updated",
            body: "The agent was updated from \(previousVersion) to \(installedVersion)."
          ))
        }
      }
      guard generation == refreshGeneration else { return }
      if canReadCatalogue {
        await refreshCatalogue(generation: generation)
      }
    } catch {
      guard generation == refreshGeneration else { return }
      invalidateSetupProgressRead()
      isSnapshotStale = snapshot != nil
      status = .unavailable
      if snapshot != nil { appendTransition("Daemon disconnected") }
      invalidateCatalogue(reason: "The local daemon is unavailable.")
    }
    guard generation == refreshGeneration else { return }
    isRefreshing = false
  }

  func refreshSetupProgress(for readID: Int) async {
    guard canReadSetupProgress, readID == setupProgressReadID, setupProgressInFlight == nil,
      !Task.isCancelled, let client = client as? any BrewMDMSetupProgressRequesting
    else { return }
    setupProgressInFlight = readID
    let progress = try? await client.setupProgress()
    guard setupProgressInFlight == readID else { return }
    setupProgressInFlight = nil
    guard !Task.isCancelled, canReadSetupProgress else { return }
    setupProgress = progress
  }

  func clearSetupProgress() { setupProgress = nil }

  private func invalidateSetupProgressRead() {
    setupProgressInFlight = nil
    clearSetupProgress()
  }

  var canReadSetupProgress: Bool {
    !isSnapshotStale && snapshot?.state.canReadSetupProgress == true
  }

  private func recordTransitions(
    previous: BrewMDMDaemonStatusSnapshot?,
    current: BrewMDMDaemonStatusSnapshot,
    wasDisconnected: Bool
  ) {
    guard let previous else { return }
    if wasDisconnected { appendTransition("Daemon reconnected") }
    if previous.state != current.state { appendTransition("Status: \(statusLabel)") }
    if previous.compliance != current.compliance {
      appendTransition("Compliance: \(compliancePresentationText(current.compliance))")
    }
    if previous.endpointLogStream.state != current.endpointLogStream.state
      || previous.endpointLogStream.expiresAt != current.endpointLogStream.expiresAt
    {
      appendTransition(
        "Endpoint log stream: \(Self.endpointLogStreamStateText(current.endpointLogStream))"
      )
    }
    if previous.endpointLogStream.deliveryHealth != current.endpointLogStream.deliveryHealth {
      appendTransition(
        "Endpoint log delivery: \(current.endpointLogStream.deliveryHealth.rawValue)"
      )
    }
    if previous.activeOperation?.presentationID != current.activeOperation?.presentationID
      || previous.activeOperation?.state != current.activeOperation?.state
    {
      if let operation = current.activeOperation {
        appendTransition("Operation: \(BrewMDMNativePresentation.operationTitle(operation))")
      }
    }
    if previous.recentOperation?.presentationID != current.recentOperation?.presentationID
      || previous.recentOperation?.state != current.recentOperation?.state
    {
      if let operation = current.recentOperation {
        appendTransition("Operation: \(BrewMDMNativePresentation.operationTitle(operation))")
      }
    }
    let previousDeferrals = Dictionary(
      uniqueKeysWithValues: previous.upgradeDeferrals.map { ($0.presentationID, $0.state) }
    )
    for deferral in current.upgradeDeferrals where previousDeferrals[deferral.presentationID] != deferral.state {
      let presentation = BrewMDMNativePresentation.upgradeDeferral(deferral, now: now())
      appendTransition("Upgrade: \(deferral.targetIdentity) - \(presentation.stateTitle)")
    }
  }

  private func compliancePresentationText(_ compliance: BrewMDMDaemonComplianceState) -> String {
    switch compliance {
    case .notEvaluated: "Not evaluated"
    case .compliant: "Compliant"
    case .nonCompliant: "Needs attention"
    }
  }

  private func appendTransition(_ text: String) {
    guard let transition = BrewMDMStatusTransition(text), statusTransitions.first?.text != text else {
      return
    }
    statusTransitions.insert(transition, at: 0)
    if statusTransitions.count > Int(CompanionAppRuntimeLimitsV1.statusTransitionEntryCount) {
      statusTransitions.removeLast(statusTransitions.count - Int(CompanionAppRuntimeLimitsV1.statusTransitionEntryCount))
    }
  }

  func install(_ entry: CatalogueEntryV1) async {
    guard !isCatalogueActionRunning else { return }
    guard entry.selfInstallable, entry.kind == .formula else {
      presentCatalogueAction(
        .selfInstall, outcome: .failure,
        message: entry.selfInstallUnavailableReason ?? "This package is unavailable for self-install."
      )
      return
    }
    guard let selfInstallClient else {
      presentCatalogueAction(
        .selfInstall, outcome: .failure,
        message: "Self-install is unavailable because the companion cannot reach the local daemon."
      )
      return
    }
    guard let packageKind = HomebrewPackageKindV1(rawValue: entry.kind.rawValue) else {
      presentCatalogueAction(
        .selfInstall, outcome: .failure, message: "This package kind is unavailable for self-install."
      )
      return
    }
    isCatalogueActionRunning = true
    defer { isCatalogueActionRunning = false }
    do {
      _ = try await selfInstallClient.selfInstall(
        packageKind: packageKind,
        packageIdentity: entry.identity
      )
      presentCatalogueAction(.selfInstall, outcome: .success, message: "Install requested.")
      await refresh()
    } catch let error as BrewMDMDaemonSelfInstallClientError {
      presentCatalogueAction(.selfInstall, outcome: .failure, message: Self.selfInstallFailurePresentation(error))
    } catch {
      presentCatalogueAction(
        .selfInstall, outcome: .failure, message: "The install request failed before the server accepted it."
      )
    }
  }

  func requestCatalogueItem(
    kind: CataloguePackageKindV1,
    identity: String,
    justification: String
  ) async {
    guard !isCatalogueActionRunning else { return }
    let submitted = BrewMDMSoftwareRequestDraft(kind: kind, identity: identity, justification: justification)
    requestDraft = submitted
    guard let catalogueClient else {
      presentCatalogueAction(
        .softwareRequest, outcome: .failure,
        message: "Software requests are unavailable because the local daemon cannot be reached."
      )
      return
    }
    isCatalogueActionRunning = true
    defer { isCatalogueActionRunning = false }
    do {
      let request = try await catalogueClient.requestCatalogueItem(
        packageKind: kind,
        packageIdentity: identity,
        justification: justification
      )
      if requestDraft == submitted {
        requestDraft = BrewMDMSoftwareRequestDraft(kind: kind)
      }
      presentCatalogueAction(.softwareRequest, outcome: .success, message: "Request submitted.")
      if case .available(
        let entries,
        let requests,
        let justificationUTF8BytesMaximum
      ) = cataloguePresentation {
        cataloguePresentation = .available(
          entries: entries,
          requests: [request] + requests.filter { $0.requestId != request.requestId },
          justificationUTF8BytesMaximum: justificationUTF8BytesMaximum
        )
      }
    } catch let error as BrewMDMDaemonCatalogueClientError {
      presentCatalogueAction(.softwareRequest, outcome: .failure, message: Self.catalogueRequestFailurePresentation(error))
    } catch {
      presentCatalogueAction(
        .softwareRequest, outcome: .failure, message: "The software request failed before the server accepted it."
      )
    }
  }

  private func presentCatalogueAction(
    _ action: BrewMDMCatalogueAction, outcome: BrewMDMCatalogueActionOutcome, message: String
  ) {
    let result = BrewMDMCatalogueActionPresentation(action: action, outcome: outcome, message: message)
    catalogueActionMessage = result
    postResultAnnouncement(outcome == .success ? "\(result.title)." : "\(result.title). \(result.message)")
  }

  func dismissCatalogueActionMessage() {
    catalogueActionMessage = nil
  }

  // Only reuse a cached response while daemon status continues to allow catalogue reads.
  private func invalidateCatalogue(reason: String) {
    catalogueSnapshotCache = nil
    catalogueCounts = nil
    cataloguePresentation = .unavailable(reason: reason)
  }

  private func refreshCatalogue(generation: Int) async {
    guard let catalogueClient else {
      cataloguePresentation = .unavailable(
        reason: "The daemon did not provide a policy-derived catalogue."
      )
      return
    }
    cataloguePresentation = .loading
    do {
      let catalogue = try await catalogueClient.catalogue()
      guard generation == refreshGeneration else { return }
      // `catalogue()` returns only a secure-decoded, constructor-validated
      // snapshot. Invalid XPC payloads therefore cannot enter this cache.
      catalogueSnapshotCache = (catalogue, now())
      await deliverRequestNotifications(catalogue.requests)
      guard generation == refreshGeneration else { return }
      cataloguePresentation = .available(
        entries: catalogue.entries,
        requests: catalogue.requests,
        justificationUTF8BytesMaximum: catalogue.justificationUTF8BytesMaximum
      )
      catalogueCounts = Self.catalogueCounts(for: catalogue, isStale: false)
    } catch let error as BrewMDMDaemonCatalogueClientError {
      guard generation == refreshGeneration else { return }
      if let cached = validCachedCatalogue() {
        cataloguePresentation = .available(
          entries: cached.entries,
          requests: cached.requests,
          justificationUTF8BytesMaximum: cached.justificationUTF8BytesMaximum
        )
        catalogueCounts = Self.catalogueCounts(for: cached, isStale: true)
        return
      }
      catalogueCounts = nil
      cataloguePresentation = .unavailable(
        reason: Self.catalogueFailurePresentation(error)
      )
    } catch {
      guard generation == refreshGeneration else { return }
      if let cached = validCachedCatalogue() {
        cataloguePresentation = .available(
          entries: cached.entries,
          requests: cached.requests,
          justificationUTF8BytesMaximum: cached.justificationUTF8BytesMaximum
        )
        catalogueCounts = Self.catalogueCounts(for: cached, isStale: true)
        return
      }
      catalogueCounts = nil
      cataloguePresentation = .unavailable(
        reason: "The authorised catalogue could not be loaded."
      )
    }
  }

  private func validCachedCatalogue() -> BrewMDMDaemonCatalogueSnapshot? {
    guard let cached = catalogueSnapshotCache else { return nil }
    let age = now().timeIntervalSince(cached.fetchedAt)
    guard age >= 0,
      age <= TimeInterval(CompanionAppRuntimeLimitsV1.catalogueSnapshotCacheMaxAgeSeconds)
    else {
      catalogueSnapshotCache = nil
      return nil
    }
    return cached.snapshot
  }

  private static func catalogueCounts(
    for snapshot: BrewMDMDaemonCatalogueSnapshot,
    isStale: Bool
  ) -> BrewMDMCatalogueCountsPresentation {
    BrewMDMCatalogueCountsPresentation(
      available: snapshot.entries.filter { !$0.required }.count,
      installed: nil,
      isStale: isStale
    )
  }

  private static func catalogueFailurePresentation(
    _ error: BrewMDMDaemonCatalogueClientError
  ) -> String {
    switch error {
    case .unavailable(.httpStatus(let statusCode)):
      "The authorised catalogue could not be loaded: the server returned HTTP status \(statusCode)."
    case .unavailable(.transportFailure):
      "The authorised catalogue could not be loaded: the daemon could not reach the server."
    case .unavailable(.invalidResponse):
      "The authorised catalogue could not be loaded: the server returned an invalid response."
    case .connectionUnavailable, .replyMismatch, .invalidReply, .denied:
      "The authorised catalogue could not be loaded."
    }
  }

  private static func selfInstallFailurePresentation(
    _ error: BrewMDMDaemonSelfInstallClientError
  ) -> String {
    switch error {
    case .connectionUnavailable:
      "The install request could not be completed through the local daemon."
    case .replyMismatch, .invalidReply:
      "The local daemon returned an invalid install response."
    case .denied:
      "The install request was denied before an operation was created."
    case .conflict:
      "The server reported a conflict for this install request."
    case .rateLimited:
      "The server is rate limiting install requests. Try again later."
    }
  }

  private static func catalogueRequestFailurePresentation(
    _ error: BrewMDMDaemonCatalogueClientError
  ) -> String {
    switch error {
    case .connectionUnavailable:
      "The software request could not reach the local daemon."
    case .replyMismatch, .invalidReply:
      "The local daemon returned an invalid software request response."
    case .denied:
      "The software request was denied before it was submitted."
    case .unavailable(.httpStatus(let statusCode)):
      "The software request was not accepted: the server returned HTTP status \(statusCode)."
    case .unavailable(.transportFailure):
      "The software request was not accepted because the daemon could not complete the server request."
    case .unavailable(.invalidResponse):
      "The software request was not accepted because the server returned an invalid response."
    }
  }

  static func requestNotification(
    for request: CatalogueRequestV1
  ) -> BrewMDMCompanionNotification? {
    let title: String
    let body: String
    switch request.state {
    case .approved:
      title = "Software request approved"
      body = "\(request.identity) was approved. You can install it from Catalogue."
    case .rejected:
      title = "Software request rejected"
      if let rejectionReason = request.rejectionReason {
        body = "\(request.identity) was rejected: \(rejectionReason)"
      } else {
        body = "\(request.identity) was rejected."
      }
    case .withdrawn:
      title = "Software request withdrawn"
      body = "\(request.identity) was withdrawn before it was decided."
    case .pending:
      return nil
    }
    return BrewMDMCompanionNotification(
      category: .requests, title: title, body: body,
      identifier: request.state == .approved ? "software-approval.\(request.requestId)" : nil
    )
  }

  private func deliverRequestNotifications(_ current: [CatalogueRequestV1]) async {
    let approvals = Set(current.filter { $0.state == .approved }.map { "software-approval.\($0.requestId)" })
    if currentApprovals != approvals {
      currentApprovals = approvals
      await notifications.retainDelivered(prefix: "software-approval.", keeping: approvals)
      guard currentApprovals == approvals else { return }
    }
    let previousRequests = lastObservedRequests
    lastObservedRequests = Dictionary(
      uniqueKeysWithValues: current.map { ($0.requestId, $0) }
    )
    for request in current {
      guard let previous = previousRequests[request.requestId],
        previous.state != request.state
      else {
        continue
      }
      guard let notification = Self.requestNotification(for: request) else { continue }
      await notifications.deliver(notification)
      if let id = notification.identifier, currentApprovals?.contains(id) == false {
        await notifications.withdraw([id])
      }
    }
  }
}

struct BrewMDMUnavailableStatusClient: BrewMDMDaemonStatusRequesting {
  func status() async throws -> BrewMDMDaemonStatusSnapshot {
    throw BrewMDMDaemonStatusClientError.connectionUnavailable
  }
}

extension BrewMDMStatusViewModel {
  /// Withdraws and delivers the banners about this Mac's state. False means a
  /// newer refresh took over and the caller stops.
  private func deliverStatusNotifications(
    previous: BrewMDMDaemonStatusSnapshot?,
    current: BrewMDMDaemonStatusSnapshot,
    canReadCatalogue: Bool,
    generation: Int
  ) async -> Bool {
    var statusBanners: Set<String> = []
    if status.isEnrolled {
      statusBanners.insert("device-state.enrolled")
      statusBanners.insert("device-state.\(current.compliance.rawValue)")
    }
    if currentStatusBanners != statusBanners {
      await notifications.retainDelivered(prefix: "device-state.", keeping: statusBanners)
      guard generation == refreshGeneration else { return false }
      currentStatusBanners = statusBanners
    }
    if !canReadCatalogue, currentApprovals != [] {
      await notifications.retainDelivered(prefix: "software-approval.", keeping: [])
      guard generation == refreshGeneration else { return false }
      currentApprovals = []
    }
    for notification in BrewMDMNotificationTransition.notifications(
      previous: previous,
      current: current
    ) {
      await notifications.deliver(notification)
      if generation != refreshGeneration {
        if let id = notification.identifier, currentStatusBanners?.contains(id) == false {
          await notifications.withdraw([id])
        }
        return false
      }
    }
    return true
  }

  private func deliverDeferralNotifications(for current: BrewMDMDaemonStatusSnapshot, generation: Int) async -> Bool {
    let banners = Set(current.upgradeDeferrals.map(BrewMDMUpgradeDeferralNotificationTracker.bannerID))
    if banners != currentUpgradeBanners {
      await notifications.retainDelivered(
        prefix: BrewMDMUpgradeDeferralNotificationTracker.bannerPrefix, keeping: banners
      )
      guard generation == refreshGeneration else { return false }
      currentUpgradeBanners = banners
    }
    for notification in deferralNotificationTracker.notifications(
      for: current.upgradeDeferrals,
      now: now()
    ) {
      await notifications.deliver(notification)
      if generation != refreshGeneration {
        if let id = notification.identifier, currentUpgradeBanners?.contains(id) == false {
          await notifications.withdraw([id])
        }
        return false
      }
    }
    return true
  }
}
