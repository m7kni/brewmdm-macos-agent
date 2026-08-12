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
    var depths = [candidate.identity: UInt64(0)]
    var queue = [candidate.identity]
    var closureComplete = true
    while !queue.isEmpty {
      let current = queue.removeFirst()
      let direct: [String]
      do {
        direct = try parseDependencies(
          try await dependencyRunner.dependencies(
            for: current,
            observation: .declared
          ).stdout
        )
      } catch {
        closureComplete = false
        continue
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
    guard let bytes = try? JSONEncoder().encode(evidence),
          (try? LicenceEvidenceProtocolV1.decode(bytes)) == evidence
    else { throw HomebrewInstallCandidateLicenceEvidenceCollectorError.invalidEvidence }
    return evidence
  }

  private func parseDependencies(_ data: Data) throws -> [String] {
    guard let text = String(data: data, encoding: .utf8) else {
      throw HomebrewInstallCandidateLicenceEvidenceCollectorError.commandFailed
    }
    let values = text.split(whereSeparator: \.isNewline).map(String.init)
    let references = values.map {
      HomebrewPackageReferenceV1(kind: .formula, identity: $0)
    }
    guard try canonicalizeHomebrewPackageReferencesV1(references) == references else {
      throw HomebrewInstallCandidateLicenceEvidenceCollectorError.commandFailed
    }
    return values
  }

  private static func timestamp(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    return formatter.string(from: date)
  }
}
