import BrewMDMProtocol
import BrewMDMXPC
import Foundation
import SwiftUI

@MainActor
final class BrewMDMManagedCatalogueModel: ObservableObject {
  /// What a request is bound to: an exact package revision, or a licensed App Store app.
  enum Target: Equatable {
    case package(BrewMDMManagedCatalogueSelection)
    case storeApp(BrewMDMManagedCatalogueStoreSelection)

    init?(_ row: ManagedCatalogueItemV2) {
      guard let selection = try? BrewMDMManagedCatalogueSelection(row) else { return nil }
      self = .package(selection)
    }

    init?(_ row: ManagedCatalogueStoreItemV3) {
      guard let selection = try? BrewMDMManagedCatalogueStoreSelection(row) else { return nil }
      self = .storeApp(selection)
    }

    /// Swift compares strings by canonical equivalence; a version is compared by its bytes.
    func matches(_ other: Target) -> Bool {
      guard self == other else { return false }
      guard case .package(let mine) = self, case .package(let theirs) = other else { return true }
      return mine.targetVersion.utf8.elementsEqual(theirs.targetVersion.utf8)
    }
  }

  struct Selection: Equatable {
    let pageID: UUID
    let key: UUID
    let target: Target
    let title: String
    /// The Mac has an older copy, so the confirmation asks for an update.
    let isUpdate: Bool
  }

  struct Page {
    let id = UUID()
    let version: BrewMDMManagedCatalogueVersion
    var rows: [ManagedCatalogueItemV2]
    var storeRows: [ManagedCatalogueStoreItemV3]
    /// Keyed by item ID. Empty for a page from a server older than v4.
    var installs: [String: BrewMDMManagedInstall] = [:]
    let next: String?
    /// The category this page is filtered to; nil browses every category.
    var category: String?
    var action: Action = .idle
  }

  enum Action {
    case idle
    case submitting
    case retry(Selection)
    case recorded
    case refused
  }

  private struct Intent {
    enum Phase { case submitting, retry, recorded }

    let target: Target
    let key: UUID
    var phase: Phase = .submitting
  }

  private struct Offer {
    let title: String
    let requestAvailable: Bool
  }

  private enum Recorded {
    case package(ManagedCatalogueRequestSummaryV1)
    case storeApp(ManagedCatalogueStoreRequestSummaryV3)
  }

  enum Presentation {
    case idle
    case loading
    case ready(Page)
    case failed(String)
  }

  private struct PageQuery: Equatable {
    let search: String?
    let category: String?
    let cursor: String?
    let lastItemID: String?
    let version: BrewMDMManagedCatalogueVersion
  }

  static let retryMessage = "The request result is unknown. Retry the same request or refresh the catalogue."
  static let recordedMessage = "Request recorded. Refresh the catalogue to check its status."
  static let refusedMessage = "The request was refused. Refresh the catalogue before trying again."
  private static let unverifiedMessage = "The request could not be verified. Refresh the catalogue to see its current state."

  @Published private(set) var presentation = Presentation.idle
  @Published private(set) var pendingConfirmation: Selection?
  private let client: any BrewMDMManagedCatalogueRequesting
  private let postResultAnnouncement: BrewMDMResultAnnouncementPoster
  private var currentQuery: PageQuery?
  private var exchange = UUID()
  // Memory only, for the companion's fixed client, not for an individual pane.
  private var intent: Intent?
  var isRequestInFlight: Bool { intent?.phase == .submitting }

  init(
    client: any BrewMDMManagedCatalogueRequesting,
    postResultAnnouncement: @escaping BrewMDMResultAnnouncementPoster = { _ in }
  ) {
    self.client = client
    self.postResultAnnouncement = postResultAnnouncement
  }

  // Leaving the pane invalidates reads and confirmations, not the send.
  func invalidatePage() {
    exchange = UUID()
    currentQuery = nil
    pendingConfirmation = nil
    presentation = .idle
  }

  func browseOnAppearance() async {
    await load(search: nil, category: nil, cursor: nil, after: nil, clearsRecordedIntent: false)
  }

  /// Searches, optionally within one category. A nil category browses every category.
  func browse(_ text: String, category: String? = nil) async {
    await load(search: text, category: category, cursor: nil, after: nil)
  }

  /// Reloads the current search, category and page position, or browses from the start when idle.
  func refresh() async {
    let target = currentQuery ?? PageQuery(search: nil, category: nil, cursor: nil, lastItemID: nil, version: .installState)
    await load(
      search: target.search, category: target.category, cursor: target.cursor,
      after: target.lastItemID, version: target.version)
  }

