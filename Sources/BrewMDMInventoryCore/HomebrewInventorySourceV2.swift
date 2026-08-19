import BrewMDMProtocol
import Foundation

public enum HomebrewInventorySourceError: Error, Equatable, Sendable {
  case invalidUTF8
  case invalidJSON
  case duplicateKey
  case limitExceeded
  case invalidSource
  case invalidProjectedContent(HomebrewInventoryProtocolError)
  case invalidVersionOutput
}

extension HomebrewInventorySourceError: CustomStringConvertible {
  public var description: String {
    switch self {
    case .invalidUTF8: "Homebrew inventory source is not valid UTF-8"
    case .invalidJSON: "Homebrew inventory source is not valid JSON"
    case .duplicateKey: "Homebrew inventory source contains a duplicate object member"
    case .limitExceeded: "Homebrew inventory source exceeds a fixed limit"
    case .invalidSource: "Homebrew inventory source has invalid selected fields"
    case .invalidProjectedContent(let error): error.description
    case .invalidVersionOutput: "Homebrew version output is invalid"
    }
  }
}

public enum HomebrewInventorySourceV2 {
  public struct FormulaLicenceMetadata: Equatable, Sendable {
    public let identity: String
    public let licenceExpression: String?

    public init(identity: String, licenceExpression: String?) {
      self.identity = identity
      self.licenceExpression = licenceExpression
    }
  }

  public static func decodeAndProject(_ data: Data) throws -> HomebrewInventoryContentV1 {
    let source = try decodeSource(data)

    let formulae = source.formulae.map { formula in
      let licenseTruncated = formula.license.map {
        $0.utf8.count > HomebrewInventoryLimits.maximumLicenseExpressionUTF8Bytes
      } ?? false
      return HomebrewInventoryFormulaV1(
        identity: .init(kind: .formula, tap: formula.tap, token: formula.name),
        installed: formula.installed
          .map {
            .init(
              version: $0.version,
              installedOnRequest: $0.installedOnRequest
            )
          }
          .sorted { compareUTF8($0.version, $1.version) < 0 },
        linkedVersion: formula.linkedKeg,
        kegOnly: formula.kegOnly,
        pinned: formula.pinned,
        outdated: formula.outdated,
        license: licenseTruncated ? nil : formula.license,
        licenseTruncated: licenseTruncated
      )
    }.sorted { compareIdentity($0.identity, $1.identity) < 0 }

    let casks = source.casks.map { cask in
      HomebrewInventoryCaskV1(
        identity: .init(kind: .cask, tap: cask.tap, token: cask.token),
        installedVersion: cask.installed,
        pinned: cask.pinned,
        pinnedVersion: cask.pinnedVersion,
        autoUpdates: cask.autoUpdates,
        outdated: cask.outdated
      )
    }.sorted { compareIdentity($0.identity, $1.identity) < 0 }

    let content = HomebrewInventoryContentV1(
      hashRevision: HomebrewInventoryProtocolV1.contentHashRevision,
      sourceFormat: HomebrewInventoryProtocolV1.sourceFormat,
      formulae: formulae,
      casks: casks
    )
    do {
      try HomebrewInventoryConformance.validate(content)
    } catch let error as HomebrewInventoryProtocolError {
      throw HomebrewInventorySourceError.invalidProjectedContent(error)
    }
    return content
  }

