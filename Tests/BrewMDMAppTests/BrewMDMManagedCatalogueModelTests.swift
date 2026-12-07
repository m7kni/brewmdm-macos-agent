import BrewMDMProtocol
import BrewMDMXPC
import Foundation
import Testing

@testable import BrewMDMApp

@MainActor
struct BrewMDMManagedCatalogueModelTests {
  @Test("a late search response and the previous page selection cannot replace the current search")
  func staleSearchAndSelection() async throws {
    let client = ManagedCatalogueModelClient()
    let model = BrewMDMManagedCatalogueModel(client: client)
    await model.browse("")
    let oldSelection = try #require(model.selection(for: ManagedCatalogueModelClient.initial))
    let oldLookup = Task { await model.browse("older") }
    await client.waitForOlderLookup()
    await model.browse("newer")
    client.releaseOlderLookup()
    await oldLookup.value
    await model.request(oldSelection)
    #expect(client.submissions.isEmpty)
    guard case .ready(let page) = model.presentation else {
      Issue.record("Expected the current search to retain its page")
      return
    }
    #expect(page.rows.map(\.displayName) == ["Newer package"])
  }

  @Test("uncertain submission retries the same offer, revision and key and renders only the reported request")
  func retriesExactSelection() async throws {
    let client = ManagedCatalogueModelClient()
    let model = BrewMDMManagedCatalogueModel(client: client)
    await model.browse("")
    let selection = try #require(model.selection(for: ManagedCatalogueModelClient.initial))
    await model.request(selection)
    guard case .ready(let pendingPage) = model.presentation, case .retry(let retry) = pendingPage.action else {
      Issue.record("Expected an uncertain result to offer the same request again")
      return
    }
    await model.request(retry)
    guard case .ready(let result) = model.presentation else {
      Issue.record("Expected the submitted package to remain on its page")
      return
    }
    #expect(client.submissions == [selection.key, selection.key])
    #expect(client.selections == [selection.package, selection.package])
    #expect(result.rows.first?.request?.state == .awaitingApproval)
    #expect(result.rows.first?.requestAvailable == false)
    await model.request(selection)
    #expect(client.submissions == [selection.key, selection.key])
  }
}

@MainActor
private final class ManagedCatalogueModelClient: BrewMDMManagedCatalogueRequesting {
  static let initial = item(name: "Initial package")
  private var older: CheckedContinuation<ManagedCatalogueQueryResponseV1, Never>?
  private var started: CheckedContinuation<Void, Never>?
  private(set) var submissions: [UUID] = []
  private(set) var selections: [BrewMDMManagedCatalogueSelection] = []

  func managedCatalogue(_ query: BrewMDMManagedCatalogueQuery) async throws -> ManagedCatalogueQueryResponseV1 {
    switch query.search {
    case "older":
      return await withCheckedContinuation { continuation in
        older = continuation
        started?.resume()
        started = nil
      }
    case "newer":
      return .init(schemaVersion: 1, items: [Self.item(name: "Newer package")], nextCursor: nil)
    default:
      return .init(schemaVersion: 1, items: [Self.initial], nextCursor: nil)
    }
  }

  func waitForOlderLookup() async {
    guard older == nil else { return }
    await withCheckedContinuation { started = $0 }
  }

  func releaseOlderLookup() {
    older?.resume(returning: .init(schemaVersion: 1, items: [Self.item(name: "Older package")], nextCursor: nil))
    older = nil
  }

  func requestManagedPackage(
    _ selection: BrewMDMManagedCatalogueSelection, key: UUID
  ) async throws -> ManagedCatalogueRequestSummaryV1 {
    submissions.append(key)
    selections.append(selection)
    if submissions.count == 1 { throw BrewMDMDaemonCatalogueClientError.unavailable(.transportFailure) }
    let row = Self.initial
    return .init(
      id: "44444444-4444-4444-8444-444444444444", source: .signedPackage,
      itemId: row.itemId, offerId: row.offerId, revisionId: row.revisionId, targetVersion: row.targetVersion,
      requestedAt: "2026-01-01T12:30:00Z", state: .awaitingApproval, stateAt: "2026-01-01T12:30:00Z", reason: nil
    )
  }

  private static func item(name: String) -> ManagedCatalogueItemV1 {
    .init(
      itemId: "11111111-1111-4111-8111-111111111111", displayName: name,
      offerId: "22222222-2222-4222-8222-222222222222", revisionId: "33333333-3333-4333-8333-333333333333",
      targetVersion: "2.1", approval: .required, requestAvailable: true, request: nil
    )
  }
}
