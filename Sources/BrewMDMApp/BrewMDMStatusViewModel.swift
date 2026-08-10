import Accessibility
import BrewMDMProtocol
import BrewMDMXPC
import Foundation

enum BrewMDMAppStatus: Equatable, Sendable {
  case starting
  case awaitingApproval(BrewMDMEnrollmentPresentation)
  case enrolled
  case notConverging(BrewMDMDaemonBlockingReason)
  case failedClosed
  case unavailable

  init(snapshot: BrewMDMDaemonStatusSnapshot) {
    switch snapshot.state {
    case .starting:
      self = .starting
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
    "Enrollment code, \(spelledOut(code)), expires in \(countdown(expiresAt: expiresAt, now: now))"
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
      previous.recentOperation?.operationID != recent.operationID
        || previous.recentOperation?.state != recent.state
    {
      values.append(
        "\(recent.targetIdentity), \(BrewMDMNativePresentation.operationState(recent.state).title)"
      )
    }

    if let active = current.activeOperation,
      active.state == .running,
      previous.activeOperation?.operationID != active.operationID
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
  // The frozen daemon status snapshot has no reason field. Keeping this
  // optional prevents the app from inventing a cause for non-compliance.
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

@MainActor
final class BrewMDMStatusViewModel: ObservableObject {
  @Published private(set) var status: BrewMDMAppStatus = .unavailable
  @Published private(set) var snapshot: BrewMDMDaemonStatusSnapshot?
  @Published private(set) var isSnapshotStale = false
  @Published private(set) var isRefreshing = false
  @Published private(set) var cataloguePresentation: BrewMDMCataloguePresentation =
    .unavailable(reason: "The daemon did not provide a policy-derived catalogue.")
  @Published private(set) var catalogueActionMessage: BrewMDMCatalogueActionPresentation?
  @Published private(set) var isCatalogueActionRunning = false

  private let client: any BrewMDMDaemonStatusRequesting
  private let catalogueClient: (any BrewMDMDaemonCatalogueRequesting)?
  private let selfInstallClient: (any BrewMDMDaemonSelfInstallRequesting)?
  private let notifications: any BrewMDMNotificationDelivering
  private let sleep: @Sendable (UInt64) async throws -> Void
  private var refreshGeneration = 0
  private var lastObservedSnapshot: BrewMDMDaemonStatusSnapshot?
  private var lastObservedRequests: [String: CatalogueRequestV1] = [:]
  private var enrollmentExpiryObservation:
    (
      expiresAt: UInt64,
      remaining: UInt64,
      announced: Set<String>
    )?

  static let statusRefreshIntervalSeconds = UInt64(
    CompanionAppRuntimeLimitsV1.statusRefreshIntervalSeconds
  )

  init(
    client: any BrewMDMDaemonStatusRequesting,
    catalogueClient: (any BrewMDMDaemonCatalogueRequesting)? = nil,
    selfInstallClient: (any BrewMDMDaemonSelfInstallRequesting)? = nil,
    notifications: any BrewMDMNotificationDelivering = BrewMDMNoopNotificationDelivery(),
    sleep: @escaping @Sendable (UInt64) async throws -> Void = { seconds in
      try await Task.sleep(for: .seconds(Int64(seconds)))
    }
  ) {
    self.client = client
    self.catalogueClient =
      catalogueClient
      ?? (client as? any BrewMDMDaemonCatalogueRequesting)
    self.selfInstallClient =
      selfInstallClient
      ?? (client as? any BrewMDMDaemonSelfInstallRequesting)
    self.notifications = notifications
    self.sleep = sleep
  }

  var isDaemonReachable: Bool { daemonConnection == .connected }

  var daemonConnection: BrewMDMDaemonConnectionPresentation {
    snapshot == nil || isSnapshotStale ? .disconnected : .connected
  }

  var activeOperation: BrewMDMDaemonOperationSummary? { snapshot?.activeOperation }

  // The frozen status seam currently supplies one terminal operation. The
  // UI keeps this as history so it can render a bounded list when the seam
  // later supplies more entries without treating an active operation as one.
  var completedOperations: [BrewMDMDaemonOperationSummary] {
    snapshot?.recentOperation.map { [$0] } ?? []
  }

  var compliancePresentation: BrewMDMCompliancePresentation {
    guard let compliance = snapshot?.compliance else { return .unavailable }
    switch compliance {
    case .notEvaluated:
      return .notEvaluated
    case .compliant:
      return .compliant
    case .nonCompliant:
      return .needsAttention(reason: nil)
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
    case .awaitingApproval:
      "Waiting for approval"
    case .enrolled:
      "Enrolled"
    case .notConverging:
      "Needs attention"
    case .failedClosed:
      "Blocked"
    case .unavailable:
      "Status is unavailable"
    }
  }

  func prepareNotifications() async {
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
      lastObservedSnapshot = refreshedSnapshot
      snapshot = refreshedSnapshot
      isSnapshotStale = false
      status = BrewMDMAppStatus(snapshot: refreshedSnapshot)
      for announcement in BrewMDMOperationAccessibility.announcements(
        previous: previousSnapshot,
        current: refreshedSnapshot
      ) {
        AccessibilityNotification.Announcement(announcement).post()
      }
      for notification in BrewMDMNotificationTransition.notifications(
        previous: previousSnapshot,
        current: refreshedSnapshot
      ) {
        await notifications.deliver(notification)
      }
      guard generation == refreshGeneration else { return }
      if refreshedSnapshot.state == .enrolled {
        await refreshCatalogue(generation: generation)
      } else {
        cataloguePresentation = .unavailable(
          reason: "The catalogue becomes available after enrollment."
        )
      }
    } catch {
      guard generation == refreshGeneration else { return }
      isSnapshotStale = snapshot != nil
      status = .unavailable
      cataloguePresentation = .unavailable(
        reason: "The local daemon is unavailable."
      )
    }
    guard generation == refreshGeneration else { return }
    isRefreshing = false
  }

  func install(_ entry: CatalogueEntryV1) async {
    guard !isCatalogueActionRunning else { return }
    guard entry.selfInstallable, entry.kind == .formula else {
      catalogueActionMessage = BrewMDMCatalogueActionPresentation(
        action: .selfInstall,
        outcome: .failure,
        message: entry.selfInstallUnavailableReason
          ?? "This package is unavailable for self-install."
      )
      return
    }
    guard let selfInstallClient else {
      catalogueActionMessage = BrewMDMCatalogueActionPresentation(
        action: .selfInstall,
        outcome: .failure,
        message: "Self-install is unavailable because the companion cannot reach the local daemon."
      )
      return
    }
    guard let packageKind = HomebrewPackageKindV1(rawValue: entry.kind.rawValue) else {
      catalogueActionMessage = BrewMDMCatalogueActionPresentation(
        action: .selfInstall,
        outcome: .failure,
        message: "This package kind is unavailable for self-install."
      )
      return
    }
    isCatalogueActionRunning = true
    defer { isCatalogueActionRunning = false }
    do {
      let operationID = try await selfInstallClient.selfInstall(
        packageKind: packageKind,
        packageIdentity: entry.identity
      )
      catalogueActionMessage = BrewMDMCatalogueActionPresentation(
        action: .selfInstall,
        outcome: .success,
        message: "Install requested as operation \(operationID.uuidString.lowercased())."
      )
      await refresh()
    } catch let error as BrewMDMDaemonSelfInstallClientError {
      catalogueActionMessage = BrewMDMCatalogueActionPresentation(
        action: .selfInstall,
        outcome: .failure,
        message: Self.selfInstallFailurePresentation(error)
      )
    } catch {
      catalogueActionMessage = BrewMDMCatalogueActionPresentation(
        action: .selfInstall,
        outcome: .failure,
        message: "The install request failed before the server accepted it."
      )
    }
  }

  func requestCatalogueItem(
    kind: CataloguePackageKindV1,
    identity: String,
    justification: String
  ) async {
    guard !isCatalogueActionRunning else { return }
    guard let catalogueClient else {
      catalogueActionMessage = BrewMDMCatalogueActionPresentation(
        action: .softwareRequest,
        outcome: .failure,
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
      catalogueActionMessage = BrewMDMCatalogueActionPresentation(
        action: .softwareRequest,
        outcome: .success,
        message: "Request submitted."
      )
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
      catalogueActionMessage = BrewMDMCatalogueActionPresentation(
        action: .softwareRequest,
        outcome: .failure,
        message: Self.catalogueRequestFailurePresentation(error)
      )
    } catch {
      catalogueActionMessage = BrewMDMCatalogueActionPresentation(
        action: .softwareRequest,
        outcome: .failure,
        message: "The software request failed before the server accepted it."
      )
    }
  }

  func dismissCatalogueActionMessage() {
    catalogueActionMessage = nil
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
      await deliverRequestNotifications(catalogue.requests)
      guard generation == refreshGeneration else { return }
      cataloguePresentation = .available(
        entries: catalogue.entries,
        requests: catalogue.requests,
        justificationUTF8BytesMaximum: catalogue.justificationUTF8BytesMaximum
      )
    } catch let error as BrewMDMDaemonCatalogueClientError {
      guard generation == refreshGeneration else { return }
      cataloguePresentation = .unavailable(
        reason: Self.catalogueFailurePresentation(error)
      )
    } catch {
      guard generation == refreshGeneration else { return }
      cataloguePresentation = .unavailable(
        reason: "The authorised catalogue could not be loaded."
      )
    }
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
    return BrewMDMCompanionNotification(title: title, body: body)
  }

  private func deliverRequestNotifications(_ current: [CatalogueRequestV1]) async {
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
    }
  }
}

struct BrewMDMUnavailableStatusClient: BrewMDMDaemonStatusRequesting {
  func status() async throws -> BrewMDMDaemonStatusSnapshot {
    throw BrewMDMDaemonStatusClientError.connectionUnavailable
  }
}