  /// Projects endpoint-owned presentation metadata from captured local `brew info --json=v2`
  /// output. It intentionally makes no server-side metadata request.
  public static func decodeCatalogueMetadata(
    _ data: Data
  ) throws -> [HomebrewInventoryCatalogueMetadataEntryV2] {
    let source = try decodeSource(data)

    let formulae = try source.formulae.compactMap { formula in
      catalogueMetadata(
        kind: .formula,
        identity: catalogueIdentity(tap: formula.tap, token: formula.name),
        displayName: formula.name,
        description: formula.description,
        homepage: formula.homepage,
        availableVersion: formula.versions?.stable,
        availability: try formulaAvailability(formula)
      )
    }
    let casks = source.casks.compactMap { cask in
      catalogueMetadata(
        kind: .cask,
        identity: catalogueIdentity(tap: cask.tap, token: cask.token),
        displayName: cask.names.first ?? cask.token,
        description: cask.description,
        homepage: cask.homepage,
        availableVersion: cask.version,
        availability: caskAvailability
      )
    }

    return (formulae + casks).sorted {
      compareUTF8($0.kind.rawValue + "\u{0}" + $0.identity, $1.kind.rawValue + "\u{0}" + $1.identity) < 0
    }
  }

  /// Reuses the existing local `brew info --json=v2 --formula` boundary for
  /// install-candidate evidence. The expression is retained byte-for-byte.
  public static func decodeFormulaLicenceMetadata(
    _ data: Data
  ) throws -> [FormulaLicenceMetadata] {
    let source = try decodeSource(data)
    guard source.casks.isEmpty else { throw HomebrewInventorySourceError.invalidSource }
    let values = try source.formulae.map { formula -> FormulaLicenceMetadata in
      guard let identity = catalogueIdentity(tap: formula.tap, token: formula.name) else {
        throw HomebrewInventorySourceError.invalidSource
      }
      return FormulaLicenceMetadata(
        identity: identity,
        licenceExpression: formula.license
      )
    }
    let references = values.map {
      HomebrewPackageReferenceV1(kind: .formula, identity: $0.identity)
    }
    guard try canonicalizeHomebrewPackageReferencesV1(references) == references else {
      throw HomebrewInventorySourceError.invalidSource
    }
    return values
  }

  public static func decodeOutdatedAndProject(
    _ data: Data,
    installed: HomebrewInventoryContentV1
  ) throws -> HomebrewInventoryOutdatedProjectionV2 {
    try SourceJSONPreflight.validate(data)

    let source: RawOutdatedSource
    do {
      source = try JSONDecoder().decode(RawOutdatedSource.self, from: data)
    } catch {
      throw HomebrewInventorySourceError.invalidSource
    }
    guard source.formulae.count <= HomebrewInventoryLimits.maximumPackageRecords,
      source.casks.count <= HomebrewInventoryLimits.maximumPackageRecords
        - source.formulae.count
    else {
      throw HomebrewInventorySourceError.limitExceeded
    }

    let formulae = try projectOutdated(
      source.formulae,
      identities: installed.formulae.map(\.identity)
    )
    let casks = try projectOutdated(
      source.casks,
      identities: installed.casks.map(\.identity)
    )

    let projection = HomebrewInventoryOutdatedProjectionV2(
      sourceFormat: HomebrewInventoryProtocolV2.outdatedSourceFormat,
      formulae: formulae,
      casks: casks
    )
    do {
      try HomebrewInventoryConformance.validate(
        HomebrewInventoryContentV2(
          hashRevision: HomebrewInventoryProtocolV2.contentHashRevision,
          installed: installed,
          outdated: projection,
          catalogueMetadata: []
        )
      )
    } catch let error as HomebrewInventoryProtocolError {
      throw HomebrewInventorySourceError.invalidProjectedContent(error)
    }
    return projection
  }

  private static func projectOutdated(
    _ records: [RawOutdatedRecord],
    identities: [HomebrewInventoryIdentityV1]
  ) throws -> [HomebrewInventoryOutdatedRecordV2] {
    try records.map { record in
      let candidates = identities.filter { identity in
        identity.token == record.name
          || identity.tap.map { "\($0)/\(identity.token)" } == record.name
      }
      guard candidates.count == 1, let identity = candidates.first else {
        throw HomebrewInventorySourceError.invalidProjectedContent(
          .init(.invalidContent, path: ["outdated", "identity"])
        )
      }
      return HomebrewInventoryOutdatedRecordV2(
        identity: identity,
        installedVersions: record.installedVersions.sorted {
          compareUTF8($0, $1) < 0
        },
        currentVersion: record.currentVersion,
        pinned: record.pinned,
        pinnedVersion: record.pinnedVersion
      )
    }.sorted { compareIdentity($0.identity, $1.identity) < 0 }
  }

