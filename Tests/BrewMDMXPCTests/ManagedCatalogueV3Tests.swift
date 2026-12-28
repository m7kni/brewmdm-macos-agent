import BrewMDMProtocol
import Foundation
import Testing

@testable import BrewMDMXPC

/// Catalogue v3 adds licensed App Store items. The protocol's vectors decide which records
/// are valid; the paging rules, which no single record shows, are checked here.
struct ManagedCatalogueV3Tests {
  @Test("the protocol's v3 page and selection result decode with both kinds of item")
  func decodesVectorRecords() throws {
    let vectors = try Self.vectors()
    let response = try #require(vectors["queryResponse"] as? [String: Any])
    let page = try Self.page(response)
    #expect(page.version == .storeApps)
    #expect(page.items.map(\.displayName) == ["Synthetic Package", "Synthetic Utility"])
    #expect(page.storeItems.map(\.appStoreId) == ["1234567890", "987654321"])
    #expect(page.storeItems.map(\.requestAvailable) == [false, true])
    #expect(page.storeItems.first?.request?.state == .awaitingLicence)

    let answer = try #require(vectors["storeSelectionResult"])
    let result = try Self.encoded(answer)
    let firstItem = try #require(page.storeItems.first)
    let requested = try BrewMDMManagedCatalogueStoreSelection(firstItem)
    #expect(try BrewMDMManagedCataloguePayload.storeResult(result, for: requested).state == .awaitingLicence)
    // An answer about another app is not an answer to this request.
    let lastItem = try #require(page.storeItems.last)
    let other = try BrewMDMManagedCatalogueStoreSelection(lastItem)
    #expect(throws: BrewMDMDaemonCatalogueClientError.invalidReply) {
      try BrewMDMManagedCataloguePayload.storeResult(result, for: other)
    }
  }

  @Test("each store item case is accepted or refused as the protocol vectors say")
  func storeItemCasesMatchVectors() throws {
    let vectors = try Self.vectors()
    let cases = try #require(vectors["cases"] as? [[String: Any]]).filter { $0["record"] as? String == "storeItem" }
    #expect(cases.count >= 15)
    for item in cases {
      let value = try #require(item["value"])
      let accepted = (try? Self.page(Self.frame(storeItems: [value]))) != nil
      #expect(accepted == (item["outcome"] as? String == "accept"), "\(item["name"] as? String ?? "")")
    }
  }

  @Test("each store request case is accepted or refused as the protocol vectors say")
  func storeRequestCasesMatchVectors() throws {
    let vectors = try Self.vectors()
    let cases = try #require(vectors["cases"] as? [[String: Any]]).filter { $0["record"] as? String == "storeRequestSummary" }
    #expect(cases.count >= 12)
    let requested = try BrewMDMManagedCatalogueStoreSelection(
      itemID: "88888888-8888-4888-8888-888888888888", offerID: "99999999-9999-4999-8999-999999999999",
      appStoreID: "1234567890")
    for item in cases {
      let value = try #require(item["value"])
      let answer = try Self.encoded(["schemaVersion": 3, "request": value])
      let accepted = (try? BrewMDMManagedCataloguePayload.storeResult(answer, for: requested)) != nil
      #expect(accepted == (item["outcome"] as? String == "accept"), "\(item["name"] as? String ?? "")")
    }
  }

  @Test("a held or ended request must say why", arguments: ["on-hold", "failed"])
  func heldRequestNeedsReason(_ state: String) throws {
    var row = Self.storeItem(1)
    row["requestAvailable"] = false
    row["request"] = Self.request(1, state: state, reason: "patcher-title-held")
    #expect(try Self.page(Self.frame(storeItems: [row])).storeItems.first?.request?.reason == "patcher-title-held")
    row["request"] = Self.request(1, state: state, reason: nil)
    #expect(throws: BrewMDMDaemonCatalogueClientError.invalidReply) { try Self.page(Self.frame(storeItems: [row])) }
    // A signed package's state is not a store request state.
    row["request"] = Self.request(1, state: "awaiting-approval", reason: nil)
    #expect(throws: BrewMDMDaemonCatalogueClientError.invalidReply) { try Self.page(Self.frame(storeItems: [row])) }
  }

  @Test("the two lists are one ordered run: each ascends, no item is in both, and they share the page bound")
  func listsShareOneRun() throws {
    #expect(try Self.page(Self.frame(items: [Self.package(2)], storeItems: [Self.storeItem(1), Self.storeItem(3)])).storeItems.count == 2)
    let maximum = CatalogueLimitsV1.managedPageSizeMaximum
    let half = maximum / 2
    let full = Self.frame(items: (1...half).map(Self.package), storeItems: (half + 1...maximum).map(Self.storeItem))
    #expect(try Self.page(full).storeItems.count == maximum - half)
    let refused = [
      Self.frame(storeItems: [Self.storeItem(3), Self.storeItem(1)]),
      Self.frame(items: [Self.package(1)], storeItems: [Self.storeItem(1)]),
      Self.frame(items: (1...half).map(Self.package), storeItems: (half + 1...maximum + 1).map(Self.storeItem)),
      Self.frame(storeItems: [Self.storeItem(1).merging(["revisionId": Self.id("3", 1)]) { $1 }]),
    ]
    for frame in refused {
      #expect(throws: BrewMDMDaemonCatalogueClientError.invalidReply) { try Self.page(frame) }
    }
    var missing = Self.frame(items: [Self.package(1)])
    missing["storeItems"] = nil
    #expect(throws: BrewMDMDaemonCatalogueClientError.invalidReply) { try Self.page(missing) }
  }

  @Test("a category filter covers store items too")
  func categoryCoversStoreItems() throws {
    let query = try BrewMDMManagedCatalogueQuery(search: nil, category: "Productivity", cursor: nil)
    let matching = Self.storeItem(1).merging(["category": "Productivity"]) { $1 }
    #expect(try Self.page(Self.frame(storeItems: [matching]), for: query).storeItems.count == 1)
    #expect(throws: BrewMDMDaemonCatalogueClientError.invalidReply) {
      try Self.page(Self.frame(storeItems: [Self.storeItem(1)]), for: query)
    }
  }

  @Test("only the first page of a browse may come from an older server")
  func versionFollowsCursor() throws {
    let older: [String: Any] = ["schemaVersion": 2, "items": [Self.package(1)], "nextCursor": NSNull()]
    let newer = Self.frame(items: [Self.package(1)])
    let first = try BrewMDMManagedCatalogueQuery(search: nil, cursor: nil)
    let later = try BrewMDMManagedCatalogueQuery(search: nil, cursor: Self.cursor, version: .storeApps)
    let packages = try BrewMDMManagedCatalogueQuery(search: nil, cursor: Self.cursor, version: .packages)
    #expect(try Self.page(older, for: first).version == .packages)
    #expect(try Self.page(newer, for: later).version == .storeApps)
    #expect(try Self.page(older, for: packages).version == .packages)
    #expect(throws: BrewMDMDaemonCatalogueClientError.invalidReply) { try Self.page(older, for: later) }
    #expect(throws: BrewMDMDaemonCatalogueClientError.invalidReply) { try Self.page(newer, for: packages) }
  }

  @Test("a store selection crosses the companion's XPC call unchanged, with its own replay key")
  func storeSelectionRoundTrip() throws {
    let selection = try BrewMDMManagedCatalogueStoreSelection(
      itemID: Self.id("1", 1), offerID: Self.id("2", 1), appStoreID: "1234567890")
    let key = UUID()
    let call = BrewMDMManagedCatalogueStoreSelectionXPC(identifier: UUID(), key: key, selection: selection)
    let archive = try NSKeyedArchiver.archivedData(withRootObject: call, requiringSecureCoding: true)
    let unarchived = try NSKeyedUnarchiver.unarchivedObject(
      ofClass: BrewMDMManagedCatalogueStoreSelectionXPC.self, from: archive)
    let decoded = try #require(unarchived)
    #expect(decoded.selection == selection)
    #expect(decoded.key == key)
    #expect(decoded.identifier == call.identifier)
  }

  @Test("a store selection that the protocol refuses does not cross the XPC call", arguments: [
    ("item", "not-an-id"), ("offer", "00000000-0000-0000-0000-000000000000"), ("appStore", "0123"),
  ])
  func badStoreSelectionIsRefused(_ field: String, _ value: String) throws {
    #expect(try Self.storeSelectionCall([:]) != nil)
    #expect(try Self.storeSelectionCall([field: value]) == nil)
  }

  @Test("a store item cannot carry another item's request")
  func requestBelongsToItsItem() throws {
    var row = Self.storeItem(1)
    row["requestAvailable"] = false
    row["request"] = Self.request(1, state: "queued", reason: nil)
    #expect(try Self.page(Self.frame(storeItems: [row])).storeItems.count == 1)
    row["request"] = Self.request(2, state: "queued", reason: nil)
    #expect(throws: BrewMDMDaemonCatalogueClientError.invalidReply) { try Self.page(Self.frame(storeItems: [row])) }
  }

  @Test("a page of store items alone may have a next page")
  func storeItemsAloneContinue() throws {
    var frame = Self.frame(storeItems: [Self.storeItem(1)])
    frame["nextCursor"] = Self.cursor
    #expect(try Self.page(frame).nextCursor == Self.cursor)
  }

  private static func storeSelectionCall(
    _ changes: [String: String]
  ) throws -> BrewMDMManagedCatalogueStoreSelectionXPC? {
    let fields = ["item": id("1", 1), "offer": id("2", 1), "appStore": "1234567890"].merging(changes) { $1 }
    let archiver = NSKeyedArchiver(requiringSecureCoding: true)
    archiver.encode(UUID() as NSUUID, forKey: "identifier")
    archiver.encode(UUID() as NSUUID, forKey: "key")
    for (name, value) in fields { archiver.encode(value as NSString, forKey: name) }
    archiver.finishEncoding()
    return try BrewMDMManagedCatalogueStoreSelectionXPC(coder: NSKeyedUnarchiver(forReadingFrom: archiver.encodedData))
  }

  private static let cursor = "012345678901234567890123456789012345678901234567890123456789abcdeQ"

  private static func vectors() throws -> [String: Any] {
    try ManagedCatalogueV2VectorTests.vectors("managed-catalogue-v3")
  }

  private static func encoded(_ value: Any) throws -> Data {
    try ManagedCatalogueV2VectorTests.encoded(value)
  }

  private static func page(
    _ frame: [String: Any], for query: BrewMDMManagedCatalogueQuery? = nil
  ) throws -> BrewMDMManagedCataloguePage {
    let query = try query ?? BrewMDMManagedCatalogueQuery(search: nil, cursor: nil)
    return try BrewMDMManagedCataloguePayload.page(encoded(frame), for: query)
  }

  private static func frame(items: [Any] = [], storeItems: [Any] = []) -> [String: Any] {
    ["schemaVersion": 3, "items": items, "storeItems": storeItems, "nextCursor": NSNull()]
  }

  private static func id(_ digit: String, _ index: Int) -> String {
    let block = String(repeating: digit, count: 4)
    return "\(block)\(block)-\(block)-4\(digit)\(digit)\(digit)-8\(digit)\(digit)\(digit)-\(String(format: "%012d", index))"
  }

  private static func package(_ index: Int) -> [String: Any] {
    [
      "itemId": id("1", index), "displayName": "Synthetic Package", "offerId": id("2", index),
      "revisionId": id("3", index), "targetVersion": "2.1", "approval": "required",
      "requestAvailable": true, "request": NSNull(),
    ]
  }

  private static func storeItem(_ index: Int) -> [String: Any] {
    [
      "itemId": id("1", index), "displayName": "Synthetic Store App", "offerId": id("2", index),
      "appStoreId": "1234567890", "requestAvailable": true, "request": NSNull(),
    ]
  }

  private static func request(_ index: Int, state: String, reason: String?) -> [String: Any] {
    [
      "id": id("4", index), "source": "licensed-store", "itemId": id("1", index), "offerId": id("2", index),
      "appStoreId": "1234567890", "requestedAt": "2026-01-01T12:30:00Z", "state": state,
      "stateAt": "2026-01-01T12:30:00Z", "reason": reason.map { $0 as Any } ?? NSNull(),
    ]
  }
}