  func nextPage() async {
    // The server pages both kinds of item as one run in item order.
    guard case .ready(let page) = presentation, let cursor = page.next,
      let last = [page.rows.last?.itemId, page.storeRows.last?.itemId].compactMap(\.self).max()
    else { return }
    await load(
      search: currentQuery?.search, category: currentQuery?.category,
      cursor: cursor, after: last, version: page.version)
  }

  private func load(
    search: String?, category: String?, cursor: String?, after lastItemID: String?,
    version: BrewMDMManagedCatalogueVersion = .installState, clearsRecordedIntent: Bool = true
  ) async {
    guard !Task.isCancelled else { return }
    let ticket = UUID()
    exchange = ticket
    pendingConfirmation = nil
    // Only a deliberate read begun after success can offer a fresh request.
    // Re-entering the pane is not a fresh request or an explicit refresh.
    if clearsRecordedIntent, intent?.phase == .recorded { intent = nil }
    presentation = .loading
    guard let query = try? BrewMDMManagedCatalogueQuery(
      search: search, category: category, cursor: cursor, version: version)
    else {
      currentQuery = nil
      presentation = .failed("The search is too long or the category is not valid. Change it and try again.")
      return
    }
    currentQuery = PageQuery(
      search: query.search, category: query.category, cursor: query.cursor,
      lastItemID: lastItemID, version: query.version)
    do {
      let reply = try await client.managedCatalogue(query)
      guard exchange == ticket else { return }
      guard !Task.isCancelled else { invalidatePage(); return }
      let first = [reply.items.first?.itemId, reply.storeItems.first?.itemId].compactMap(\.self).min()
      guard lastItemID.map({ last in first.map { $0 > last } ?? true }) ?? true else {
        presentation = .failed("This catalogue page is no longer current. Start a new search.")
        return
      }
      present(Page(
        version: reply.version, rows: reply.items, storeRows: reply.storeItems, installs: reply.installs,
        next: reply.nextCursor, category: query.category))
    } catch {
      guard exchange == ticket else { return }
      guard !Task.isCancelled else { invalidatePage(); return }
      presentation = .failed("The catalogue could not be loaded. Start a new search.")
    }
  }

  func canSelect(_ row: ManagedCatalogueItemV2) -> Bool {
    selection(for: row) != nil
  }

  func canSelect(_ row: ManagedCatalogueStoreItemV3) -> Bool {
    selection(for: row) != nil
  }

  func selection(for row: ManagedCatalogueItemV2) -> Selection? {
    guard case .ready(let page) = presentation, page.rows.contains(row) else { return nil }
    return selection(Target(row), title: row.displayName, in: page)
  }

  func selection(for row: ManagedCatalogueStoreItemV3) -> Selection? {
    guard case .ready(let page) = presentation, page.storeRows.contains(row) else { return nil }
    return selection(Target(row), title: row.displayName, in: page)
  }

  func beginConfirmation(for row: ManagedCatalogueItemV2) {
    pendingConfirmation = selection(for: row)
  }

  func beginConfirmation(for row: ManagedCatalogueStoreItemV3) {
    pendingConfirmation = selection(for: row)
  }

  func cancelConfirmation() {
    pendingConfirmation = nil
  }

  /// Editing the search text leaves visible results in place while cancelling any pending confirmation.
  func searchTextDidChange() {
    pendingConfirmation = nil
  }

  private func selection(_ target: Target?, title: String, in page: Page) -> Selection? {
    guard let target, selectable(target, in: page) else { return nil }
    return Selection(pageID: page.id, key: UUID(), target: target, title: title, isUpdate: isUpdate(target, in: page))
  }

  private func isUpdate(_ target: Target, in page: Page) -> Bool {
    let itemID =
      switch target {
      case .package(let selection): selection.itemID
      case .storeApp(let selection): selection.itemID
      }
    return page.installs[itemID]?.state == .updateAvailable
  }

  private func selectable(_ target: Target, in page: Page) -> Bool {
    guard offer(for: target, in: page)?.requestAvailable == true, intent?.phase != .submitting,
      intent?.target.matches(target) != true
    else { return false }
    if case .refused = page.action { return false }
    return true
  }

