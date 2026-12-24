import BrewMDMProtocol
import BrewMDMXPC
import Testing

@testable import BrewMDMApp

@MainActor
struct BrewMDMAppRelaunchDraftTests {
  @Test("A newer companion waits after a request fails to send")
  func defersRelaunchAfterFailedRequest() async {
    let model = BrewMDMStatusViewModel(client: BrewMDMUnavailableStatusClient())
    let policy = BrewMDMAppRelaunchPolicy(runningVersion: "1.2.3-wave.9.abcdef0", expectedVersion: nil)

    await model.requestCatalogueItem(kind: .formula, identity: "homebrew/core/jq", justification: "Needed to read JSON.")

    #expect(model.catalogueActionMessage?.outcome == .failure)
    #expect(model.requestDraft.identity == "homebrew/core/jq")
    #expect(model.requestDraft.justification == "Needed to read JSON.")
    #expect(!policy.shouldRelaunch(
      installedVersion: "1.2.3-wave.10.abcdef0", isRunning: true, isIdle: !model.hasUserWorkInFlight, isTrusted: true
    ))
  }

  @Test("Either unsent field and both catalogue searches can hold a ready update")
  func protectsUnsentTextUntilCleared() {
    let model = BrewMDMStatusViewModel(client: BrewMDMUnavailableStatusClient())
    model.requestDraft.identity = "homebrew/core/jq"
    #expect(model.hasUserWorkInFlight)
    #expect(!model.isRelaunchWaitingForText)

    model.setReplacementReady(true)
    #expect(model.isRelaunchWaitingForText)
    model.requestDraft.identity = ""
    model.requestDraft.justification = "Needed to read JSON."
    #expect(model.hasUserWorkInFlight)

    model.requestDraft.justification = ""
    model.homebrewCatalogueSearch = "JSON"
    #expect(model.hasUserWorkInFlight)
    model.homebrewCatalogueSearch = ""
    model.managedCatalogueSearch = "Editor"
    #expect(model.hasUserWorkInFlight)

    model.requestDraft.identity = "jq"
    model.homebrewCatalogueSearch = "JSON"
    model.discardDraftAndSearches()
    #expect(!model.hasUserWorkInFlight)
    #expect(!model.isRelaunchWaitingForText)
  }

  @Test("Acceptance clears the submitted draft and preserves edits received while sending", arguments: [false, true])
  func clearsOnlySubmittedText(editsWhileSending: Bool) async {
    let catalogue = AcceptingDraftCatalogue()
    let model = BrewMDMStatusViewModel(client: BrewMDMUnavailableStatusClient(), catalogueClient: catalogue)
    if editsWhileSending {
      catalogue.onSend = { [weak model] in model?.requestDraft.justification = "A later edit." }
    }

    await model.requestCatalogueItem(kind: .formula, identity: "homebrew/core/jq", justification: "Needed to read JSON.")

    #expect(model.catalogueActionMessage?.outcome == .success)
    #expect(model.requestDraft.justification == (editsWhileSending ? "A later edit." : ""))
    #expect(model.hasUserWorkInFlight == editsWhileSending)
  }
}

@MainActor
private final class AcceptingDraftCatalogue: BrewMDMDaemonCatalogueRequesting {
  var onSend: (() -> Void)?

  func catalogue() async throws -> BrewMDMDaemonCatalogueSnapshot {
    throw BrewMDMDaemonCatalogueClientError.denied
  }

  func requestCatalogueItem(
    packageKind: CataloguePackageKindV1, packageIdentity: String, justification: String
  ) async throws -> CatalogueRequestV1 {
    onSend?()
    return CatalogueRequestV1(
      requestId: "10000000-0000-4000-8000-000000000001",
      kind: packageKind,
      identity: packageIdentity,
      creator: .deviceSelfService(
        deviceId: "20000000-0000-4000-8000-000000000002",
        localUser: CatalogueLocalMacOSUserV1(uid: 501, auditSessionId: 10)
      ),
      justification: justification,
      state: .pending,
      createdAt: 1_700_000_000,
      stateChangedAt: 1_700_000_000,
      stateChangedByUserId: nil,
      rejectionReason: nil,
      proposedPolicyRevisionId: nil
    )
  }
}
