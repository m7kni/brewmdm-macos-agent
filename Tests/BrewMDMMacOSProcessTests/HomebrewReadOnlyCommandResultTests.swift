import BrewMDMProtocol
import Foundation
import Testing

@testable import BrewMDMMacOSProcess

@Suite("read-only command result")
struct HomebrewReadOnlyCommandResultTests {
  @Test("result encodes the real exit status and truncation state")
  func resultEncodesExitStatusAndTruncation() throws {
    let offer = try commandOffer(subcommand: "doctor", mutating: false, target: nil)
    let capture = HomebrewOperationOutputCapture(
      summary: OperationOutputSummaryV1(
        stdoutCategories: ["unrecognised"],
        stderrCategories: [],
        termination: "exited-nonzero"
      ),
      truncated: true,
      succeeded: false
    )
    let result = try HomebrewReadOnlyCommandResultBuilder.make(
      offer: offer,
      journalDigest: commandDigest(0x40),
      execution: HomebrewReadOnlyCommandExecution(capture: capture, exitStatus: 2),
      completedAt: 9
    )

    let decoded = try decodeCommandResultV1(JSONEncoder().encode(result))
    #expect(decoded.exitStatus == 2)
    #expect(decoded.outputManifest.disposition == "truncated")
    #expect(decoded.outputManifest.truncated)
  }

  @Test("execution without a process exit cannot fabricate a command result")
  func missingExitStatusIsRefused() throws {
    let offer = try commandOffer(subcommand: "doctor", mutating: false, target: nil)
    let capture = HomebrewOperationOutputCapture(
      summary: OperationOutputSummaryV1(
        stdoutCategories: [], stderrCategories: [], termination: "timed-out"
      ),
      truncated: false,
      succeeded: false
    )

    #expect(throws: HomebrewReadOnlyCommandResultError.missingExitStatus) {
      _ = try HomebrewReadOnlyCommandResultBuilder.make(
        offer: offer,
        journalDigest: commandDigest(0x40),
        execution: HomebrewReadOnlyCommandExecution(capture: capture, exitStatus: nil),
        completedAt: 9
      )
    }
  }
}
