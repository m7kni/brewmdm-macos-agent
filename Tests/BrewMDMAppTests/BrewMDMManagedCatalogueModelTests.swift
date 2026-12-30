import BrewMDMProtocol
import BrewMDMXPC
import Foundation
import Testing

@testable import BrewMDMApp

@MainActor
struct BrewMDMManagedCatalogueModelTests {
  @Test("posts only the result of each managed catalogue send, even when its pane has gone",
    arguments: [false, true])
  func managedCatalogueResultAnnouncements(storeApp: Bool) async throws {
    let client = ManagedCatalogueModelClient(holdFirstSubmission: true)
    var announcements: [String] = []
    let owner = BrewMDMStatusViewModel(client: client, postResultAnnouncement: { announcements.append($0) })
    let model = try mountPane(owner)
    await model.browse(storeApp ? "store" : "")
    let selection = try #require(storeApp
      ? model.selection(for: ManagedCatalogueModelClient.storeApp)
      : model.selection(for: ManagedCatalogueModelClient.initial))
    let sending = Task { await model.request(selection) }
    await client.waitForSubmission()
    #expect(announcements.isEmpty)
    unmountPane(model)
    client.finishSubmission(error: .connectionUnavailable)
    await sending.value
    let failure = "The request result is unknown. Retry the same request or refresh the catalogue."
    #expect(announcements == [failure], "User-triggered catalogue result did not post exactly once")