  func request(_ selection: Selection) async {
    if pendingConfirmation?.key == selection.key { pendingConfirmation = nil }
    let sending = Intent(target: selection.target, key: selection.key)
    guard !Task.isCancelled, case .ready(let page) = presentation, page.id == selection.pageID,
      offer(for: sending.target, in: page)?.requestAvailable == true
    else { return }
    if intent?.target.matches(selection.target) == true {
      guard intent?.phase == .retry, intent?.key == selection.key else { return }
    } else {
      guard selectable(selection.target, in: page) else { return }
    }
    // Only a confirmed distinct selection replaces an unresolved intent.
    intent = sending
    present(page)
    do {
      let recorded = try await submit(sending)
      guard intent?.key == sending.key else { return }
      record(recorded, on: selection.pageID)
      postResultAnnouncement(Self.recordedMessage)
    } catch {
      guard intent?.key == sending.key else { return }
      let message = handleRequestFailure(error, on: selection.pageID)
      postResultAnnouncement(message)
    }
  }

  /// Sends the request to the daemon, which decides it. Nothing is installed here.
  private func submit(_ intent: Intent) async throws -> Recorded {
    switch intent.target {
    case .package(let selection):
      let request = try await client.requestManagedPackage(selection, key: intent.key)
      guard selection.matches(request) else { throw BrewMDMDaemonCatalogueClientError.invalidReply }
      return .package(request)
    case .storeApp(let selection):
      let request = try await client.requestManagedStoreApp(selection, key: intent.key)
      guard selection.matches(request) else { throw BrewMDMDaemonCatalogueClientError.invalidReply }
      return .storeApp(request)
    }
  }

  private func record(_ recorded: Recorded, on pageID: UUID) {
    intent?.phase = .recorded
    guard case .ready(var page) = presentation else { return }
    // A late result settles the intent, but only the original page can use
    // its row data. A newer page retains the catalogue response it loaded.
    if page.id == pageID {
      switch recorded {
      case .package(let request):
        page.rows = page.rows.map { row in
          guard row.itemId == request.itemId else { return row }
          return ManagedCatalogueItemV2(
            itemId: row.itemId, displayName: row.displayName, offerId: row.offerId,
            revisionId: row.revisionId, targetVersion: row.targetVersion, approval: row.approval,
            requestAvailable: false, request: request,
            description: row.description, category: row.category, iconPng: row.iconPng
          )
        }
      case .storeApp(let request):
        page.storeRows = page.storeRows.map { row in
          guard row.itemId == request.itemId else { return row }
          return ManagedCatalogueStoreItemV3(
            itemId: row.itemId, displayName: row.displayName, offerId: row.offerId, appStoreId: row.appStoreId,
            requestAvailable: false, request: request,
            description: row.description, category: row.category, iconPng: row.iconPng
          )
        }
      }
    }
    present(page)
  }

  private func handleRequestFailure(_ error: Error, on pageID: UUID) -> String {
    let message: String
    switch error as? BrewMDMDaemonCatalogueClientError {
    // A conflict is an answer, not an unknown result: the offer changed, or something
    // else already delivers the item. Sending the same key again cannot succeed.
    case .denied, .unavailable(.httpStatus(409)), .unavailable(.httpStatus(429)):
      message = Self.refusedMessage
      intent = nil
      if case .ready(var page) = presentation, page.id == pageID {
        page.action = .refused
        presentation = .ready(page)
        return message
      }
    case .connectionUnavailable, .unavailable(.transportFailure), .unavailable(.httpStatus(503)):
      message = Self.retryMessage
      intent?.phase = .retry
    default:
      message = Self.unverifiedMessage
      intent?.phase = .retry
      if case .ready(let page) = presentation, page.id == pageID {
        presentation = .failed(message)
        return message
      }
    }
    if case .ready(let page) = presentation { present(page) }
    return message
  }

  private func present(_ page: Page) {
    var page = page
    page.action = .idle
    if let intent {
      switch intent.phase {
      case .submitting:
        page.action = .submitting
      case .retry:
        if let offer = self.offer(for: intent.target, in: page), offer.requestAvailable {
          page.action = .retry(Selection(
            pageID: page.id, key: intent.key, target: intent.target, title: offer.title,
            isUpdate: isUpdate(intent.target, in: page)))
        }
      case .recorded:
        if offer(for: intent.target, in: page) != nil { page.action = .recorded }
      }
    }
    presentation = .ready(page)
  }

