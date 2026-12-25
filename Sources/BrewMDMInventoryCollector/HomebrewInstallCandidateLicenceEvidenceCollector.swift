import BrewMDMInventoryCore
import BrewMDMProtocol
import Foundation

public enum HomebrewInstallCandidateLicenceEvidenceCollectorError: Error, Equatable, Sendable {
  case invalidPlan
  case commandFailed
  case invalidEvidence
}

public struct HomebrewInstallCandidateLicenceEvidenceCollector: Sendable {
  private let metadataRunner: any HomebrewCommandRunning
  private let dependencyRunner: any HomebrewDependencyCommandRunning
  private let now: @Sendable () -> Date
  private let observationID: @Sendable () -> UUID

  public init(
    metadataRunner: any HomebrewCommandRunning,
    dependencyRunner: any HomebrewDependencyCommandRunning,
    now: @escaping @Sendable () -> Date,
    observationID: @escaping @Sendable () -> UUID = { UUID() }
  ) {
    self.metadataRunner = metadataRunner
    self.dependencyRunner = dependencyRunner
    self.now = now
    self.observationID = observationID
  }

  public func collect(
    candidate: HomebrewPackageReferenceV1,
    closure: [HomebrewPackageReferenceV1]
  ) async throws -> InstallCandidateLicenceEvidenceV1 {
    guard candidate.kind == .formula,
          closure.count <= Int(InstallCandidateLicenceLimitsV1.packageEvidenceEntries),
          (try canonicalizeHomebrewPackageReferencesV1(closure)) == closure,
          closure.contains(candidate),
          closure.allSatisfy({ $0.kind == .formula })
    else { throw HomebrewInstallCandidateLicenceEvidenceCollectorError.invalidPlan }

    let closureSet = Set(closure.map(\.identity))
    let listed = await listedDependencies(closure.map(\.identity))
    var depths = [candidate.identity: UInt64(0)]
    var queue = [candidate.identity]
    var closureComplete = true
    while !queue.isEmpty {
      let current = queue.removeFirst()
      let direct: [String]
      if let found = listed[current] {
        direct = found
      } else {
        do {
          direct = try HomebrewDependencyOutput.single(
            try await dependencyRunner.dependencies(for: current, observation: .declared)
          )
        } catch {
          closureComplete = false
          continue
        }
      }
      guard let depth = depths[current],
            depth < UInt64(InstallCandidateLicenceLimitsV1.maximumReportedClosureDepth)
      else {
        closureComplete = false
        continue
      }
      for dependency in direct {
        guard closureSet.contains(dependency) else {
          closureComplete = false
          continue
        }
        if depths[dependency] == nil {
          depths[dependency] = depth + 1
          queue.append(dependency)
        }
      }
    }
    if depths.count != closure.count { closureComplete = false }

    let observed = closure.filter { depths[$0.identity] != nil }
    var metadata: [String: String] = [:]
    do {
      let output = try await metadataRunner.run(
        .formulaMetadata(observed.map(\.identity))
      )
      let values = try HomebrewInventorySourceV2.decodeFormulaLicenceMetadata(output.stdout)
      if Set(values.map(\.identity)) != Set(observed.map(\.identity)) {
        closureComplete = false
      }
      for value in values {
        if let expression = value.licenceExpression {
          metadata[value.identity] = expression
        }
      }
    } catch {
      // Unknown evidence is represented, reported, and remains non-blocking.
      // A metadata failure must not silently become compliance or a violation.
      closureComplete = false
    }

    let packages = observed.compactMap { reference -> InstallCandidatePackageLicenceEvidenceV1? in
      guard let depth = depths[reference.identity] else { return nil }
      return InstallCandidatePackageLicenceEvidenceV1(
        package: InstallCandidatePackageReferenceV1(
          kind: .formula,
          identity: reference.identity
        ),
        direct: reference == candidate,
        closureDepth: depth,
        licenceExpression: metadata[reference.identity]
      )
    }
    let evidence = InstallCandidateLicenceEvidenceV1(
      observationId: observationID().uuidString.lowercased(),
      collectedAt: Self.timestamp(now()),
      candidate: InstallCandidatePackageReferenceV1(
        kind: .formula,
        identity: candidate.identity
      ),
      closureComplete: closureComplete,
      packages: packages
    )
    guard let bytes = try? Self.encode(evidence),
          (try? LicenceEvidenceProtocolV1.decode(bytes)) == evidence
    else { throw HomebrewInstallCandidateLicenceEvidenceCollectorError.invalidEvidence }
    return evidence
  }

  /// Encodes candidate licence evidence with explicit JSON `null` values for
  /// absent `licenceExpression` fields so strict v1 protocol decoding accepts it.
  public static func encode(
    _ evidence: InstallCandidateLicenceEvidenceV1
  ) throws -> Data {
    try JSONEncoder().encode(WireInstallCandidateLicenceEvidence(evidence))
  }

  /// Direct dependencies of as much of the closure as whole commands can list.
  /// One formula that fails takes its command with it. Leave those formulae out,
  /// so each is asked for alone and only the bad one leaves the closure incomplete.
  private func listedDependencies(_ formulae: [String]) async -> [String: [String]] {
    var listed: [String: [String]] = [:]
    for batch in HomebrewDependencyOutput.batches(of: formulae) {
      guard let output = try? await dependencyRunner.dependencies(forEach: batch, observation: .declared),
            let found = try? HomebrewDependencyOutput.grouped(output)
      else { continue }
      listed.merge(found) { current, _ in current }
    }
    return listed
  }

  private static func timestamp(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    return formatter.string(from: date)
  }
}

private struct WireInstallCandidateLicenceEvidence: Encodable {
  let schemaId: String
  let protocolVersion: UInt8
  let observationId: String
  let collectedAt: String
  let candidate: InstallCandidatePackageReferenceV1
  let closureComplete: Bool
  let packages: [WireInstallCandidatePackageLicenceEvidence]

  init(_ evidence: InstallCandidateLicenceEvidenceV1) {
    schemaId = evidence.schemaId
    protocolVersion = evidence.protocolVersion
    observationId = evidence.observationId
    collectedAt = evidence.collectedAt
    candidate = evidence.candidate
    closureComplete = evidence.closureComplete
    packages = evidence.packages.map(WireInstallCandidatePackageLicenceEvidence.init)
  }
}

private struct WireInstallCandidatePackageLicenceEvidence: Encodable {
  let package: InstallCandidatePackageReferenceV1
  let direct: Bool
  let closureDepth: UInt64
  let licenceExpression: String?

  private enum CodingKeys: String, CodingKey {
    case package
    case direct
    case closureDepth
    case licenceExpression
  }

  init(_ entry: InstallCandidatePackageLicenceEvidenceV1) {
    package = entry.package
    direct = entry.direct
    closureDepth = entry.closureDepth
    licenceExpression = entry.licenceExpression
  }

  func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(package, forKey: .package)
    try container.encode(direct, forKey: .direct)
    try container.encode(closureDepth, forKey: .closureDepth)
    if let licenceExpression {
      try container.encode(licenceExpression, forKey: .licenceExpression)
    } else {
      try container.encodeNil(forKey: .licenceExpression)
    }
  }
}
