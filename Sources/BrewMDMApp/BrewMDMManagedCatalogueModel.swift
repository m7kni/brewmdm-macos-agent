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
    var rows: [ManagedCatalogueItemV1]
    let next: String?
    var action: Action = .idle
  }

  enum Action {
    case idle
    case submitting(Selection)
    case retry(Selection)
    case recorded
    case refused

    var acceptsNewSelection: Bool {
      switch self {
      case .idle, .recorded: true
      default: false
      }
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
  private var exchange = UUID()

  init(client: any BrewMDMManagedCatalogueRequesting) {
    self.client = client
  }

  func clear() {
    exchange = UUID()
    search = nil
    presentation = .idle
  }

  func browse(_ text: String) async {
    await load(search: text, cursor: nil, after: nil)
  }

  func nextPage() async {
    guard case .ready(let page) = presentation, let cursor = page.next, let last = page.rows.last else { return }
    await load(search: search, cursor: cursor, after: last.itemId)
  }

  private func load(search: String?, cursor: String?, after lastItemID: String?) async {
    let ticket = UUID()
    exchange = ticket
    presentation = .loading
    guard let query = try? BrewMDMManagedCatalogueQuery(search: search, cursor: cursor) else {
      presentation = .failed("The search is too long. Shorten it and try again.")
      return
    }
    self.search = query.search
    do {
      let reply = try await client.managedCatalogue(query)
      guard exchange == ticket else { return }
      guard !Task.isCancelled else { clear(); return }
      guard lastItemID.map({ last in reply.items.first.map { $0.itemId > last } ?? true }) ?? true else {
        presentation = .failed("This catalogue page is no longer current. Start a new search.")
        return
      }
      presentation = .ready(Page(rows: reply.items, next: reply.nextCursor))
    } catch {
      guard exchange == ticket else { return }
      guard !Task.isCancelled else { clear(); return }
      presentation = .failed("The signed package catalogue could not be loaded. Start a new search.")
    }
  }

  func selection(for row: ManagedCatalogueItemV1) -> Selection? {
    guard case .ready(let page) = presentation, page.action.acceptsNewSelection,
      row.requestAvailable, page.rows.contains(row),
      let package = try? BrewMDMManagedCatalogueSelection(row)
    else { return nil }
    return Selection(pageID: page.id, key: UUID(), package: package, title: row.displayName)
  }

  func request(_ selection: Selection) async {
    guard case .ready(var page) = presentation, page.id == selection.pageID,
      page.rows.contains(where: { $0.requestAvailable && (try? BrewMDMManagedCatalogueSelection($0)) == selection.package }),
      canSubmit(selection, action: page.action)
    else { return }
    page.action = .submitting(selection)
    presentation = .ready(page)
    let ticket = exchange
    do {
      let request = try await client.requestManagedPackage(selection.package, key: selection.key)
      guard exchange == ticket else { return }
      guard !Task.isCancelled else { clear(); return }
      guard selection.package.matches(request) else {
        presentation = .failed("The request result did not match your selection. Refresh the catalogue.")
        return
      }
      page.rows = page.rows.map { row in
        guard row.itemId == request.itemId else { return row }
        return ManagedCatalogueItemV1(
          itemId: row.itemId, displayName: row.displayName, offerId: row.offerId,
          revisionId: row.revisionId, targetVersion: row.targetVersion, approval: row.approval,
          requestAvailable: false, request: request
        )
      }
      page.action = .recorded
      presentation = .ready(page)
    } catch {
      guard exchange == ticket else { return }
      guard !Task.isCancelled else { clear(); return }
      handleRequestFailure(error, selection: selection, page: page)
    }
  }

  private func canSubmit(_ selection: Selection, action: Action) -> Bool {
    switch action {
    case .idle, .recorded: true
    case .retry(let pending): pending == selection
    default: false
    }
  }

  private func handleRequestFailure(_ error: Error, selection: Selection, page: Page) {
    var page = page
    switch error as? BrewMDMDaemonCatalogueClientError {
    case .connectionUnavailable, .unavailable(.transportFailure), .unavailable(.httpStatus(503)):
      page.action = .retry(selection)
    case .denied, .unavailable(.httpStatus(429)):
      page.action = .refused
    default:
      presentation = .failed("The request could not be verified. Refresh the catalogue to see its current state.")
      return
    }
    presentation = .ready(page)
  }
}
