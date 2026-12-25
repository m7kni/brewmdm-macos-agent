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
  // One command for the whole closure, not one for each formula.
  #expect(await runner.dependencyRequests == [
    "homebrew/core/app homebrew/core/dependency",
  ])
}

@Test("candidate evidence reads core dependencies that Homebrew prints without their tap")
func candidateLicenceEvidenceReadsShortCoreNames() async throws {
  let runner = ShortNameCandidateEvidenceRunner(groupedFails: false, brokenFails: false)

  let evidence = try await collectShortNameEvidence(runner)

  #expect(evidence.closureComplete)
  #expect(evidence.packages.map(\.closureDepth) == [0, 1, 1])
}

@Test("a failed closure command falls back to each formula, so one bad formula only makes the closure incomplete")
func candidateLicenceEvidenceKeepsPartialClosure() async throws {
  let runner = ShortNameCandidateEvidenceRunner(groupedFails: true, brokenFails: true)

  let evidence = try await collectShortNameEvidence(runner)

  #expect(!evidence.closureComplete)
  #expect(evidence.packages.map(\.package.identity) == [
    "homebrew/core/app", "homebrew/core/broken", "homebrew/core/dependency",
  ])
  #expect(evidence.packages.map(\.closureDepth) == [0, 1, 1])
}

private func collectShortNameEvidence(
  _ runner: ShortNameCandidateEvidenceRunner
) async throws -> InstallCandidateLicenceEvidenceV1 {
  let closure = ["app", "broken", "dependency"].map {
    HomebrewPackageReferenceV1(kind: .formula, identity: "homebrew/core/\($0)")
  }
  return try await HomebrewInstallCandidateLicenceEvidenceCollector(
    metadataRunner: runner,
    dependencyRunner: runner,
    now: { Date(timeIntervalSince1970: 1_786_499_323) },
    observationID: { UUID(uuidString: "50000000-0000-4000-8000-000000000001")! }
  ).collect(candidate: closure[0], closure: closure)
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

@Test("candidate evidence preserves explicit null licence expressions across protocol roundtrip")
func candidateLicenceEvidencePreservesNullLicenceExpression() async throws {
  let runner = NullLicenceCandidateEvidenceRunner(failMetadata: false)
  let observationID = try #require(UUID(uuidString: "50000000-0000-4000-8000-000000000001"))
  let collector = HomebrewInstallCandidateLicenceEvidenceCollector(
    metadataRunner: runner,
    dependencyRunner: runner,
    now: { Date(timeIntervalSince1970: 1_786_499_323) },
    observationID: { observationID }
  )
  let candidate = HomebrewPackageReferenceV1(
    kind: .formula, identity: "homebrew/core/app"
  )
  let dependency = HomebrewPackageReferenceV1(
    kind: .formula, identity: "homebrew/core/dependency"
  )
  let unlicensed = HomebrewPackageReferenceV1(
    kind: .formula, identity: "homebrew/core/unlicensed"
  )

  let evidence = try await collector.collect(
    candidate: candidate,
    closure: [candidate, dependency, unlicensed]
  )

  #expect(evidence.closureComplete)
  #expect(evidence.packages.map(\.package.identity) == [
    "homebrew/core/app", "homebrew/core/dependency", "homebrew/core/unlicensed",
  ])
  #expect(evidence.packages.map(\.closureDepth) == [0, 1, 1])
  #expect(evidence.packages.map(\.licenceExpression) == [nil, "MIT", nil])
}

@Test("candidate evidence keeps null licence expressions when formula metadata fails")
func candidateLicenceEvidencePreservesNullOnMetadataFailure() async throws {
  let runner = NullLicenceCandidateEvidenceRunner(failMetadata: true)
  let observationID = try #require(UUID(uuidString: "50000000-0000-4000-8000-000000000001"))
  let collector = HomebrewInstallCandidateLicenceEvidenceCollector(
    metadataRunner: runner,
    dependencyRunner: runner,
    now: { Date(timeIntervalSince1970: 1_786_499_323) },
    observationID: { observationID }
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

  #expect(!evidence.closureComplete)
  #expect(evidence.packages.map(\.package.identity) == [
    "homebrew/core/app", "homebrew/core/dependency",
  ])
  #expect(evidence.packages.map(\.closureDepth) == [0, 1])
  #expect(evidence.packages.map(\.licenceExpression) == [nil, nil])
}

@Test("candidate evidence encoding emits explicit null licenceExpression and roundtrips through v1 decode")
func candidateLicenceEvidenceEncodeRoundtripsNullAndPresent() throws {
  let candidate = InstallCandidatePackageReferenceV1(
    kind: .formula, identity: "homebrew/core/app"
  )
  let dependency = InstallCandidatePackageReferenceV1(
    kind: .formula, identity: "homebrew/core/dependency"
  )
  let evidence = InstallCandidateLicenceEvidenceV1(
    observationId: "50000000-0000-4000-8000-000000000001",
    collectedAt: "2026-08-12T01:02:03.000Z",
    candidate: candidate,
    closureComplete: true,
    packages: [
      InstallCandidatePackageLicenceEvidenceV1(
        package: candidate,
        direct: true,
        closureDepth: 0,
        licenceExpression: "MIT"
      ),
      InstallCandidatePackageLicenceEvidenceV1(
        package: dependency,
        direct: false,
        closureDepth: 1,
        licenceExpression: nil
      ),
    ]
  )

  let bytes = try HomebrewInstallCandidateLicenceEvidenceCollector.encode(evidence)
  let json = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
  let packages = try #require(json["packages"] as? [[String: Any]])
  #expect(packages.count == 2)
  #expect(packages[0]["licenceExpression"] as? String == "MIT")
  #expect(packages[1].keys.contains("licenceExpression"))
  #expect(packages[1]["licenceExpression"] is NSNull)
  #expect(try LicenceEvidenceProtocolV1.decode(bytes) == evidence)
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

  func dependencies(
    forEach formulae: [String],
    observation: HomebrewDependencyObservation
  ) async throws -> HomebrewCommandOutput {
    guard observation == .declared else {
      throw CandidateEvidenceFixtureError.invalidCommand
    }
    dependencyRequests.append(formulae.joined(separator: " "))
    return HomebrewCommandOutput(stdout: Data("app: dependency\ndependency: \n".utf8))
  }
}