    await model.browse(storeApp ? "store" : "")
    guard case .retry(let retry)? = readyPage(model)?.action else {
      Issue.record("Expected the same request to be available to retry")
      return
    }
    await model.request(retry)
    unmountPane(model)
    await appear(model)
    let success = "Request recorded. Refresh the catalogue to check its status."
    #expect(announcements == [failure, success])
  }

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
    #expect(client.selections == [selection.target, selection.target])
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
    #expect(client.selections == [original.target, original.target])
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
    let revisedTarget = try #require(BrewMDMManagedCatalogueModel.Target(revised))
    #expect(client.selections == [original.target, revisedTarget])

    await model.browse("")
    let reselected = try #require(model.selection(for: ManagedCatalogueModelClient.initial))
    #expect(reselected.key != original.key)
  }

  @Test("leaving and returning to Signed packages while a send is held keeps the original retry key")
  func retriesAfterPaneReentry() async throws {
    let client = ManagedCatalogueModelClient(holdFirstSubmission: true)
    let owner = BrewMDMStatusViewModel(client: client)
    let departing = try mountPane(owner)
    await departing.browse("")
    let original = try #require(departing.selection(for: ManagedCatalogueModelClient.initial))
    let sending = Task { await departing.request(original) }
    await client.waitForSubmission()
    defer { client.finishSubmission(error: .connectionUnavailable) }
    let reading = Task { await departing.browse("older") }
    await client.waitForOlderLookup()

    unmountPane(departing)
    client.releaseOlderLookup()
    await reading.value
    guard case .idle = departing.presentation else {
      client.finishSubmission(error: .connectionUnavailable)
      await sending.value
      Issue.record("The departed pane retained its rows or accepted its late read")
      return
    }
    let returning = try mountPane(owner)
    await appear(returning)
    let row = try #require(readyPage(returning)?.rows.first)
    if case .submitting? = readyPage(returning)?.action {
      // The held submission, not the fresh browse, controls request availability.
    } else {
      Issue.record("Returning to Signed packages lost the held submission")
    }
    #expect(returning.selection(for: row) == nil)
    await returning.request(original)
    #expect(client.submissions == [original.key])

    client.finishSubmission(error: .connectionUnavailable)
    await sending.value
    guard case .retry(let retry)? = readyPage(returning)?.action else {
      Issue.record("Returning to Signed packages lost the original retry key")
      return
    }
    #expect(retry.key == original.key)
    #expect(readyPage(returning)?.rows == [row])
    #expect(row == ManagedCatalogueModelClient.initial)
    await returning.request(retry)
    #expect(client.submissions == [original.key, original.key])
    #expect(client.selections == [original.target, original.target])
    #expect(readyPage(returning)?.rows.first?.request?.state == .awaitingApproval)
  }

  @Test("a response recorded while away is not a fresh confirmation on automatic re-entry")
  func recordedWhileAway() async throws {
    let client = ManagedCatalogueModelClient(holdFirstSubmission: true)
    let owner = BrewMDMStatusViewModel(client: client)
    let departing = try mountPane(owner)
    await appear(departing)
    let original = try #require(departing.selection(for: ManagedCatalogueModelClient.initial))
    let sending = Task { await departing.request(original) }
    await client.waitForSubmission()
    unmountPane(departing)
    client.finishSubmission()
    await sending.value

    let returning = try mountPane(owner)
    await appear(returning)
    let row = try #require(readyPage(returning)?.rows.first)
    #expect(row == ManagedCatalogueModelClient.initial)
    if case .recorded? = readyPage(returning)?.action {
      // Show the outcome, without substituting the departed pane's rows.
    } else {
      Issue.record("Automatic re-entry lost the recorded outcome")
    }
    #expect(returning.selection(for: row) == nil)
    #expect(client.submissions == [original.key])

    await returning.browse("")
    let fresh = try #require(returning.selection(for: row))
    #expect(fresh.key != original.key)
  }

  @Test("a replacement status owner and daemon client cannot alias the old key or receive its late result",
    arguments: [nil, BrewMDMDaemonCatalogueClientError.connectionUnavailable])
  func replacementClientDoesNotShareIntent(_ error: BrewMDMDaemonCatalogueClientError?) async throws {
    let oldClient = ManagedCatalogueModelClient(holdFirstSubmission: true)
    let oldOwner = BrewMDMStatusViewModel(client: oldClient)
    let departing = try mountPane(oldOwner)
    await departing.browse("")
    let original = try #require(departing.selection(for: ManagedCatalogueModelClient.initial))
    let sending = Task { await departing.request(original) }
    await oldClient.waitForSubmission()
    defer { oldClient.finishSubmission() }
    unmountPane(departing)

    let newClient = ManagedCatalogueModelClient()
    let newOwner = BrewMDMStatusViewModel(client: newClient)
    let replacement = try mountPane(newOwner)
    await replacement.browse("newer")
    oldClient.finishSubmission(error: error)
    await sending.value

    let row = try #require(readyPage(replacement)?.rows.first)
    #expect(row.displayName == "Newer package")
    #expect(row.request == nil)
    let fresh = try #require(replacement.selection(for: row))
    #expect(fresh.key != original.key)
    #expect(fresh.target == original.target)
    await replacement.request(original)
    #expect(newClient.submissions.isEmpty)
    await replacement.request(fresh)
    #expect(newClient.submissions == [fresh.key])
    #expect(newClient.selections == [original.target])
    #expect(oldClient.submissions == [original.key])
  }

  @Test("a category filter is sent with each page and a recorded request keeps the row's presentation")
  func categoryFilterAndPresentation() async throws {
    let client = ManagedCatalogueModelClient()
    let model = BrewMDMManagedCatalogueModel(client: client)
    await model.browse("", category: "Productivity")
    let page = try #require(readyPage(model))
    #expect(page.category == "Productivity")
    #expect(page.rows == [ManagedCatalogueModelClient.presented])
    await model.nextPage()
    #expect(client.queries.map(\.category) == ["Productivity", "Productivity"])
    #expect(client.queries.map(\.cursor) == [nil, ManagedCatalogueModelClient.cursor])
    #expect(readyPage(model)?.category == "Productivity")

    await model.browse("", category: "Productivity")
    let selection = try #require(model.selection(for: ManagedCatalogueModelClient.presented))
    await model.request(selection)
    guard case .retry(let retry)? = readyPage(model)?.action else {
      Issue.record("Expected an uncertain result to offer the same request again")
      return
    }
    await model.request(retry)
    let recorded = try #require(readyPage(model)?.rows.first)
    #expect(recorded.request?.state == .awaitingApproval)
    #expect(recorded.description == ManagedCatalogueModelClient.presented.description)
    #expect(recorded.category == "Productivity")
    #expect(recorded.iconPng == ManagedCatalogueModelClient.presented.iconPng)

    await model.browse("")
    #expect(client.queries.last?.category == nil)
    #expect(readyPage(model)?.category == nil)
  }

  @Test("a store app request keeps its key through an unknown result, then shows the reported state")
  func storeAppRetriesAndRecords() async throws {
    let client = ManagedCatalogueModelClient()
    let model = BrewMDMManagedCatalogueModel(client: client)
    await model.browse("store")
    let page = try #require(readyPage(model))
    #expect(page.rows == [ManagedCatalogueModelClient.initial])
    #expect(page.storeRows == [ManagedCatalogueModelClient.storeApp])
    let selection = try #require(model.selection(for: ManagedCatalogueModelClient.storeApp))
    await model.request(selection)
    guard case .retry(let retry)? = readyPage(model)?.action else {
      Issue.record("Expected an uncertain result to offer the same request again")
      return
    }
    await model.request(retry)
    #expect(client.submissions == [selection.key, selection.key])
    #expect(client.selections == [selection.target, selection.target])
    let recorded = try #require(readyPage(model))
    #expect(recorded.storeRows.first?.request?.state == .awaitingLicence)
    #expect(recorded.storeRows.first?.requestAvailable == false)
    #expect(recorded.rows == [ManagedCatalogueModelClient.initial])
  }

  @Test("a conflict is a refusal: the page must be refreshed and the old key is not sent again")
  func storeAppConflictIsRefused() async throws {
    let client = ManagedCatalogueModelClient(holdFirstSubmission: true)
    let model = BrewMDMManagedCatalogueModel(client: client)
    await model.browse("store")
    let selection = try #require(model.selection(for: ManagedCatalogueModelClient.storeApp))
    let sending = Task { await model.request(selection) }
    await client.waitForSubmission()
    client.finishSubmission(error: .unavailable(.httpStatus(409)))
    await sending.value
    guard case .refused? = readyPage(model)?.action else {
      Issue.record("Expected a conflict to be shown as a refusal")
      return
    }
    #expect(model.selection(for: ManagedCatalogueModelClient.storeApp) == nil)
    await model.browse("store")
    let fresh = try #require(model.selection(for: ManagedCatalogueModelClient.storeApp))
    #expect(fresh.key != selection.key)
  }

  @Test("a conflict refuses a signed package request too")
  func packageConflictIsRefused() async throws {
    let client = ManagedCatalogueModelClient(holdFirstSubmission: true)
    let model = BrewMDMManagedCatalogueModel(client: client)
    await model.browse("")
    let selection = try #require(model.selection(for: ManagedCatalogueModelClient.initial))
    let sending = Task { await model.request(selection) }
    await client.waitForSubmission()
    client.finishSubmission(error: .unavailable(.httpStatus(409)))
    await sending.value
    guard case .refused? = readyPage(model)?.action else {
      Issue.record("Expected a conflict to be shown as a refusal")
      return
    }
    #expect(model.selection(for: ManagedCatalogueModelClient.initial) == nil)
  }

  @Test("the next page keeps the version that issued its cursor and must follow both lists")
  func nextPageKeepsVersion() async throws {
    let client = ManagedCatalogueModelClient()
    let model = BrewMDMManagedCatalogueModel(client: client)
    await model.browse("", category: "Productivity")
    await model.nextPage()
    #expect(client.queries.map(\.version) == [.installState, .packages])

    await model.browse("store")
    await model.nextPage()
    #expect(client.queries.last?.version == .storeApps)
    // The client repeats an item that the first page's store list already showed.
    guard case .failed = model.presentation else {
      Issue.record("Expected a page that does not follow the last item to be refused")
      return
    }
  }

  @Test("each request state and reason reads as words, and an unknown code is still named")
  func storeRequestText() {
    #expect(BrewMDMStoreRequestText.state(.confirmed) == "Installed")
    #expect(BrewMDMStoreRequestText.state(.onHold) == "On hold")
    #expect(BrewMDMStoreRequestText.state(.failed) == "Not installed")
    #expect(!BrewMDMStoreRequestText.reason("patcher-title-held").contains("patcher-title-held"))
    #expect(BrewMDMStoreRequestText.reason("The device gave a sentence.") == "The device gave a sentence.")
    #expect(BrewMDMStoreRequestText.reason("new-code") == "Reported reason: new-code")
  }

  struct InstallRow: Sendable {
    let install: BrewMDMManagedInstall
    let requestAvailable: Bool
    let label: String
    let button: String?

    init(
      _ state: ManagedCatalogueInstallStateV4, _ version: String?, _ requestAvailable: Bool,
      _ label: String, _ button: String?
    ) {
      install = .init(state: state, version: version)
      self.requestAvailable = requestAvailable
      self.label = label
      self.button = button
    }
  }

  @Test("each install state reads as its label and offers Request, Update or no button", arguments: [
    InstallRow(.notInstalled, nil, true, "Not installed", "Request"),
    InstallRow(.upToDate, "2.1", false, "Installed 2.1 · Up to date", nil),
    InstallRow(.upToDate, nil, false, "Installed · Up to date", nil),
    InstallRow(.updateAvailable, "2.0", true, "Installed 2.0 · Update available", "Update"),
    InstallRow(.updateAvailable, nil, false, "Installed · Update available", nil),
    InstallRow(.installed, "2.0", false, "Installed 2.0", nil),
    InstallRow(.installed, nil, false, "Installed", nil),
    InstallRow(.unknown, nil, true, "Installed version: Unknown", "Request"),
  ])
  func installStateRow(_ row: InstallRow) {
    #expect(BrewMDMCatalogueRowText.installLabel(row.install) == row.label)
    #expect(BrewMDMCatalogueRowText.buttonTitle(row.install, requestAvailable: row.requestAvailable) == row.button)
  }

  @Test("a page from an older server has no label and keeps the Request button")
  func olderPageRow() {
    #expect(BrewMDMCatalogueRowText.installLabel(nil) == nil)
    #expect(BrewMDMCatalogueRowText.buttonTitle(nil, requestAvailable: true) == "Request")
    #expect(BrewMDMCatalogueRowText.buttonTitle(nil, requestAvailable: false) == nil)
    #expect(BrewMDMCatalogueRowText.showsNotAvailable(nil, requestAvailable: false))
  }

  @Test("an older copy is confirmed as an update, and recording the request keeps the row's install state")
  func updateRequestKeepsInstallState() async throws {
    let client = ManagedCatalogueModelClient(holdFirstSubmission: true)
    let model = BrewMDMManagedCatalogueModel(client: client)
    await model.browse("outdated")
    let selection = try #require(model.selection(for: ManagedCatalogueModelClient.initial))
    #expect(selection.isUpdate)
    #expect(BrewMDMCatalogueRowText.confirmation(selection).hasPrefix("Request an update of Initial package to version 2.1."))
    let sending = Task { await model.request(selection) }
    await client.waitForSubmission()
    client.finishSubmission()
    await sending.value
    let page = try #require(readyPage(model))
    #expect(page.rows.first?.requestAvailable == false)
    #expect(page.installs[ManagedCatalogueModelClient.initial.itemId] == .init(state: .updateAvailable, version: "2.0"))
  }

  @Test("a finished store request does not speak for the app beside an install state")
  func finishedStoreRequestBesideInstallState() {
    #expect(BrewMDMStoreRequestText.state(.confirmed, besideInstallState: true) == "Last request: completed")
    #expect(BrewMDMStoreRequestText.state(.failed, besideInstallState: true) == "Last request: failed")
  }

  @Test("refresh after a recorded request reads the updated state and clears the recorded prompt")
  func refreshAfterRequestUpdatesState() async throws {
    let client = ManagedCatalogueModelClient(holdFirstSubmission: true)
    let model = BrewMDMManagedCatalogueModel(client: client)
    await model.browse("")
    model.beginConfirmation(for: ManagedCatalogueModelClient.initial)
    let selection = try #require(model.pendingConfirmation)
    let sending = Task { await model.request(selection) }
    await client.waitForSubmission()
    client.finishSubmission()
    await sending.value

    #expect(model.pendingConfirmation == nil)
    guard case .recorded? = readyPage(model)?.action else {
      Issue.record("Expected a recorded prompt before refreshing")
      return
    }
    #expect(readyPage(model)?.rows.first?.request?.state == .awaitingApproval)

    let confirmed = ManagedCatalogueRequestSummaryV1(
      id: "44444444-4444-4444-8444-444444444444", source: .signedPackage,
      itemId: selection.target.packageItemID, offerId: selection.target.packageOfferID,
      revisionId: selection.target.packageRevisionID, targetVersion: "2.1",
      requestedAt: "2026-01-01T12:30:00Z", state: .confirmed,
      stateAt: "2026-01-01T12:35:00Z", reason: nil
    )
    let updatedRow = ManagedCatalogueModelClient.item(
      name: "Initial package", requestAvailable: false, request: confirmed
    )
    client.pageOverride = { _ in
      .init(version: .packages, items: [updatedRow], nextCursor: nil)
    }

    await model.refresh()
    let refreshedPage = try #require(readyPage(model))
    guard case .idle = refreshedPage.action else {
      Issue.record("Expected refreshing after a recorded request to clear the recorded prompt")
      return
    }
    #expect(refreshedPage.rows.first?.request?.state == .confirmed)
    #expect(refreshedPage.rows.first?.requestAvailable == false)
    #expect(client.submissions == [selection.key])

    let reopenedRow = ManagedCatalogueModelClient.item(
      name: "Initial package", requestAvailable: true, request: nil
    )
    client.pageOverride = { _ in
      .init(version: .packages, items: [reopenedRow], nextCursor: nil)
    }
    await model.refresh()
    let fresh = try #require(model.selection(for: reopenedRow))
    #expect(fresh.key != selection.key)
  }

  @Test("editing search text leaves visible results in place and cancels any pending confirmation")
  func searchEditKeepsResultsAndCancelsConfirmation() async throws {
    let client = ManagedCatalogueModelClient()
    let model = BrewMDMManagedCatalogueModel(client: client)
    await model.browse("store")
    let before = try #require(readyPage(model))

    model.beginConfirmation(for: before.rows[0])
    #expect(model.pendingConfirmation != nil)
    model.searchTextDidChange()
    #expect(model.pendingConfirmation == nil)

    let afterPackageEdit = try #require(readyPage(model))
    #expect(afterPackageEdit.id == before.id)
    #expect(afterPackageEdit.rows == before.rows)
    #expect(afterPackageEdit.storeRows == before.storeRows)
    #expect(afterPackageEdit.category == before.category)
    #expect(afterPackageEdit.next == before.next)

    model.beginConfirmation(for: before.storeRows[0])
    #expect(model.pendingConfirmation != nil)
    model.searchTextDidChange()
    #expect(model.pendingConfirmation == nil)
    #expect(readyPage(model)?.id == before.id)
    #expect(client.submissions.isEmpty)
  }

  @Test("refresh keeps the current search, category and page position")
  func refreshKeepsSearchCategoryAndPagePosition() async throws {
    let client = ManagedCatalogueModelClient()
    let firstItem = ManagedCatalogueModelClient.item(
      itemId: "11111111-1111-4111-8111-111111111111", name: "Page one package", category: "Productivity"
    )
    let secondItem = ManagedCatalogueModelClient.item(
      itemId: "22222222-2222-4222-8222-222222222222", name: "Page two package", category: "Productivity"
    )
    let queuedSummary = ManagedCatalogueRequestSummaryV1(
      id: "44444444-4444-4444-8444-444444444444", source: .signedPackage,
      itemId: secondItem.itemId, offerId: secondItem.offerId,
      revisionId: secondItem.revisionId, targetVersion: secondItem.targetVersion,
      requestedAt: "2026-01-01T12:30:00Z", state: .queued,
      stateAt: "2026-01-01T12:32:00Z", reason: nil
    )
    let queuedItem = ManagedCatalogueModelClient.item(
      itemId: secondItem.itemId, name: "Page two package", category: "Productivity",
      requestAvailable: false, request: queuedSummary
    )

    client.pageOverride = { query in
      query.cursor == nil
        ? .init(version: .packages, items: [firstItem], nextCursor: ManagedCatalogueModelClient.cursor)
        : .init(version: .packages, items: [secondItem], nextCursor: nil)
    }

    let model = BrewMDMManagedCatalogueModel(client: client)
    await model.browse("editor", category: "Productivity")
    #expect(readyPage(model)?.rows.map(\.itemId) == [firstItem.itemId])

    await model.nextPage()
    #expect(readyPage(model)?.rows.map(\.itemId) == [secondItem.itemId])
    #expect(readyPage(model)?.category == "Productivity")

    model.searchTextDidChange()
    client.pageOverride = { query in
      query.cursor == nil
        ? .init(version: .packages, items: [firstItem], nextCursor: ManagedCatalogueModelClient.cursor)
        : .init(version: .packages, items: [queuedItem], nextCursor: nil)
    }
    await model.refresh()

    let refreshQuery = try #require(client.queries.last)
    #expect(client.queries.count == 3)
    #expect(refreshQuery.search == "editor")
    #expect(refreshQuery.category == "Productivity")
    #expect(refreshQuery.cursor == ManagedCatalogueModelClient.cursor)
    #expect(refreshQuery.version == .packages)
    #expect(readyPage(model)?.rows.map(\.itemId) == [secondItem.itemId])
    #expect(readyPage(model)?.rows.first?.request?.state == .queued)
    #expect(readyPage(model)?.category == "Productivity")

    client.pageOverride = { _ in
      throw BrewMDMDaemonCatalogueClientError.connectionUnavailable
    }
    await model.refresh()
    guard case .failed = model.presentation else {
      Issue.record("Expected transient refresh failure to show failed presentation")
      return
    }
    client.pageOverride = { query in
      query.cursor == nil
        ? .init(version: .packages, items: [firstItem], nextCursor: ManagedCatalogueModelClient.cursor)
        : .init(version: .packages, items: [queuedItem], nextCursor: nil)
    }
    await model.refresh()

    let retryQuery = try #require(client.queries.last)
    #expect(retryQuery.search == "editor")
    #expect(retryQuery.category == "Productivity")
    #expect(retryQuery.cursor == ManagedCatalogueModelClient.cursor)
    #expect(retryQuery.version == .packages)
    #expect(readyPage(model)?.rows.map(\.itemId) == [secondItem.itemId])
  }

  private func mountPane(_ owner: BrewMDMStatusViewModel) throws -> BrewMDMManagedCatalogueModel {
    try #require(owner.managedCatalogueModel)
  }

  private func unmountPane(_ model: BrewMDMManagedCatalogueModel) {
    model.invalidatePage()
  }

  private func appear(_ model: BrewMDMManagedCatalogueModel) async {
    await model.browseOnAppearance()
  }

  private func readyPage(_ model: BrewMDMManagedCatalogueModel) -> BrewMDMManagedCatalogueModel.Page? {
    guard case .ready(let page) = model.presentation else { return nil }
    return page
  }
}

