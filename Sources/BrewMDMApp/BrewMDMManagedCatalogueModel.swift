import BrewMDMProtocol
import BrewMDMXPC
import Foundation
import SwiftUI

@MainActor
final class BrewMDMManagedCatalogueModel: ObservableObject {
  struct Selection: Equatable {
    let pageID: UUID
    let key: UUID
    let package: BrewMDMManagedCatalogueSelection
    let title: String
  }

  struct Page {
    let id = UUID()
    var rows: [ManagedCatalogueItemV2]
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

    let package: BrewMDMManagedCatalogueSelection
    let key: UUID
    var phase: Phase = .submitting

    func matches(_ other: BrewMDMManagedCatalogueSelection) -> Bool {
      package == other && package.targetVersion.utf8.elementsEqual(other.targetVersion.utf8)
    }
  }

  enum Presentation {
    case idle
    case loading
    case ready(Page)
    case failed(String)
  }

  @Published private(set) var presentation = Presentation.idle
  private let client: any BrewMDMManagedCatalogueRequesting
  private var search: String?
  private var category: String?
  private var exchange = UUID()
  // Memory only, for the companion's fixed client, not for an individual pane.
  private var intent: Intent?

  init(client: any BrewMDMManagedCatalogueRequesting) {
    self.client = client
  }

  // Leaving the pane or editing search invalidates reads and confirmations, not the send.
  func invalidatePage() {
    exchange = UUID()
    search = nil
    category = nil
    presentation = .idle
  }

  func browseOnAppearance() async {
    await load(search: nil, category: nil, cursor: nil, after: nil, clearsRecordedIntent: false)
  }

  /// Searches, optionally within one category. A nil category browses every category.
  func browse(_ text: String, category: String? = nil) async {
    await load(search: text, category: category, cursor: nil, after: nil)
  }

  func nextPage() async {
    guard case .ready(let page) = presentation, let cursor = page.next, let last = page.rows.last else { return }
    await load(search: search, category: category, cursor: cursor, after: last.itemId)
  }

  private func load(
    search: String?, category: String?, cursor: String?, after lastItemID: String?, clearsRecordedIntent: Bool = true
  ) async {
    guard !Task.isCancelled else { return }
    let ticket = UUID()
    exchange = ticket
    // Only a deliberate read begun after success can offer a fresh request.
    // Re-entering the pane is not a fresh request or an explicit refresh.
    if clearsRecordedIntent, intent?.phase == .recorded { intent = nil }
    presentation = .loading
    guard let query = try? BrewMDMManagedCatalogueQuery(search: search, category: category, cursor: cursor) else {
      presentation = .failed("The search is too long or the category is not valid. Change it and try again.")
      return
    }
    self.search = query.search
    self.category = query.category
    do {
      let reply = try await client.managedCatalogue(query)
      guard exchange == ticket else { return }
      guard !Task.isCancelled else { invalidatePage(); return }
      guard lastItemID.map({ last in reply.items.first.map { $0.itemId > last } ?? true }) ?? true else {
        presentation = .failed("This catalogue page is no longer current. Start a new search.")
        return
      }
      present(Page(rows: reply.items, next: reply.nextCursor, category: query.category))
    } catch {
      guard exchange == ticket else { return }
      guard !Task.isCancelled else { invalidatePage(); return }
      presentation = .failed("The signed package catalogue could not be loaded. Start a new search.")
    }
  }

  func canSelect(_ row: ManagedCatalogueItemV2) -> Bool {
    selectionPackage(for: row) != nil
  }

  func selection(for row: ManagedCatalogueItemV2) -> Selection? {
    guard case .ready(let page) = presentation, let package = selectionPackage(for: row) else { return nil }
    return Selection(pageID: page.id, key: UUID(), package: package, title: row.displayName)
  }

  private func selectionPackage(for row: ManagedCatalogueItemV2) -> BrewMDMManagedCatalogueSelection? {
    guard case .ready(let page) = presentation, page.rows.contains(row), intent?.phase != .submitting,
      row.requestAvailable, let package = try? BrewMDMManagedCatalogueSelection(row), intent?.matches(package) != true
    else { return nil }
    if case .refused = page.action { return nil }
    return package
  }

  func request(_ selection: Selection) async {
    let sending = Intent(package: selection.package, key: selection.key)
    guard !Task.isCancelled, case .ready(let page) = presentation, page.id == selection.pageID,
      let row = matchingRow(for: sending, in: page), row.requestAvailable
    else { return }
    if intent?.matches(selection.package) == true {
      guard intent?.phase == .retry, intent?.key == selection.key else { return }
    } else {
      guard canSelect(row) else { return }
    }
    // Only a confirmed distinct selection replaces an unresolved intent.
    intent = sending
    present(page)
    do {
      let request = try await client.requestManagedPackage(sending.package, key: sending.key)
      guard intent?.key == sending.key else { return }
      if sending.package.matches(request) {
        record(request, on: selection.pageID)
      } else {
        handleRequestFailure(BrewMDMDaemonCatalogueClientError.invalidReply, on: selection.pageID)
      }
    } catch {
      guard intent?.key == sending.key else { return }
      handleRequestFailure(error, on: selection.pageID)
    }
  }

  private func record(_ request: ManagedCatalogueRequestSummaryV1, on pageID: UUID) {
    intent?.phase = .recorded
    guard case .ready(var page) = presentation else { return }
    // A late result settles the intent, but only the original page can use
    // its row data. A newer page retains the catalogue response it loaded.
    if page.id == pageID {
      page.rows = page.rows.map { row in
        guard row.itemId == request.itemId else { return row }
        return ManagedCatalogueItemV2(
          itemId: row.itemId, displayName: row.displayName, offerId: row.offerId,
          revisionId: row.revisionId, targetVersion: row.targetVersion, approval: row.approval,
          requestAvailable: false, request: request,
          description: row.description, category: row.category, iconPng: row.iconPng
        )
      }
    }
    present(page)
  }

  private func handleRequestFailure(_ error: Error, on pageID: UUID) {
    switch error as? BrewMDMDaemonCatalogueClientError {
    case .denied, .unavailable(.httpStatus(429)):
      intent = nil
      if case .ready(var page) = presentation, page.id == pageID {
        page.action = .refused
        presentation = .ready(page)
        return
      }
    case .connectionUnavailable, .unavailable(.transportFailure), .unavailable(.httpStatus(503)):
      intent?.phase = .retry
    default:
      intent?.phase = .retry
      if case .ready(let page) = presentation, page.id == pageID {
        presentation = .failed("The request could not be verified. Refresh the catalogue to see its current state.")
        return
      }
    }
    if case .ready(let page) = presentation { present(page) }
  }

  private func present(_ page: Page) {
    var page = page
    page.action = .idle
    if let intent {
      switch intent.phase {
      case .submitting:
        page.action = .submitting
      case .retry:
        if let row = matchingRow(for: intent, in: page), row.requestAvailable {
          page.action = .retry(Selection(pageID: page.id, key: intent.key, package: intent.package, title: row.displayName))
        }
      case .recorded:
        if matchingRow(for: intent, in: page) != nil { page.action = .recorded }
      }
    }
    presentation = .ready(page)
  }

  private func matchingRow(for intent: Intent, in page: Page) -> ManagedCatalogueItemV2? {
    page.rows.first { row in
      guard let package = try? BrewMDMManagedCatalogueSelection(row) else { return false }
      return intent.matches(package)
    }
  }
}