  public static func parseVersions(_ data: Data) throws -> HomebrewInventorySourceVersionsV1 {
    guard let output = String(data: data, encoding: .utf8) else {
      throw HomebrewInventorySourceError.invalidUTF8
    }

    let homebrewPrefix = "Homebrew "
    let workbrewPrefix = "Workbrew "
    var homebrewVersions: [String] = []
    var workbrewVersions: [String] = []
    for line in output.split(separator: "\n", omittingEmptySubsequences: false) {
      if line.hasPrefix(homebrewPrefix) {
        homebrewVersions.append(String(line.dropFirst(homebrewPrefix.count)))
      }
      if line.hasPrefix(workbrewPrefix) {
        workbrewVersions.append(String(line.dropFirst(workbrewPrefix.count)))
      }
    }
    guard homebrewVersions.count == 1, workbrewVersions.count <= 1 else {
      throw HomebrewInventorySourceError.invalidVersionOutput
    }

    let sourceVersions = HomebrewInventorySourceVersionsV1(
      homebrewVersion: homebrewVersions[0],
      workbrewVersion: workbrewVersions.first
    )
    let metadata = HomebrewInventoryMetadataV1(
      collectedAt: "1970-01-01T00:00:00.000Z",
      agentVersion: "source-adapter",
      sourceVersions: sourceVersions
    )
    do {
      try HomebrewInventoryConformance.validate(metadata)
    } catch {
      throw HomebrewInventorySourceError.invalidVersionOutput
    }
    return sourceVersions
  }

  private static func compareIdentity(
    _ left: HomebrewInventoryIdentityV1,
    _ right: HomebrewInventoryIdentityV1
  ) -> Int {
    switch (left.tap, right.tap) {
    case (nil, .some): return -1
    case (.some, nil): return 1
    case (.some(let leftTap), .some(let rightTap)):
      let tapOrder = compareUTF8(leftTap, rightTap)
      if tapOrder != 0 { return tapOrder }
    case (nil, nil): break
    }
    return compareUTF8(left.token, right.token)
  }

  private static func decodeSource(_ data: Data) throws -> RawSource {
    try SourceJSONPreflight.validate(data)

    let source: RawSource
    do {
      source = try JSONDecoder().decode(RawSource.self, from: data)
    } catch {
      throw HomebrewInventorySourceError.invalidSource
    }
    try preflightCounts(source)
    return source
  }

  /// Composes the canonical catalogue identity from the tap and the token, mirroring how
  /// `decodeAndProject` composes the installed identity.
  ///
  /// Homebrew reports `full_name`/`full_token` **bare** for its built-in taps — `tree`, not
  /// `homebrew/core/tree` — and prefixes it only for third-party taps. Preferring that field
  /// therefore yielded an unqualified identity that could never match a policy identity, which
  /// failed the collector's equality guard and silently suppressed the whole inventory report.
  /// The tap and token are the authoritative parts, so they are the only ones consulted.
  private static func catalogueIdentity(
    tap: String?,
    token: String
  ) -> String? {
    tap.map { "\($0)/\(token)" }
  }

  private static func catalogueMetadata(
    kind: HomebrewInventoryPackageKindV1,
    identity: String?,
    displayName: String,
    description: String?,
    homepage: String?,
    availableVersion: String?,
    availability: HomebrewInventoryCatalogueAvailabilityV2
  ) -> HomebrewInventoryCatalogueMetadataEntryV2? {
    guard let identity else { return nil }
    return HomebrewInventoryCatalogueMetadataEntryV2(
      kind: kind,
      identity: identity,
      displayName: displayName,
      description: description,
      homepage: homepage,
      availableVersion: availableVersion,
      availability: availability
    )
  }

