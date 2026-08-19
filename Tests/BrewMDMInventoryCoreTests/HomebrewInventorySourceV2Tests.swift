import BrewMDMInventoryCore
import BrewMDMProtocol
import Foundation
import XCTest

final class HomebrewInventorySourceV2Tests: XCTestCase {
  func testDecodeAndProjectMapsOnlySelectedFieldsInUnsignedUTF8Order() throws {
    let source = #"""
      {
        "unknown_root": {"ignored": true},
        "formulae": [
          {
            "name": "é", "tap": "z/tap",
            "installed": [{"version": "1.0", "installed_on_request": false, "ignored": 1}],
            "linked_keg": "1.0", "keg_only": false, "pinned": false, "outdated": false,
            "full_name": "ignored"
          },
          {
            "name": "local", "tap": null,
            "installed": [
              {"version": "é", "installed_on_request": false},
              {"version": "é", "installed_on_request": true}
            ],
            "linked_keg": null, "keg_only": true, "pinned": true, "outdated": true
          },
          {
            "name": "é", "tap": "z/tap",
            "installed": [{"version": "2.0", "installed_on_request": true}],
            "linked_keg": "2.0", "keg_only": false, "pinned": false, "outdated": false
          }
        ],
        "casks": [{
          "token": "shared", "tap": null, "installed": "3.0",
          "pinned": true, "pinned_version": "3.0", "auto_updates": false,
          "outdated": true, "full_token": "ignored"
        }]
      }
      """#

    let content = try HomebrewInventorySourceV2.decodeAndProject(Data(source.utf8))

    XCTAssertEqual(content.hashRevision, HomebrewInventoryProtocolV1.contentHashRevision)
    XCTAssertEqual(content.sourceFormat, HomebrewInventoryProtocolV1.sourceFormat)
    XCTAssertEqual(content.formulae.map(\.identity.tap), [nil, "z/tap", "z/tap"])
    XCTAssertEqual(content.formulae.map(\.identity.token), ["local", "e\u{0301}", "é"])
    XCTAssertEqual(
      content.formulae[0].installed,
      [
        .init(version: "e\u{0301}", installedOnRequest: true),
        .init(version: "é", installedOnRequest: false),
      ]
    )
    XCTAssertEqual(
      content.casks,
      [
        .init(
          identity: .init(kind: .cask, tap: nil, token: "shared"),
          installedVersion: "3.0",
          pinned: true,
          pinnedVersion: "3.0",
          autoUpdates: false,
          outdated: true
        )
      ]
    )
  }

  func testDecodeAndProjectFlagsTheCapturedKrb5LicenceWithoutDroppingTheRecord() throws {
    let capture = try Data(
      contentsOf: URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/krb5-macos-arm64.json")
    )
    let source = try XCTUnwrap(
      try JSONSerialization.jsonObject(with: capture) as? [String: Any]
    )
    let formulae = try XCTUnwrap(source["formulae"] as? [[String: Any]])
    let expression = try XCTUnwrap(formulae.first?["license"] as? String)

    XCTAssertEqual(expression.utf8.count, 340)
    let content = try HomebrewInventorySourceV2.decodeAndProject(capture)
    let krb5 = try XCTUnwrap(content.formulae.first)
    XCTAssertEqual(krb5.identity.token, "krb5")
    XCTAssertNil(krb5.license)
    XCTAssertTrue(krb5.licenseTruncated)
    XCTAssertNoThrow(try HomebrewInventoryConformance.validate(content))
  }

  func testDecodeAndProjectKeepsMalformedJSONOnTheStrictFailurePath() {
    assertSourceError(.invalidJSON) {
      try HomebrewInventorySourceV2.decodeAndProject(Data(#"{"formulae":[]"#.utf8))
    }
  }

  func testDecodeCatalogueMetadataProjectsOnlyLocalHomebrewInfoFields() throws {
    let source = #"""
      {
        "formulae": [
          {
            "name":"wget","tap":"homebrew/core","full_name":"wget",
            "desc":"Internet file retriever","homepage":"https://www.gnu.org/software/wget/",
            "versions":{"stable":"1.25.0"},
            "installed":[{"version":"1.24.5","installed_on_request":true}],
            "linked_keg":"1.24.5","keg_only":false,"pinned":false,"outdated":true
          },
          {
            "name":"no-metadata","tap":"homebrew/core","full_name":"no-metadata",
            "installed":[{"version":"1.0","installed_on_request":false}],
            "linked_keg":"1.0","keg_only":false,"pinned":false,"outdated":false
          }
        ],
        "casks":[{
          "token":"visual-studio-code","tap":"homebrew/cask","full_token":"visual-studio-code",
          "name":["Visual Studio Code","Code"],"desc":null,"homepage":null,"version":null,
          "installed":"1.99.0","pinned":false,"pinned_version":null,"auto_updates":true,"outdated":false
        }]
      }
      """#

    let metadata = try HomebrewInventorySourceV2.decodeCatalogueMetadata(Data(source.utf8))

    XCTAssertEqual(
      metadata,
      [
        .init(
          kind: .cask,
          identity: "homebrew/cask/visual-studio-code",
          displayName: "Visual Studio Code",
          description: nil,
          homepage: nil,
          availableVersion: nil,
          availability: expectedCaskAvailability
        ),
        .init(
          kind: .formula,
          identity: "homebrew/core/no-metadata",
          displayName: "no-metadata",
          description: nil,
          homepage: nil,
          availableVersion: nil,
          availability: expectedFormulaAvailability(hasBottle: false)
        ),
        .init(
          kind: .formula,
          identity: "homebrew/core/wget",
          displayName: "wget",
          description: "Internet file retriever",
          homepage: "https://www.gnu.org/software/wget/",
          availableVersion: "1.25.0",
          availability: expectedFormulaAvailability(hasBottle: false)
        ),
      ]
    )
  }

  func testDecodeCatalogueMetadataDerivesTheExactCompiledBottleTuple() throws {
    let source = #"""
      {"formulae":[{
        "name":"wget","tap":"homebrew/core","full_name":"wget",
        "versions":{"stable":"1.25.0","bottle":true},
        "bottle":{"stable":{"files":{"\#(expectedCatalogueBottleTag)":{"sha256":"ignored"}}}},
        "installed":[],"linked_keg":null,"keg_only":false,"pinned":false,"outdated":false
      }],"casks":[]}
      """#

    let metadata = try HomebrewInventorySourceV2.decodeCatalogueMetadata(Data(source.utf8))

    XCTAssertEqual(metadata.map(\.availability), [expectedFormulaAvailability(hasBottle: true)])
  }

  func testDecodeCatalogueMetadataSelectsCompiledBottleFromMultiTagFeed() throws {
    let source = #"""
      {"formulae":[{
        "name":"wget","tap":"homebrew/core","full_name":"wget",
        "versions":{"stable":"1.25.0","bottle":true},
        "bottle":{"stable":{"files":{"all":{"sha256":"ignored"},"\#(expectedCatalogueBottleTag)":{"sha256":"selected"}}}},
        "installed":[],"linked_keg":null,"keg_only":false,"pinned":false,"outdated":false
      }],"casks":[]}
      """#

    let metadata = try HomebrewInventorySourceV2.decodeCatalogueMetadata(Data(source.utf8))
    XCTAssertEqual(metadata.map(\.availability), [expectedFormulaAvailability(hasBottle: true)])
  }

  func testDecodeCatalogueMetadataTreatsUniversalOnlyBottleAsUnavailableForTarget() throws {
    let source = #"""
      {"formulae":[{
        "name":"wget","tap":"homebrew/core","full_name":"wget",
        "versions":{"stable":"1.25.0","bottle":true},
        "bottle":{"stable":{"files":{"all":{"sha256":"ignored"}}}},
        "installed":[],"linked_keg":null,"keg_only":false,"pinned":false,"outdated":false
      }],"casks":[]}
      """#

    let metadata = try HomebrewInventorySourceV2.decodeCatalogueMetadata(Data(source.utf8))
    XCTAssertEqual(metadata.map(\.availability), [expectedFormulaAvailability(hasBottle: false)])
  }

  func testDecodeCatalogueMetadataTreatsAnotherTargetBottleAsUnavailable() throws {
    let foreignTag = expectedCatalogueBottleTag == "x86_64_linux"
      ? "arm64_tahoe"
      : "x86_64_linux"
    let source = #"""
      {"formulae":[{
        "name":"wget","tap":"homebrew/core","full_name":"wget",
        "versions":{"stable":"1.25.0","bottle":true},
        "bottle":{"stable":{"files":{"\#(foreignTag)":{"sha256":"ignored"}}}},
        "installed":[],"linked_keg":null,"keg_only":false,"pinned":false,"outdated":false
      }],"casks":[]}
      """#

    let metadata = try HomebrewInventorySourceV2.decodeCatalogueMetadata(Data(source.utf8))
    XCTAssertEqual(metadata.map(\.availability), [expectedFormulaAvailability(hasBottle: false)])
  }

  /// Homebrew reports built-in-tap packages with a bare `full_name`/`full_token` and carries the
  /// tap separately; only third-party taps are prefixed. Catalogue identity must therefore be
  /// composed from `tap` and the token exactly as the installed projection composes it, so a
  /// policy identity such as `homebrew/core/tree` matches what the endpoint reports back.
  func testDecodeCatalogueMetadataQualifiesBuiltInTapIdentitiesFromTheTapNotTheBareFullName() throws {
    let source = #"""
      {
        "formulae":[{
          "name":"tree","tap":"homebrew/core","full_name":"tree",
          "desc":"Display directories as trees","homepage":"https://oldmanprogrammer.net/",
          "versions":{"stable":"2.3.2"},
          "installed":[],"linked_keg":null,"keg_only":false,"pinned":false,"outdated":false
        }],
        "casks":[{
          "token":"firefox","tap":"homebrew/cask","full_token":"firefox",
          "name":["Firefox"],"desc":null,"homepage":null,"version":"141.0",
          "installed":"141.0","pinned":false,"pinned_version":null,
          "auto_updates":true,"outdated":false
        }]
      }
      """#

    XCTAssertEqual(
      try HomebrewInventorySourceV2.decodeCatalogueMetadata(Data(source.utf8)).map(\.identity),
      ["homebrew/cask/firefox", "homebrew/core/tree"]
    )
  }

  /// A third-party tap already reports a tap-qualified `full_name`; composing from `tap` and the
  /// token must produce the same identity rather than doubling the prefix.
  func testDecodeCatalogueMetadataQualifiesThirdPartyTapIdentitiesWithoutDoublingThePrefix() throws {
    let source = #"""
      {
        "formulae":[{
          "name":"brewmdm-upgrade-fixture","tap":"brewmdm-lab/upgrade-fixture",
          "full_name":"brewmdm-lab/upgrade-fixture/brewmdm-upgrade-fixture",
          "desc":null,"homepage":null,"versions":{"stable":"2.0"},
          "installed":[],"linked_keg":null,"keg_only":false,"pinned":false,"outdated":false
        }],
        "casks":[]
      }
      """#

    XCTAssertEqual(
      try HomebrewInventorySourceV2.decodeCatalogueMetadata(Data(source.utf8)).map(\.identity),
      ["brewmdm-lab/upgrade-fixture/brewmdm-upgrade-fixture"]
    )
  }

  func testDecodeCatalogueMetadataOmitsRecordsWithoutAHomebrewCanonicalIdentity() throws {
    let source = #"""
      {"formulae":[{
        "name":"local-only","tap":null,
        "installed":[{"version":"1.0","installed_on_request":true}],
        "linked_keg":"1.0","keg_only":false,"pinned":false,"outdated":false
      }],"casks":[]}
      """#

    XCTAssertEqual(
      try HomebrewInventorySourceV2.decodeCatalogueMetadata(Data(source.utf8)),
      []
    )
  }

  func testDecodeAndProjectRejectsInvalidUTF8BeforeJSONDecoding() {
    let source = Data([0x7B, 0x22, 0x78, 0x22, 0x3A, 0x22, 0xFF, 0x22, 0x7D])

    assertSourceError(.invalidUTF8) {
      try HomebrewInventorySourceV2.decodeAndProject(source)
    }
  }

  func testDecodeAndProjectRejectsMalformedJSONBeforeSelectedDecoding() {
    assertSourceError(.invalidJSON) {
      try HomebrewInventorySourceV2.decodeAndProject(Data(#"{"formulae":[],"casks":[]"#.utf8))
    }
  }

  func testDecodeAndProjectRejectsDuplicateDecodedMemberNames() {
    let source = #"{"formulae":[],"form\u0075lae":[],"casks":[]}"#

    assertSourceError(.duplicateKey) {
      try HomebrewInventorySourceV2.decodeAndProject(Data(source.utf8))
    }
  }

  func testDecodeAndProjectEnforcesSourceNestingDepth64() throws {
    let atLimit =
      String(repeating: "[", count: 63) + "0"
      + String(repeating: "]", count: 63)
    let overLimit =
      String(repeating: "[", count: 64) + "0"
      + String(repeating: "]", count: 64)

    _ = try HomebrewInventorySourceV2.decodeAndProject(sourceWithUnknownValue(atLimit))
    assertSourceError(.limitExceeded) {
      try HomebrewInventorySourceV2.decodeAndProject(sourceWithUnknownValue(overLimit))
    }
  }

  func testDecodeAndProjectEnforcesOneMillionSourceNodes() throws {
    let atLimit = "[" + Array(repeating: "null", count: 999_996).joined(separator: ",") + "]"
    let overLimit = atLimit.dropLast() + ",null]"

    _ = try HomebrewInventorySourceV2.decodeAndProject(sourceWithUnknownValue(atLimit))
    assertSourceError(.limitExceeded) {
      try HomebrewInventorySourceV2.decodeAndProject(sourceWithUnknownValue(String(overLimit)))
    }
  }

  func testDecodeAndProjectEnforcesOneMiBDecodedSourceStrings() throws {
    let atLimit = "\"" + String(repeating: "a", count: 1_048_576) + "\""
    let overLimit = "\"" + String(repeating: "a", count: 1_048_577) + "\""
    let escapedOverLimit = "\"" + String(repeating: "\\u0061", count: 1_048_577) + "\""

    _ = try HomebrewInventorySourceV2.decodeAndProject(sourceWithUnknownValue(atLimit))
    assertSourceError(.limitExceeded) {
      try HomebrewInventorySourceV2.decodeAndProject(sourceWithUnknownValue(overLimit))
    }
    assertSourceError(.limitExceeded) {
      try HomebrewInventorySourceV2.decodeAndProject(sourceWithUnknownValue(escapedOverLimit))
    }
  }

  func testDecodeAndProjectPreflightsReleasedProtocolRecordCounts() throws {
    let casksAtLimit = (0..<HomebrewInventoryLimits.maximumPackageRecords)
      .map { minimalCaskJSON(token: "cask-\($0)") }
      .joined(separator: ",")
    let contentAtPackageLimit = try HomebrewInventorySourceV2.decodeAndProject(
      Data(#"{"formulae":[],"casks":[\#(casksAtLimit)]}"#.utf8)
    )
    XCTAssertEqual(
      contentAtPackageLimit.casks.count,
      HomebrewInventoryLimits.maximumPackageRecords
    )

    let casksOverLimit = casksAtLimit + "," + minimalCaskJSON(token: "one-too-many")
    assertSourceError(.limitExceeded) {
      try HomebrewInventorySourceV2.decodeAndProject(
        Data(#"{"formulae":[],"casks":[\#(casksOverLimit)]}"#.utf8)
      )
    }

    let tooManyVersions = (0...HomebrewInventoryLimits.maximumInstalledVersionsPerFormula)
      .map { #"{"version":"v\#($0)","installed_on_request":false}"# }
      .joined(separator: ",")
    assertSourceError(.limitExceeded) {
      try HomebrewInventorySourceV2.decodeAndProject(
        Data(
          sourceWithFormulae([minimalFormulaJSON(name: "formula", installed: tooManyVersions)]).utf8
        )
      )
    }

    let installed = (0..<HomebrewInventoryLimits.maximumInstalledVersionsPerFormula)
      .map { #"{"version":"v\#($0)","installed_on_request":false}"# }
      .joined(separator: ",")
    let fullFormulaCount =
      HomebrewInventoryLimits.maximumInstalledVersionRecords
      / HomebrewInventoryLimits.maximumInstalledVersionsPerFormula + 1
    let exactFullFormulaCount =
      HomebrewInventoryLimits.maximumInstalledVersionRecords
      / HomebrewInventoryLimits.maximumInstalledVersionsPerFormula
    let exactRemainder =
      HomebrewInventoryLimits.maximumInstalledVersionRecords
      % HomebrewInventoryLimits.maximumInstalledVersionsPerFormula
    var exactFormulae = (0..<exactFullFormulaCount).map {
      minimalFormulaJSON(name: "formula-\($0)", installed: installed)
    }
    if exactRemainder > 0 {
      let remainder = (0..<exactRemainder)
        .map { #"{"version":"v\#($0)","installed_on_request":false}"# }
        .joined(separator: ",")
      exactFormulae.append(
        minimalFormulaJSON(name: "formula-remainder", installed: remainder)
      )
    }
    XCTAssertEqual(
      try HomebrewInventorySourceV2.decodeAndProject(Data(sourceWithFormulae(exactFormulae).utf8))
        .formulae.reduce(0) { $0 + $1.installed.count },
      HomebrewInventoryLimits.maximumInstalledVersionRecords
    )

    let formulae = (0..<fullFormulaCount).map {
      minimalFormulaJSON(name: "formula-\($0)", installed: installed)
    }
    assertSourceError(.limitExceeded) {
      try HomebrewInventorySourceV2.decodeAndProject(Data(sourceWithFormulae(formulae).utf8))
    }
  }

  func testDecodeAndProjectRequiresEverySelectedFieldIncludingNullableFields() {
    let sources = [
      #"""
      {"formulae":[],"casks":[{
        "token":"missing-tap","installed":"1.0","pinned":false,
        "pinned_version":null,"auto_updates":null,"outdated":false
      }]}
      """#,
      #"""
      {"formulae":[{
        "name":"missing-linked-keg","tap":null,
        "installed":[{"version":"1.0","installed_on_request":true}],
        "keg_only":false,"pinned":false,"outdated":false
      }],"casks":[]}
      """#,
    ]

    for source in sources {
      assertSourceError(.invalidSource) {
        try HomebrewInventorySourceV2.decodeAndProject(Data(source.utf8))
      }
    }
  }

  func testDecodeAndProjectUsesReleasedProtocolValidationAsFinalAuthority() {
    let invalidSources: [(String, [String])] = [
      (#"{"formulae":[],"casks":[{"token":"cask","tap":"three/part/tap","installed":"1.0","pinned":false,"pinned_version":null,"auto_updates":null,"outdated":false}]}"#, ["identity", "tap"]),
      (#"{"formulae":[{"name":"formula","tap":null,"installed":[{"version":"1.0","installed_on_request":true}],"linked_keg":"missing","keg_only":false,"pinned":false,"outdated":false}],"casks":[]}"#, ["formulae", "0", "linkedVersion"]),
      (#"{"formulae":[],"casks":[{"token":"cask","tap":null,"installed":"1.0","pinned":false,"pinned_version":"1.0","auto_updates":null,"outdated":false}]}"#, ["casks", "0", "pinnedVersion"]),
      (#"{"formulae":[{"name":"duplicate","tap":null,"installed":[{"version":"1.0","installed_on_request":true}],"linked_keg":"1.0","keg_only":false,"pinned":false,"outdated":false},{"name":"duplicate","tap":null,"installed":[{"version":"1.0","installed_on_request":true}],"linked_keg":"1.0","keg_only":false,"pinned":false,"outdated":false}],"casks":[]}"#, ["formulae", "1", "identity"]),
    ]

    for (source, path) in invalidSources {
      XCTAssertThrowsError(
        try HomebrewInventorySourceV2.decodeAndProject(Data(source.utf8))
      ) { error in
        XCTAssertEqual(
          error as? HomebrewInventorySourceError,
          .invalidProjectedContent(.init(.invalidContent, path: path))
        )
      }
    }
  }

  func testDecodeAndProjectMatchesReleasedGoldenContentHash() throws {
    let source = #"""
      {
        "formulae": [
          {"name":"shared","tap":null,"installed":[{"version":"1.0","installed_on_request":true}],"linked_keg":"1.0","keg_only":false,"pinned":false,"outdated":false},
          {"name":"vector","tap":"homebrew/core","installed":[
            {"version":"é","installed_on_request":false},
            {"version":"𐀀","installed_on_request":false},
            {"version":"quote\"backslash\\slash/","installed_on_request":true},
            {"version":"é","installed_on_request":false},
            {"version":"","installed_on_request":true}
          ],"linked_keg":"é","keg_only":false,"pinned":true,"outdated":false}
        ],
        "casks": [
          {"token":"é","tap":"z/tap","installed":"3.0","pinned":false,"pinned_version":null,"auto_updates":true,"outdated":true},
          {"token":"shared","tap":null,"installed":"1.0,build","pinned":false,"pinned_version":null,"auto_updates":null,"outdated":true},
          {"token":"é","tap":"z/tap","installed":"2.0","pinned":true,"pinned_version":"2.0","auto_updates":false,"outdated":false}
        ]
      }
      """#

    let content = try HomebrewInventorySourceV2.decodeAndProject(Data(source.utf8))

    XCTAssertNoThrow(try HomebrewInventoryConformance.validate(content))
    XCTAssertEqual(
      try HomebrewInventoryConformance.contentHash(for: content),
      "5ka93RhSp2Rz2DUxSy5IkYyYFhFnIBiP6_gR5ZyFmkc"
    )
  }

  func testSourceErrorsDoNotLeakInput() {
    let sentinel = "private-installed-package-sentinel"
    let source = #"{"formulae":[],"casks":[{"token":"\#(sentinel)"}]}"#

    XCTAssertThrowsError(
      try HomebrewInventorySourceV2.decodeAndProject(Data(source.utf8))
    ) { error in
      XCTAssertEqual(error as? HomebrewInventorySourceError, .invalidSource)
      XCTAssertFalse(String(describing: error).contains(sentinel))
      XCTAssertFalse(String(reflecting: error).contains(sentinel))
    }
  }

  func testParseVersionsExtractsExactHomebrewAndOptionalWorkbrewLines() throws {
    let withWorkbrew = Data(
      "Homebrew 6.0.14-38-g1f3abf4\nHomebrew/homebrew-core (git revision abc)\nWorkbrew 1.10.4\n"
        .utf8
    )

    XCTAssertEqual(
      try HomebrewInventorySourceV2.parseVersions(withWorkbrew),
      .init(homebrewVersion: "6.0.14-38-g1f3abf4", workbrewVersion: "1.10.4")
    )
    XCTAssertEqual(
      try HomebrewInventorySourceV2.parseVersions(Data("Homebrew 6.0.14\n".utf8)),
      .init(homebrewVersion: "6.0.14", workbrewVersion: nil)
    )
  }

  func testParseVersionsRejectsInvalidLineCardinalityAndProtocolTokens() {
    let invalidOutputs = [
      "Workbrew 1.0",
      "homebrew 1.0",
      "Homebrew 1.0\nHomebrew 2.0",
      "Homebrew 1.0\nWorkbrew 1.0\nWorkbrew 2.0",
      "Homebrew ",
      "Homebrew 1.0 beta",
      "Homebrew private-version-sentinel\u{7F}",
    ]

    for output in invalidOutputs {
      assertSourceError(.invalidVersionOutput) {
        try HomebrewInventorySourceV2.parseVersions(Data(output.utf8))
      }
    }
  }

  func testParseVersionsRejectsInvalidUTF8WithoutLeakingBytes() {
    assertSourceError(.invalidUTF8) {
      try HomebrewInventorySourceV2.parseVersions(Data([0x48, 0xFF]))
    }
  }
}

private var expectedCaskAvailability: HomebrewInventoryCatalogueAvailabilityV2 {
  .init(
    platform: expectedCataloguePlatform,
    architecture: expectedCatalogueArchitecture,
    status: expectedCataloguePlatform == "linux" ? "hard-refused" : "no-bottle",
    bottleTag: nil
  )
}

private func expectedFormulaAvailability(
  hasBottle: Bool
) -> HomebrewInventoryCatalogueAvailabilityV2 {
  .init(
    platform: expectedCataloguePlatform,
    architecture: expectedCatalogueArchitecture,
    status: hasBottle ? "bottle" : "no-bottle",
    bottleTag: hasBottle ? expectedCatalogueBottleTag : nil
  )
}

private var expectedCataloguePlatform: String {
  #if os(macOS)
  "macos"
  #else
  "linux"
  #endif
}

private var expectedCatalogueArchitecture: String {
  #if arch(arm64)
  "arm64"
  #else
  "x86_64"
  #endif
}

private var expectedCatalogueBottleTag: String {
  if expectedCataloguePlatform == "macos", expectedCatalogueArchitecture == "x86_64" {
    return "tahoe"
  }
  return "\(expectedCatalogueArchitecture)_\(expectedCataloguePlatform == "macos" ? "tahoe" : "linux")"
}

extension XCTestCase {
  fileprivate func assertSourceError(
    _ expected: HomebrewInventorySourceError,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ action: () throws -> some Any
  ) {
    XCTAssertThrowsError(try action(), file: file, line: line) { error in
      XCTAssertEqual(error as? HomebrewInventorySourceError, expected, file: file, line: line)
    }
  }

  fileprivate func sourceWithUnknownValue(_ value: String) -> Data {
    Data(#"{"formulae":[],"casks":[],"unknown":\#(value)}"#.utf8)
  }

  fileprivate func minimalCaskJSON(token: String) -> String {
    #"{"token":"\#(token)","tap":null,"installed":"1.0","pinned":false,"pinned_version":null,"auto_updates":null,"outdated":false}"#
  }

  fileprivate func minimalFormulaJSON(name: String, installed: String) -> String {
    #"{"name":"\#(name)","tap":null,"installed":[\#(installed)],"linked_keg":null,"keg_only":false,"pinned":false,"outdated":false}"#
  }

  fileprivate func sourceWithFormulae(_ formulae: [String]) -> String {
    #"{"formulae":[\#(formulae.joined(separator: ","))],"casks":[]}"#
  }
}
