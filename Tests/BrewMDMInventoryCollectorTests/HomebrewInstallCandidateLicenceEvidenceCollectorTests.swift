import BrewMDMInventoryCollector
import BrewMDMProtocol
import Foundation
import Testing

@Test("candidate licence evidence reuses read-only metadata and direct-dependency boundaries")
func candidateLicenceEvidenceUsesReadOnlyBoundaries() async throws {
  let runner = CandidateEvidenceRunner()
  let collector = HomebrewInstallCandidateLicenceEvidenceCollector(
    metadataRunner: runner,
    dependencyRunner: runner,
    now: { Date(timeIntervalSince1970: 1_786_499_323) },
    observationID: { UUID(uuidString: "50000000-0000-4000-8000-000000000001")! }
  )
  let candidate = HomebrewPackageReferenceV1(
    kind: .formula, identity: "homebrew/core/app"
  )
  let dependency = HomebrewPackageReferenceV1(
    kind: .formula, identity: "homebrew/core/dependency"
  )

  let evidence = try await collector.collect(
    candidate: candidate,
    closure: [candidate, dependency]
  )

  #expect(evidence.closureComplete)
  #expect(evidence.packages.map(\.closureDepth) == [0, 1])
  #expect(evidence.packages.map(\.licenceExpression) == [
    "Apache-2.0 OR GPL-3.0-only", "GPL-3.0-only",
  ])
  #expect(await runner.metadataRequests == [[
    "homebrew/core/app", "homebrew/core/dependency",
  ]])
  #expect(await runner.dependencyRequests == [
    "homebrew/core/app", "homebrew/core/dependency",
  ])
}

@Test("candidate evidence marks a supplied closure incomplete when direct metadata has another dependency")
func candidateLicenceEvidenceDetectsDependencyOutsideClosure() async throws {
  let runner = OutsideClosureCandidateEvidenceRunner()
  let collector = HomebrewInstallCandidateLicenceEvidenceCollector(
    metadataRunner: runner,
    dependencyRunner: runner,
    now: { Date(timeIntervalSince1970: 1_786_499_323) },
    observationID: { UUID(uuidString: "50000000-0000-4000-8000-000000000001")! }
  )
  let candidate = HomebrewPackageReferenceV1(
    kind: .formula, identity: "homebrew/core/app"
  )

  let evidence = try await collector.collect(candidate: candidate, closure: [candidate])

  #expect(!evidence.closureComplete)
  #expect(evidence.packages.map(\.package.identity) == [candidate.identity])
}

private actor CandidateEvidenceRunner: HomebrewCommandRunning,
  HomebrewDependencyCommandRunning
{
  private(set) var metadataRequests: [[String]] = []
  private(set) var dependencyRequests: [String] = []

  func run(_ command: HomebrewCommand) async throws -> HomebrewCommandOutput {
    guard case .formulaMetadata(let identities) = command else {
      throw CandidateEvidenceFixtureError.invalidCommand
    }
    metadataRequests.append(identities)
    let body = #"{"formulae":[{"name":"app","tap":"homebrew/core","full_name":"homebrew/core/app","desc":null,"homepage":null,"versions":{"stable":"1"},"installed":[],"linked_keg":null,"keg_only":false,"pinned":false,"outdated":false,"license":"Apache-2.0 OR GPL-3.0-only"},{"name":"dependency","tap":"homebrew/core","full_name":"homebrew/core/dependency","desc":null,"homepage":null,"versions":{"stable":"1"},"installed":[],"linked_keg":null,"keg_only":false,"pinned":false,"outdated":false,"license":"GPL-3.0-only"}],"casks":[]}"#
    return HomebrewCommandOutput(stdout: Data(body.utf8))
  }

  func dependencies(
    for formula: String,
    observation: HomebrewDependencyObservation
  ) async throws -> HomebrewCommandOutput {
    guard observation == .declared else {
      throw CandidateEvidenceFixtureError.invalidCommand
    }
    dependencyRequests.append(formula)
    return HomebrewCommandOutput(
      stdout: Data((formula.hasSuffix("/app") ? "homebrew/core/dependency\n" : "").utf8)
    )
  }
}

private actor OutsideClosureCandidateEvidenceRunner: HomebrewCommandRunning,
  HomebrewDependencyCommandRunning
{
  func run(_ command: HomebrewCommand) async throws -> HomebrewCommandOutput {
    guard case .formulaMetadata(let identities) = command,
          identities == ["homebrew/core/app"]
    else { throw CandidateEvidenceFixtureError.invalidCommand }
    let body = #"{"formulae":[{"name":"app","tap":"homebrew/core","full_name":"homebrew/core/app","desc":null,"homepage":null,"versions":{"stable":"1"},"installed":[],"linked_keg":null,"keg_only":false,"pinned":false,"outdated":false,"license":"MIT"}],"casks":[]}"#
    return HomebrewCommandOutput(stdout: Data(body.utf8))
  }

  func dependencies(
    for formula: String,
    observation: HomebrewDependencyObservation
  ) async throws -> HomebrewCommandOutput {
    guard formula == "homebrew/core/app", observation == .declared else {
      throw CandidateEvidenceFixtureError.invalidCommand
    }
    return HomebrewCommandOutput(stdout: Data("homebrew/core/unplanned\n".utf8))
  }
}

private enum CandidateEvidenceFixtureError: Error { case invalidCommand }