  private static func formulaAvailability(
    _ formula: RawFormula
  ) throws -> HomebrewInventoryCatalogueAvailabilityV2 {
    let tags = (formula.bottle?.stable?.files ?? [:]).keys.sorted()
    let hasBottle = formula.versions?.bottle ?? false
    if hasBottle, tags.contains(catalogueTarget.bottleTag) {
      return .init(
        platform: catalogueTarget.platform,
        architecture: catalogueTarget.architecture,
        status: "bottle",
        bottleTag: catalogueTarget.bottleTag
      )
    }
    return .init(
      platform: catalogueTarget.platform,
      architecture: catalogueTarget.architecture,
      status: "no-bottle",
      bottleTag: nil
    )
  }

  private static var caskAvailability: HomebrewInventoryCatalogueAvailabilityV2 {
    .init(
      platform: catalogueTarget.platform,
      architecture: catalogueTarget.architecture,
      status: catalogueTarget.platform == "linux" ? "hard-refused" : "no-bottle",
      bottleTag: nil
    )
  }

  private struct CatalogueTarget {
    let platform: String
    let architecture: String
    let bottleTag: String
  }

  #if os(macOS) && arch(arm64)
  private static let catalogueTarget = CatalogueTarget(
    platform: "macos", architecture: "arm64", bottleTag: "arm64_tahoe")
  #elseif os(macOS) && arch(x86_64)
  private static let catalogueTarget = CatalogueTarget(
    platform: "macos", architecture: "x86_64", bottleTag: "tahoe")
  #elseif os(Linux) && arch(arm64)
  private static let catalogueTarget = CatalogueTarget(
    platform: "linux", architecture: "arm64", bottleTag: "arm64_linux")
  #elseif os(Linux) && arch(x86_64)
  private static let catalogueTarget = CatalogueTarget(
    platform: "linux", architecture: "x86_64", bottleTag: "x86_64_linux")
  #else
  #error("Unsupported catalogue target")
  #endif

  private static func preflightCounts(_ source: RawSource) throws {
    guard source.formulae.count <= HomebrewInventoryLimits.maximumPackageRecords,
      source.casks.count <= HomebrewInventoryLimits.maximumPackageRecords
        - source.formulae.count
    else {
      throw HomebrewInventorySourceError.limitExceeded
    }

    var installedVersionRecords = 0
    for formula in source.formulae {
      guard
        formula.installed.count
          <= HomebrewInventoryLimits.maximumInstalledVersionsPerFormula
      else {
        throw HomebrewInventorySourceError.limitExceeded
      }
      installedVersionRecords += formula.installed.count
      guard
        installedVersionRecords
          <= HomebrewInventoryLimits.maximumInstalledVersionRecords
      else {
        throw HomebrewInventorySourceError.limitExceeded
      }
    }
  }

  private static func compareUTF8(_ left: String, _ right: String) -> Int {
    if left.utf8.lexicographicallyPrecedes(right.utf8) { return -1 }
    if right.utf8.lexicographicallyPrecedes(left.utf8) { return 1 }
    return 0
  }
}

private struct RawSource: Decodable {
  let formulae: [RawFormula]
  let casks: [RawCask]
}

private struct RawOutdatedSource: Decodable {
  let formulae: [RawOutdatedRecord]
  let casks: [RawOutdatedRecord]
}

private struct RawOutdatedRecord: Decodable {
  let name: String
  let installedVersions: [String]
  let currentVersion: String
  let pinned: Bool
  let pinnedVersion: String?

  private enum CodingKeys: String, CodingKey {
    case name
    case installedVersions = "installed_versions"
    case currentVersion = "current_version"
    case pinned
    case pinnedVersion = "pinned_version"
  }

  init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    name = try values.decode(String.self, forKey: .name)
    installedVersions = try values.decode([String].self, forKey: .installedVersions)
    currentVersion = try values.decode(String.self, forKey: .currentVersion)
    pinned = try values.decode(Bool.self, forKey: .pinned)
    pinnedVersion = try values.decode(String?.self, forKey: .pinnedVersion)
  }
}