@MainActor
private final class ManagedCatalogueModelClient:
  BrewMDMManagedCatalogueRequesting, BrewMDMDaemonStatusRequesting
{
  static let initial = item(name: "Initial package")
  static let presented = item(
    name: "Presented package", description: "A synthetic package.\nSecond line.", category: "Productivity",
    iconPng: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgYGBgAAAABQABpfZFQAAAAABJRU5ErkJggg=="
  )
  static let storeApp = ManagedCatalogueStoreItemV3(
    itemId: "88888888-8888-4888-8888-888888888888", displayName: "Synthetic Store App",
    offerId: "99999999-9999-4999-8999-999999999999", appStoreId: "1234567890", requestAvailable: true, request: nil,
    description: nil, category: nil, iconPng: nil
  )
  static let cursor = "012345678901234567890123456789012345678901234567890123456789abcdeQ"
  private var older: CheckedContinuation<BrewMDMManagedCataloguePage, Never>?
  private var started: CheckedContinuation<Void, Never>?
  private let holdFirstSubmission: Bool
  private var pendingSubmission: CheckedContinuation<Void, Error>?
  private var submissionStarted: CheckedContinuation<Void, Never>?
  var pageOverride: (@MainActor (BrewMDMManagedCatalogueQuery) throws -> BrewMDMManagedCataloguePage?)?
  private(set) var submissions: [UUID] = []
  private(set) var selections: [BrewMDMManagedCatalogueModel.Target] = []
  private(set) var queries: [BrewMDMManagedCatalogueQuery] = []

  init(holdFirstSubmission: Bool = false) {
    self.holdFirstSubmission = holdFirstSubmission
  }

  func status() async throws -> BrewMDMDaemonStatusSnapshot {
    throw BrewMDMDaemonStatusClientError.connectionUnavailable
  }

  func managedCatalogue(_ query: BrewMDMManagedCatalogueQuery) async throws -> BrewMDMManagedCataloguePage {
    queries.append(query)
    if let page = try pageOverride?(query) {
      return page
    }
    if query.category == "Productivity" {
      return query.cursor == nil
        ? .init(version: .packages, items: [Self.presented], nextCursor: Self.cursor)
        : .init(version: .packages, items: [], nextCursor: nil)
    }
    switch query.search {
    case "outdated":
      return .init(
        version: .installState, items: [Self.initial],
        installs: [Self.initial.itemId: .init(state: .updateAvailable, version: "2.0")], nextCursor: nil)
    case "older":
      return await withCheckedContinuation { continuation in
        older = continuation
        started?.resume()
        started = nil
      }
    case "newer":
      return .init(version: .packages, items: [Self.item(name: "Newer package")], nextCursor: nil)
    case "store":
      guard query.cursor == nil else { return .init(version: .storeApps, items: [], storeItems: [Self.storeApp], nextCursor: nil) }
      return .init(version: .storeApps, items: [Self.initial], storeItems: [Self.storeApp], nextCursor: Self.cursor)
    case "different revision":
      let revised = Self.item(name: "Revised package", revision: "55555555-5555-4555-8555-555555555555")
      return .init(version: .packages, items: [revised], nextCursor: nil)
    default:
      return .init(version: .packages, items: [Self.initial], nextCursor: nil)
    }
  }

  func waitForOlderLookup() async {
    guard older == nil else { return }
    await withCheckedContinuation { started = $0 }
  }

  func releaseOlderLookup() {
    older?.resume(returning: .init(version: .packages, items: [Self.item(name: "Older package")], nextCursor: nil))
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
    try await submit(.package(selection), key: key)
    return .init(
      id: "44444444-4444-4444-8444-444444444444", source: .signedPackage,
      itemId: selection.itemID, offerId: selection.offerID, revisionId: selection.revisionID,
      targetVersion: selection.targetVersion, requestedAt: "2026-01-01T12:30:00Z",
      state: .awaitingApproval, stateAt: "2026-01-01T12:30:00Z", reason: nil
    )
  }

  func requestManagedStoreApp(
    _ selection: BrewMDMManagedCatalogueStoreSelection, key: UUID
  ) async throws -> ManagedCatalogueStoreRequestSummaryV3 {
    try await submit(.storeApp(selection), key: key)
    return .init(
      id: "44444444-4444-4444-8444-444444444444", source: .licensedStore,
      itemId: selection.itemID, offerId: selection.offerID, appStoreId: selection.appStoreID,
      requestedAt: "2026-01-01T12:30:00Z", state: .awaitingLicence, stateAt: "2026-01-01T12:30:00Z", reason: nil
    )
  }

  private func submit(_ target: BrewMDMManagedCatalogueModel.Target, key: UUID) async throws {
    submissions.append(key)
    selections.append(target)
    if submissions.count == 1 {
      guard holdFirstSubmission else { throw BrewMDMDaemonCatalogueClientError.unavailable(.transportFailure) }
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
        pendingSubmission = continuation
        submissionStarted?.resume()
        submissionStarted = nil
      }
    }
  }

  static func item(
    itemId: String = "11111111-1111-4111-8111-111111111111",
    name: String, revision: String = "33333333-3333-4333-8333-333333333333",
    description: String? = nil, category: String? = nil, iconPng: String? = nil,
    requestAvailable: Bool = true, request: ManagedCatalogueRequestSummaryV1? = nil
  ) -> ManagedCatalogueItemV2 {
    .init(
      itemId: itemId, displayName: name,
      offerId: "22222222-2222-4222-8222-222222222222", revisionId: revision,
      targetVersion: "2.1", approval: .required, requestAvailable: requestAvailable, request: request,
      description: description, category: category, iconPng: iconPng
    )
  }
}

private extension BrewMDMManagedCatalogueModel.Target {
  var packageItemID: String {
    guard case .package(let selection) = self else { return "" }
    return selection.itemID
  }

  var packageOfferID: String {
    guard case .package(let selection) = self else { return "" }
    return selection.offerID
  }

  var packageRevisionID: String {
    guard case .package(let selection) = self else { return "" }
    return selection.revisionID
  }
}
