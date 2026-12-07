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

  @Test("refresh while sending blocks a duplicate and a late result cannot replace the refreshed row")
  func refreshWhileSending() async throws {
    let client = ManagedCatalogueModelClient(holdFirstSubmission: true)
    let model = BrewMDMManagedCatalogueModel(client: client)
    await model.browse("")
    let original = try #require(model.selection(for: ManagedCatalogueModelClient.initial))
    let sending = Task { await model.request(original) }
    await client.waitForSubmission()
    await model.browse("newer")
    let refreshed = try #require(readyPage(model)?.rows.first)
    let duplicate = model.selection(for: refreshed)
    #expect(duplicate == nil)
    if let duplicate { await model.request(duplicate) }
    client.finishSubmission()
    await sending.value

    #expect(client.submissions == [original.key])
    #expect(readyPage(model)?.rows == [refreshed])
    #expect(model.selection(for: refreshed) == nil)

    // A deliberate search after the outcome is known gets a fresh server read.
    await model.browse("newer")
    let fresh = try #require(model.selection(for: refreshed))
    #expect(fresh.key != original.key)
  }

  @Test("an indeterminate result after refresh retries only the exact selection with its original key",
    arguments: [BrewMDMDaemonCatalogueClientError.unavailable(.transportFailure), .invalidReply])
  func retriesAfterRefresh(_ error: BrewMDMDaemonCatalogueClientError) async throws {
    let client = ManagedCatalogueModelClient(holdFirstSubmission: true)
    let model = BrewMDMManagedCatalogueModel(client: client)
    await model.browse("")
    let original = try #require(model.selection(for: ManagedCatalogueModelClient.initial))
    let sending = Task { await model.request(original) }
    await client.waitForSubmission()
    await model.browse("newer")
    client.finishSubmission(error: error)
    await sending.value

    let page = try #require(readyPage(model))
    let refreshed = try #require(page.rows.first)
    #expect(refreshed.displayName == "Newer package")
    guard case .retry(let retry) = page.action else {
      Issue.record("Expected a replay of the unresolved submission on the refreshed page")
      return
    }
    await model.request(original)
    #expect(client.submissions == [original.key])
    await model.request(retry)
    #expect(client.submissions == [original.key, original.key])
    #expect(client.selections == [original.package, original.package])
    #expect(readyPage(model)?.rows.first?.request?.state == .awaitingApproval)
    #expect(readyPage(model)?.rows.first?.displayName == "Newer package")
  }

  @Test("a confirmed different revision starts a new intent and ends the old retry")
  func differentRevisionStartsNewIntent() async throws {
    let client = ManagedCatalogueModelClient()
    let model = BrewMDMManagedCatalogueModel(client: client)
    await model.browse("")
    let original = try #require(model.selection(for: ManagedCatalogueModelClient.initial))
    await model.request(original)
    await model.browse("different revision")
    let revised = try #require(readyPage(model)?.rows.first)
    let distinct = try #require(model.selection(for: revised))
    await model.request(distinct)
    #expect(client.submissions == [original.key, distinct.key])
    #expect(distinct.key != original.key)
    #expect(client.selections.map(\.revisionID) == [original.package.revisionID, revised.revisionId])

    await model.browse("")
    let reselected = try #require(model.selection(for: ManagedCatalogueModelClient.initial))
    #expect(reselected.key != original.key)
  }

  @Test("clearing the view session drops its key and ignores its late result")
  func viewSessionDoesNotShareIntent() async throws {
    let client = ManagedCatalogueModelClient(holdFirstSubmission: true)
    let model = BrewMDMManagedCatalogueModel(client: client)
    await model.browse("")
    let original = try #require(model.selection(for: ManagedCatalogueModelClient.initial))
    let sending = Task { await model.request(original) }
    await client.waitForSubmission()
    model.clear()
    await model.browse("newer")
    client.finishSubmission(error: .connectionUnavailable)
    await sending.value

    let refreshed = try #require(readyPage(model)?.rows.first)
    let newSession = try #require(model.selection(for: refreshed))
    await model.request(original)
    await model.request(newSession)
    #expect(client.submissions == [original.key, newSession.key])
    #expect(newSession.key != original.key)
    #expect(client.selections == [original.package, original.package])
  }

  private func readyPage(_ model: BrewMDMManagedCatalogueModel) -> BrewMDMManagedCatalogueModel.Page? {
    guard case .ready(let page) = model.presentation else { return nil }
    return page
  }
}

@MainActor
private final class ManagedCatalogueModelClient: BrewMDMManagedCatalogueRequesting {
  static let initial = item(name: "Initial package")
  private var older: CheckedContinuation<ManagedCatalogueQueryResponseV1, Never>?
  private var started: CheckedContinuation<Void, Never>?
  private let holdFirstSubmission: Bool
  private var pendingSubmission: CheckedContinuation<Void, Error>?
  private var submissionStarted: CheckedContinuation<Void, Never>?
  private(set) var submissions: [UUID] = []
  private(set) var selections: [BrewMDMManagedCatalogueSelection] = []

  init(holdFirstSubmission: Bool = false) {
    self.holdFirstSubmission = holdFirstSubmission
  }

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
    case "different revision":
      let revised = Self.item(name: "Revised package", revision: "55555555-5555-4555-8555-555555555555")
      return .init(schemaVersion: 1, items: [revised], nextCursor: nil)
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

  func waitForSubmission() async {
    guard pendingSubmission == nil else { return }
    await withCheckedContinuation { submissionStarted = $0 }
  }

  func finishSubmission(error: BrewMDMDaemonCatalogueClientError? = nil) {
    if let error {
      pendingSubmission?.resume(throwing: error)
    } else {
      pendingSubmission?.resume()
    }
    pendingSubmission = nil
  }

  func requestManagedPackage(
    _ selection: BrewMDMManagedCatalogueSelection, key: UUID
  ) async throws -> ManagedCatalogueRequestSummaryV1 {
    submissions.append(key)
    selections.append(selection)
    if submissions.count == 1 {
      guard holdFirstSubmission else { throw BrewMDMDaemonCatalogueClientError.unavailable(.transportFailure) }
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
        pendingSubmission = continuation
        submissionStarted?.resume()
        submissionStarted = nil
      }
    }
    return .init(
      id: "44444444-4444-4444-8444-444444444444", source: .signedPackage,
      itemId: selection.itemID, offerId: selection.offerID, revisionId: selection.revisionID,
      targetVersion: selection.targetVersion, requestedAt: "2026-01-01T12:30:00Z",
      state: .awaitingApproval, stateAt: "2026-01-01T12:30:00Z", reason: nil
    )
  }

  private static func item(
    name: String, revision: String = "33333333-3333-4333-8333-333333333333"
  ) -> ManagedCatalogueItemV1 {
    .init(
      itemId: "11111111-1111-4111-8111-111111111111", displayName: name,
      offerId: "22222222-2222-4222-8222-222222222222", revisionId: revision,
      targetVersion: "2.1", approval: .required, requestAvailable: true, request: nil
    )
  }
}