private struct RawInstalledVersion: Decodable {
  let version: String
  let installedOnRequest: Bool

  private enum CodingKeys: String, CodingKey {
    case version
    case installedOnRequest = "installed_on_request"
  }
}

private struct RawFormula: Decodable {
  let name: String
  let tap: String?
  let fullName: String?
  let description: String?
  let homepage: String?
  let versions: RawFormulaVersions?
  let bottle: RawFormulaBottle?
  let installed: [RawInstalledVersion]
  let linkedKeg: String?
  let kegOnly: Bool
  let pinned: Bool
  let outdated: Bool
  let license: String?

  private enum CodingKeys: String, CodingKey {
    case name
    case tap
    case fullName = "full_name"
    case description = "desc"
    case homepage
    case versions
    case bottle
    case installed
    case linkedKeg = "linked_keg"
    case kegOnly = "keg_only"
    case pinned
    case outdated
    case license
  }

  init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    name = try values.decode(String.self, forKey: .name)
    tap = try values.decode(String?.self, forKey: .tap)
    fullName = try values.decodeIfPresent(String.self, forKey: .fullName)
    description = try values.decodeIfPresent(String.self, forKey: .description)
    homepage = try values.decodeIfPresent(String.self, forKey: .homepage)
    versions = try values.decodeIfPresent(RawFormulaVersions.self, forKey: .versions)
    bottle = try values.decodeIfPresent(RawFormulaBottle.self, forKey: .bottle)
    installed = try values.decode([RawInstalledVersion].self, forKey: .installed)
    linkedKeg = try values.decode(String?.self, forKey: .linkedKeg)
    kegOnly = try values.decode(Bool.self, forKey: .kegOnly)
    pinned = try values.decode(Bool.self, forKey: .pinned)
    outdated = try values.decode(Bool.self, forKey: .outdated)
    license = try values.decodeIfPresent(String.self, forKey: .license)
  }
}

private struct RawFormulaVersions: Decodable {
  let stable: String?
  let bottle: Bool?
}

private struct RawFormulaBottle: Decodable {
  let stable: RawFormulaBottleStable?
}

private struct RawFormulaBottleStable: Decodable {
  let files: [String: RawFormulaBottleFile]
}

private struct RawFormulaBottleFile: Decodable {}

private struct RawCask: Decodable {
  let token: String
  let tap: String?
  let fullToken: String?
  let names: [String]
  let description: String?
  let homepage: String?
  let version: String?
  let installed: String
  let pinned: Bool
  let pinnedVersion: String?
  let autoUpdates: Bool?
  let outdated: Bool

  private enum CodingKeys: String, CodingKey {
    case token
    case tap
    case fullToken = "full_token"
    case names = "name"
    case description = "desc"
    case homepage
    case version
    case installed
    case pinned
    case pinnedVersion = "pinned_version"
    case autoUpdates = "auto_updates"
    case outdated
  }

  init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    token = try values.decode(String.self, forKey: .token)
    tap = try values.decode(String?.self, forKey: .tap)
    fullToken = try values.decodeIfPresent(String.self, forKey: .fullToken)
    names = try values.decodeIfPresent([String].self, forKey: .names) ?? []
    description = try values.decodeIfPresent(String.self, forKey: .description)
    homepage = try values.decodeIfPresent(String.self, forKey: .homepage)
    version = try values.decodeIfPresent(String.self, forKey: .version)
    installed = try values.decode(String.self, forKey: .installed)
    pinned = try values.decode(Bool.self, forKey: .pinned)
    pinnedVersion = try values.decode(String?.self, forKey: .pinnedVersion)
    autoUpdates = try values.decode(Bool?.self, forKey: .autoUpdates)
    outdated = try values.decode(Bool.self, forKey: .outdated)
  }
}
