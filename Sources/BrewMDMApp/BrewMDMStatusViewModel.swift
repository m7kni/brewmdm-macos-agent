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
  case available(entries: [CatalogueEntryV1], requests: [CatalogueRequestV1])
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

  var menuBarSystemImage: String {
    switch status {
    case .enrolled where snapshot?.compliance == .nonCompliant:
      "checkmark.shield.trianglebadge.exclamationmark"
    case .enrolled:
      "checkmark.shield"
    case .notConverging:
      "exclamationmark.arrow.trianglehead.2.clockwise.rotate.90"
    case .awaitingApproval:
      "person.badge.clock"
    case .starting:
      "hourglass"
    case .failedClosed, .unavailable:
      "exclamationmark.shield"
    }
  }

  var statusLabel: String {
    switch status {
    case .starting:
      "Starting"
    case .awaitingApproval:
      "Approval needed"
    case .enrolled:
      "Enrolled"
    case .notConverging:
      "Needs attention"
    case .failedClosed:
      "Blocked"
    case .unavailable:
      "Daemon unavailable"
    }
  }

  func prepareNotifications() async {
    await notifications.prepare()
  }

  func run() async {
    await prepareNotifications()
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
      for notification in BrewMDMNotificationTransition.notifications(
        previous: previousSnapshot,
        current: refreshedSnapshot
      ) {
        await notifications.deliver(notification)
      }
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
      if case .available(let entries, let requests) = cataloguePresentation {
        cataloguePresentation = .available(
          entries: entries,
          requests: [request] + requests.filter { $0.requestId != request.requestId }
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
      lastObservedRequests = Dictionary(
        uniqueKeysWithValues: catalogue.requests.map { ($0.requestId, $0) }
      )
      cataloguePresentation = .available(
        entries: catalogue.entries,
        requests: catalogue.requests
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

  private func deliverRequestNotifications(_ current: [CatalogueRequestV1]) async {
    for request in current {
      guard let previous = lastObservedRequests[request.requestId],
        previous.state != request.state
      else {
        continue
      }
      let body: String
      switch request.state {
      case .approved:
        body = "Your request for \(request.identity) was approved for policy activation."
      case .rejected:
        body =
          request.rejectionReason.map {
            "Your request for \(request.identity) was rejected: \($0)"
          } ?? "Your request for \(request.identity) was rejected."
      case .withdrawn:
        body = "Your request for \(request.identity) was withdrawn."
      case .pending:
        continue
      }
      await notifications.deliver(
        BrewMDMCompanionNotification(
          title: "Software request updated",
          body: body
        ))
    }
  }
}

struct BrewMDMUnavailableStatusClient: BrewMDMDaemonStatusRequesting {
  func status() async throws -> BrewMDMDaemonStatusSnapshot {
    throw BrewMDMDaemonStatusClientError.connectionUnavailable
  }
}
