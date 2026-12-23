import BrewMDMProtocol
import Foundation
import Testing

@testable import BrewMDMXPC

/// The companion reads managed catalogue v2 pages through the protocol's own vectors,
/// so a page the protocol accepts or refuses is accepted or refused here too.
struct ManagedCatalogueV2VectorTests {
  @Test("the protocol's v2 page, with and without item presentation, decodes")
  func decodesVectorPage() throws {
    let vectors = try Self.vectors()
    let response = try #require(vectors["queryResponse"] as? [String: Any])
    let query = try BrewMDMManagedCatalogueQuery(search: nil, cursor: nil)
    let page = try BrewMDMManagedCataloguePayload.page(Self.encoded(response), for: query)
    let expected = try #require(response["items"] as? [[String: Any]]).compactMap { $0["itemId"] as? String }
    #expect(page.items.map(\.itemId) == expected)
  }

  @Test("each v2 item case is accepted or refused as the protocol vectors say")
  func itemCasesMatchVectors() throws {
    let query = try BrewMDMManagedCatalogueQuery(search: nil, cursor: nil)
    let vectors = try Self.vectors()
    let cases = try #require(vectors["cases"] as? [[String: Any]]).filter { $0["record"] as? String == "item" }
    #expect(cases.count > 30)
    for item in cases {
      let name = try #require(item["name"] as? String)
      let value = try #require(item["value"])
      let frame = try Self.encoded(["schemaVersion": 2, "items": [value], "nextCursor": NSNull()])
      let accepted = (try? BrewMDMManagedCataloguePayload.page(frame, for: query)) != nil
      #expect(accepted == (item["outcome"] as? String == "accept"), "\(name)")
    }
  }

  @Test("each v2 query category case is accepted or refused as the protocol vectors say")
  func queryCategoryCasesMatchVectors() throws {
    let vectors = try Self.vectors()
    let sample = try #require(vectors["queryRequest"] as? [String: Any])
    let query = try BrewMDMManagedCatalogueQuery(
      search: sample["search"] as? String, category: sample["category"] as? String, cursor: nil)
    #expect(query.category == sample["category"] as? String)
    let cases = try #require(vectors["cases"] as? [[String: Any]]).filter { $0["record"] as? String == "queryRequest" }
    var checked = 0
    for item in cases {
      let value = try #require(item["value"] as? [String: Any])
      // A null or non-string category cannot be expressed in the typed query; it is wire shape only.
      guard value["category"] == nil || value["category"] is String else { continue }
      let accepted = (try? BrewMDMManagedCatalogueQuery(search: nil, category: value["category"] as? String, cursor: nil)) != nil
      #expect(accepted == (item["outcome"] as? String == "accept"), "\(item["name"] as? String ?? "")")
      checked += 1
    }
    #expect(checked >= 7)
  }

  @Test("a v1 page is refused once the companion reads v2")
  func refusesVersionOnePage() throws {
    let query = try BrewMDMManagedCatalogueQuery(search: nil, cursor: nil)
    let row = #"""
      {"itemId":"11111111-1111-4111-8111-111111111111","displayName":"Synthetic Utility",
      "offerId":"22222222-2222-4222-8222-222222222222","revisionId":"33333333-3333-4333-8333-333333333333",
      "targetVersion":"2.1","approval":"required","requestAvailable":true,"request":null}
      """#
    let versionOne = Data(#"{"schemaVersion":1,"items":[\#(row)],"nextCursor":null}"#.utf8)
    let versionTwo = Data(#"{"schemaVersion":2,"items":[\#(row)],"nextCursor":null}"#.utf8)
    #expect(try BrewMDMManagedCataloguePayload.page(versionTwo, for: query).items.count == 1)
    #expect(throws: BrewMDMDaemonCatalogueClientError.invalidReply) {
      try BrewMDMManagedCataloguePayload.page(versionOne, for: query)
    }
  }

  static func vectors(_ name: String = "managed-catalogue-v2") throws -> [String: Any] {
    let root = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let protocolRoot = ProcessInfo.processInfo.environment["BREWMDM_PROTOCOL_ROOT"]
      .map { URL(fileURLWithPath: $0) }
      ?? root.appendingPathComponent(".build/checkouts/brewmdm-protocol")
    let url = protocolRoot.appendingPathComponent("vectors/\(name).json")
    let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
    return try #require(object as? [String: Any])
  }

  static func encoded(_ value: Any) throws -> Data {
    try JSONSerialization.data(withJSONObject: value, options: [.withoutEscapingSlashes])
  }
}