  private func offer(for target: Target, in page: Page) -> Offer? {
    switch target {
    case .package:
      page.rows.first { Target($0)?.matches(target) == true }
        .map { Offer(title: $0.displayName, requestAvailable: $0.requestAvailable) }
    case .storeApp:
      page.storeRows.first { Target($0)?.matches(target) == true }
        .map { Offer(title: $0.displayName, requestAvailable: $0.requestAvailable) }
    }
  }
}

/// What a catalogue row says about the app on this Mac. The server decides the state and
/// whether a request is possible; nothing here compares versions. A nil install is a page
/// from a server older than v4, which reads as it did before.
enum BrewMDMCatalogueRowText {
  static func installLabel(_ install: BrewMDMManagedInstall?) -> String? {
    guard let install else { return nil }
    let installed = install.version.map { "Installed \($0)" } ?? "Installed"
    return switch install.state {
    case .notInstalled: "Not installed"
    case .upToDate: "\(installed) · Up to date"
    case .updateAvailable: "\(installed) · Update available"
    case .installed: installed
    case .unknown: "Installed version: Unknown"
    }
  }

  /// The row's button, or nil when there is nothing to request.
  static func buttonTitle(_ install: BrewMDMManagedInstall?, requestAvailable: Bool) -> String? {
    guard requestAvailable else { return nil }
    return switch install?.state {
    case .updateAvailable: "Update"
    case .upToDate, .installed: nil
    case .notInstalled, .unknown, nil: "Request"
    }
  }

  /// A current or installed app needs no explanation for having no button.
  static func showsNotAvailable(_ install: BrewMDMManagedInstall?, requestAvailable: Bool) -> Bool {
    !requestAvailable && install?.state != .upToDate && install?.state != .installed
  }

  static func confirmation(_ selection: BrewMDMManagedCatalogueModel.Selection) -> String {
    switch selection.target {
    case .package(let package):
      let request = selection.isUpdate
        ? "Request an update of \(selection.title) to version \(package.targetVersion)."
        : "Request \(selection.title), version \(package.targetVersion)."
      return "\(request) The app sends a request only; it does not install the package."
    case .storeApp:
      let request = selection.isUpdate ? "Request an update of \(selection.title)" : "Request \(selection.title)"
      return "\(request) from the App Store, using your organisation's licence. This app sends a request only; it does not install anything."
    }
  }
}

/// What the companion says about a licensed App Store request. The server reports a state
/// and, for a held or ended request, a short code or a sentence from the device.
enum BrewMDMStoreRequestText {
  /// Beside an install state, a finished request is about the request, not the app: it must
  /// not read "Installed" under "Not installed".
  static func state(_ state: ManagedCatalogueStoreStateV3, besideInstallState: Bool = false) -> String {
    switch state {
    case .awaitingLicence: "Requested, waiting for a licence"
    case .onHold: "On hold"
    case .queued: "Requested, waiting to install"
    case .awaitingConfirmation: "Requested, waiting for this Mac to confirm the install"
    case .confirmed: besideInstallState ? "Last request: completed" : "Installed"
    case .failed: besideInstallState ? "Last request: failed" : "Not installed"
    }
  }

  static func reason(_ reason: String) -> String {
    switch reason {
    case "patcher-title-held", "app-declared-elsewhere":
      "Your organisation already manages this app on this Mac in another way."
    case "delivery-unavailable": "This Mac cannot receive App Store apps from your organisation at the moment."
    case "device-not-eligible", "target-unsupported", "asset-platform-unsupported": "This Mac cannot use this app."
    case "licence-failed", "licence-rejected", "Error.LicenseNotFound": "No licence could be assigned to this Mac."
    case "offer-withdrawn": "Your organisation no longer offers this app to this Mac."
    case "re-enrolled": "This Mac was enrolled again after the request."
    case "superseded": "A later request replaced this one."
    case "delivery-lost": "The install ended without an answer from this Mac."
    case "install-failed", "Error.InstallFailed": "This Mac could not install the app."
    case "Error.DownloadFailed": "This Mac could not download the app."
    case "Error.AppStoreDisabled": "The App Store is turned off on this Mac."
    case "Error.UnmanagedAppAlreadyInstalled": "A copy your organisation does not manage is already installed."
    case "Error.UserRejected": "The install was declined on this Mac."
    // A sentence is shown as sent. A code this companion does not know is named, not hidden.
    default: reason.contains(" ") ? reason : "Reported reason: \(reason)"
    }
  }
}