/// Prints names as Homebrew does: a core formula has no tap.
private struct ShortNameCandidateEvidenceRunner: HomebrewCommandRunning,
  HomebrewDependencyCommandRunning
{
  let groupedFails: Bool
  let brokenFails: Bool

  func run(_ command: HomebrewCommand) async throws -> HomebrewCommandOutput {
    guard case .formulaMetadata(let identities) = command else {
      throw CandidateEvidenceFixtureError.invalidCommand
    }
    let formulae = identities.map { identity in
      let name = identity.dropFirst("homebrew/core/".count)
      return #"""
        {"name":"\#(name)","tap":"homebrew/core","full_name":"\#(identity)","desc":null,"homepage":null,\#
        "versions":{"stable":"1"},"installed":[],"linked_keg":null,"keg_only":false,"pinned":false,\#
        "outdated":false,"license":"MIT"}
        """#
    }
    return HomebrewCommandOutput(
      stdout: Data(#"{"formulae":[\#(formulae.joined(separator: ","))],"casks":[]}"#.utf8)
    )
  }

  func dependencies(
    for formula: String,
    observation: HomebrewDependencyObservation
  ) async throws -> HomebrewCommandOutput {
    if brokenFails, formula == "homebrew/core/broken" {
      throw CandidateEvidenceFixtureError.invalidCommand
    }
    return HomebrewCommandOutput(
      stdout: Data((formula == "homebrew/core/app" ? "broken\ndependency\n" : "").utf8)
    )
  }

  func dependencies(
    forEach formulae: [String],
    observation: HomebrewDependencyObservation
  ) async throws -> HomebrewCommandOutput {
    if groupedFails { throw CandidateEvidenceFixtureError.invalidCommand }
    return HomebrewCommandOutput(
      stdout: Data("app: broken dependency\nbroken: \ndependency: \n".utf8)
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

  func dependencies(
    forEach formulae: [String],
    observation: HomebrewDependencyObservation
  ) async throws -> HomebrewCommandOutput {
    guard formulae == ["homebrew/core/app"], observation == .declared else {
      throw CandidateEvidenceFixtureError.invalidCommand
    }
    return HomebrewCommandOutput(stdout: Data("app: unplanned\n".utf8))
  }
}

private struct NullLicenceCandidateEvidenceRunner: HomebrewCommandRunning,
  HomebrewDependencyCommandRunning
{
  let failMetadata: Bool

  func run(_ command: HomebrewCommand) async throws -> HomebrewCommandOutput {
    guard case .formulaMetadata(let identities) = command else {
      throw CandidateEvidenceFixtureError.invalidCommand
    }
    if failMetadata { throw CandidateEvidenceFixtureError.invalidCommand }
    let formulae = identities.map { identity -> String in
      let name = identity.dropFirst("homebrew/core/".count)
      let licenseField: String
      switch name {
      case "app":
        licenseField = ",\"license\":null"
      case "dependency":
        licenseField = ",\"license\":\"MIT\""
      default:
        licenseField = ""
      }
      return #"""
        {"name":"\#(name)","tap":"homebrew/core","full_name":"\#(identity)","desc":null,"homepage":null,\#
        "versions":{"stable":"1"},"installed":[],"linked_keg":null,"keg_only":false,"pinned":false,\#
        "outdated":false\#(licenseField)}
        """#
    }
    return HomebrewCommandOutput(
      stdout: Data(#"{"formulae":[\#(formulae.joined(separator: ","))],"casks":[]}"#.utf8)
    )
  }

  func dependencies(
    for formula: String,
    observation: HomebrewDependencyObservation
  ) async throws -> HomebrewCommandOutput {
    guard observation == .declared else {
      throw CandidateEvidenceFixtureError.invalidCommand
    }
    let output = formula == "homebrew/core/app"
      ? "homebrew/core/dependency\nhomebrew/core/unlicensed\n"
      : ""
    return HomebrewCommandOutput(stdout: Data(output.utf8))
  }

  func dependencies(
    forEach formulae: [String],
    observation: HomebrewDependencyObservation
  ) async throws -> HomebrewCommandOutput {
    guard observation == .declared else {
      throw CandidateEvidenceFixtureError.invalidCommand
    }
    let others = formulae
      .filter { $0 != "homebrew/core/app" }
      .map { String($0.dropFirst("homebrew/core/".count)) }
    var lines = ["app: \(others.joined(separator: " "))"]
    for name in others {
      lines.append("\(name): ")
    }
    return HomebrewCommandOutput(stdout: Data((lines.joined(separator: "\n") + "\n").utf8))
  }
}

private enum CandidateEvidenceFixtureError: Error { case invalidCommand }
