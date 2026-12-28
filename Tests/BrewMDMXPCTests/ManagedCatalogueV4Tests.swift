import BrewMDMProtocol
import Foundation
import Testing

@testable import BrewMDMXPC

/// Catalogue v4 adds what the server knows is installed. The protocol's vectors decide
/// which rows are valid.
struct ManagedCatalogueV4Tests {
  @Test("the protocol's v4 page decodes with each row's install state, the widest row included")
  func decodesVectorPage() throws {
    let response = try #require(try Self.vectors()["queryResponse"] as? [String: Any])
    let rows = try #require(response["items"] as? [[String: Any]])
    // Thirteen members: the member walker must not refuse a full v4 package row.
    #expect(rows.first?.count == 13)
    let page = try Self.page(response)
    #expect(page.version == .installState)
    #expect(page.items.map(\.displayName) == ["Synthetic Package", "Synthetic Utility"])
    #expect(page.storeItems.map(\.appStoreId) == ["1234567890", "987654321"])
    let states = (page.items.map(\.itemId) + page.storeItems.map(\.itemId)).map { page.installs[$0] }
    #expect(states == [
      .init(state: .updateAvailable, version: "2.0"), .init(state: .notInstalled),
      .init(state: .unknown), .init(state: .upToDate, version: "3.4"),
    ])
  }

  @Test("each v4 row case is accepted or refused as the protocol vectors say", arguments: ["item", "storeItem"])
  func rowCasesMatchVectors(_ record: String) throws {
    let cases = try #require(try Self.vectors()["cases"] as? [[String: Any]]).filter { $0["record"] as? String == record }
    #expect(cases.count >= 18)
    for item in cases {
      let value = try #require(item["value"])
      let frame: [String: Any] = [
        "schemaVersion": 4, "items": record == "item" ? [value] : [], "storeItems": record == "item" ? [] : [value],
        "nextCursor": NSNull(),
      ]
      let accepted = (try? Self.page(frame)) != nil
      #expect(accepted == (item["outcome"] as? String == "accept"), "\(item["name"] as? String ?? "")")
    }
  }

  @Test("a first v4 query may be answered by an older server, without install state")
  func olderPagesHaveNoInstallState() throws {
    let older: [[String: Any]] = [
      ["schemaVersion": 3, "items": [], "storeItems": [], "nextCursor": NSNull()],
      ["schemaVersion": 2, "items": [], "nextCursor": NSNull()],
    ]
    let later = try BrewMDMManagedCatalogueQuery(
      search: nil, cursor: "012345678901234567890123456789012345678901234567890123456789abcdeQ")
    for frame in older {
      #expect(try Self.page(frame).installs.isEmpty)
      #expect(throws: BrewMDMDaemonCatalogueClientError.invalidReply) { try Self.page(frame, for: later) }
    }
  }

  @Test("the v4 version crosses the companion's XPC call")
  func queryRoundTripKeepsVersion() throws {
    let query = try BrewMDMManagedCatalogueQuery(search: nil, cursor: nil)
    let call = BrewMDMManagedCatalogueQueryXPC(identifier: UUID(), query: query)
    let archive = try NSKeyedArchiver.archivedData(withRootObject: call, requiringSecureCoding: true)
    let unarchived = try NSKeyedUnarchiver.unarchivedObject(ofClass: BrewMDMManagedCatalogueQueryXPC.self, from: archive)
    #expect(try #require(unarchived).query.version == .installState)
  }

  private static func vectors() throws -> [String: Any] {
    try ManagedCatalogueV2VectorTests.vectors("managed-catalogue-v4")
  }

  private static func page(
    _ frame: [String: Any], for query: BrewMDMManagedCatalogueQuery? = nil
  ) throws -> BrewMDMManagedCataloguePage {
    let query = try query ?? BrewMDMManagedCatalogueQuery(search: nil, cursor: nil)
    return try BrewMDMManagedCataloguePayload.page(ManagedCatalogueV2VectorTests.encoded(frame), for: query)
  }
}
