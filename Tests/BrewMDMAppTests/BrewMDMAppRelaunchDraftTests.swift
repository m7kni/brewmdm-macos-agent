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
    #expect(!policy.shouldRelaunch(
      installedVersion: "1.2.3-wave.10.abcdef0", isRunning: true, isIdle: !model.hasUserWorkInFlight, isTrusted: true
    ))
  }
}
