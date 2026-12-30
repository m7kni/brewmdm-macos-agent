import BrewMDMXPC
import Testing

@testable import BrewMDMApp

@MainActor
struct BrewMDMCommandLineToolsTests {
  @Test("each requested tools check announces the observed state or the inspection failure")
  func toolsResultAnnouncements() async throws {
    let installed = try #require(BrewMDMCommandLineToolsStatus(state: .installed, version: "99.1"))
    let absent = try #require(BrewMDMCommandLineToolsStatus(state: .notInstalled, version: nil))
    let incomplete = try #require(BrewMDMCommandLineToolsStatus(state: .incomplete, version: nil))
    let unknown = try #require(BrewMDMCommandLineToolsStatus(state: .undetermined, version: nil))
    let outcomes: [(BrewMDMCommandLineToolsStatus?, String)] = [
      (installed, "Command Line Tools status: Installed."),
      (absent, "Command Line Tools status: Not installed."),
      (incomplete, "Command Line Tools status: Incomplete."),
      (unknown, "The daemon could not inspect the tools. Check again before asking your administrator to investigate."),
      (nil, "The daemon did not report Command Line Tools status. Check again."),
      (installed, "Command Line Tools status: Installed."),
      (installed, "Command Line Tools status: Installed."),
    ]
    var replies = outcomes.map(\.0)[...]
    var announcements: [String] = []
    let model = BrewMDMCommandLineToolsModel(
      read: { replies.popFirst() ?? nil },
      postResultAnnouncement: { announcements.append($0) }
    )
    #expect(announcements.isEmpty)

    for (index, (observation, _)) in outcomes.enumerated() {
      await model.check()
      #expect(model.presentation == .finished(observation))
      #expect(announcements == outcomes.prefix(index + 1).map(\.1))
    }
    #expect(replies.isEmpty)
  }
}
