import BrewMDMProtocol
import Foundation
import Testing

@testable import BrewMDMXPC

struct ManagedCataloguePayloadTests {
  @Test("the maximum signed-package page with escaped text and full presentation fits the frame")
  func decodesMaximumFrame() throws {
    let text = String(repeating: "<", count: CatalogueLimitsV1.managedTextUtf8BytesMaximum)
    let reason = String(repeating: "<", count: CatalogueLimitsV1.rejectionReasonUtf8BytesMaximum)
    let description = String(repeating: "<", count: CatalogueLimitsV1.managedDescriptionUtf8BytesMaximum)
    let category = String(repeating: "<", count: CatalogueLimitsV1.managedCategoryUtf8BytesMaximum)
    let icon = Self.png(width: CatalogueLimitsV1.managedIconDimensionPixelsMaximum,
      height: CatalogueLimitsV1.managedIconDimensionPixelsMaximum, bytes: CatalogueLimitsV1.managedIconPngBytesMaximum)
    let rows = (0..<CatalogueLimitsV1.managedPageSizeMaximum).map { index in
      let itemID = "11111111-1111-4111-8111-\(String(format: "%012d", index))"
      let offerID = "22222222-2222-4222-8222-222222222222"
      let revisionID = "33333333-3333-4333-8333-333333333333"
      let timestamp = "2026-01-01T12:30:00.123456789Z"
      return ManagedCatalogueItemV2(
        itemId: itemID, displayName: text, offerId: offerID, revisionId: revisionID, targetVersion: text,
        approval: .required, requestAvailable: false,
        request: .init(id: "44444444-4444-4444-8444-444444444444", source: .signedPackage,
          itemId: itemID, offerId: offerID, revisionId: revisionID, targetVersion: text, requestedAt: timestamp,
          state: .rejected, stateAt: timestamp, reason: reason),
        description: description, category: category, iconPng: icon
      )
    }
    let page = ManagedCatalogueQueryResponseV2(schemaVersion: 2, items: rows, nextCursor: nil)
    let encoded = try JSONEncoder().encode(page)
    let json = try #require(String(bytes: encoded, encoding: .utf8))
    let frame = Data((json.replacingOccurrences(of: "<", with: #"\u003c"#) + "\n").utf8)
    let query = try BrewMDMManagedCatalogueQuery(search: nil, cursor: nil)
    #expect(
      try BrewMDMManagedCataloguePayload.page(frame, for: query)
        == BrewMDMManagedCataloguePage(version: .packages, items: rows, nextCursor: nil))
    #expect(frame.count > CatalogueLimitsV1.managedPageResponseBytesMaximum)
    let oversize = frame + Data(repeating: 32, count: CatalogueLimitsV1.managedPageV2ResponseBytesMaximum - frame.count + 1)
    #expect(throws: BrewMDMDaemonCatalogueClientError.invalidReply) {
      try BrewMDMManagedCataloguePayload.page(oversize, for: query)
    }
  }

  @Test("malformed pages and mixed or private records never become available")
  func rejectsMalformedPages() throws {
    let query = try BrewMDMManagedCatalogueQuery(search: nil, cursor: nil)
    let row = #"""
      {"itemId":"11111111-1111-4111-8111-111111111111","displayName":"Synthetic Utility",
      "offerId":"22222222-2222-4222-8222-222222222222","revisionId":"33333333-3333-4333-8333-333333333333",
      "targetVersion":"2.1","approval":"required","requestAvailable":true,"request":null}
      """#
    let page = """
      {"schemaVersion":2,"items":[\(row)], "nextCursor":null}
      """
    #expect(try BrewMDMManagedCataloguePayload.page(Data(page.utf8), for: query).items.first?.displayName == "Synthetic Utility")
    let invalid = [
      page.replacingOccurrences(of: #", "nextCursor":null"#, with: ""),
      page.replacingOccurrences(of: #""nextCursor":null"#, with: #""nextCursor":"""#),
      page.replacingOccurrences(of: #""displayName":"Synthetic Utility""#, with: #""displayName":"Synthetic Utility","display\u004eame":"Other""#),
      page.replacingOccurrences(of: #""request":null"#, with: #""request":null,"localUid":502"#),
      page.replacingOccurrences(of: #""requestAvailable":true"#, with: #""requestAvailable":1"#),
      page.replacingOccurrences(of: "[\(row)]", with: "[\(row),\(row)]"),
      #"{"schemaVersion":2,"request":null}"#,
      page.replacingOccurrences(of: #""schemaVersion":2"#, with: #""schemaVersion":1"#),
      page.replacingOccurrences(of: #""request":null"#, with: #""request":null,"iconUrl":"https://example.invalid/i.png""#),
    ]
    for frame in invalid {
      #expect(throws: BrewMDMDaemonCatalogueClientError.invalidReply) {
        try BrewMDMManagedCataloguePayload.page(Data(frame.utf8), for: query)
      }
    }
  }

  @Test("a category-filtered page holds only that category, compared by code point")
  func filteredPageMatchesCategory() throws {
    func frame(_ category: String?) -> Data {
      let member = category.map { #","category":"\#($0)""# } ?? ""
      return Data(#"""
        {"schemaVersion":2,"items":[{"itemId":"11111111-1111-4111-8111-111111111111","displayName":"Synthetic Utility",
        "offerId":"22222222-2222-4222-8222-222222222222","revisionId":"33333333-3333-4333-8333-333333333333",
        "targetVersion":"2.1","approval":"required","requestAvailable":true,"request":null\#(member)}],"nextCursor":null}
        """#.utf8)
    }
    let filtered = try BrewMDMManagedCatalogueQuery(search: nil, category: "Caf\u{E9}", cursor: nil)
    #expect(try BrewMDMManagedCataloguePayload.page(frame("Caf\u{E9}"), for: filtered).items.first?.category == "Caf\u{E9}")
    let browse = try BrewMDMManagedCatalogueQuery(search: nil, cursor: nil)
    #expect(try BrewMDMManagedCataloguePayload.page(frame("Utilities"), for: browse).items.count == 1)
    // A decomposed accent is canonically equal in Swift but a different category on the wire.
    for other in ["Utilities", "Cafe\u{301}", nil] {
      #expect(throws: BrewMDMDaemonCatalogueClientError.invalidReply) {
        try BrewMDMManagedCataloguePayload.page(frame(other), for: filtered)
      }
    }
  }

  @Test("the category filter crosses the companion's XPC call unchanged")
  func queryRoundTripKeepsCategory() throws {
    let query = try BrewMDMManagedCatalogueQuery(search: " Synthetic ", category: "Productivity", cursor: nil)
    let call = BrewMDMManagedCatalogueQueryXPC(identifier: UUID(), query: query)
    let archive = try NSKeyedArchiver.archivedData(withRootObject: call, requiringSecureCoding: true)
    let unarchived = try NSKeyedUnarchiver.unarchivedObject(ofClass: BrewMDMManagedCatalogueQueryXPC.self, from: archive)
    let decoded = try #require(unarchived)
    #expect(decoded.query.category == "Productivity")
    #expect(decoded.query.search == "Synthetic")
    #expect(decoded.query.version == .installState)
  }

  @Test("a call from a companion that predates App Store items is read as a signed-package query")
  func queryWithoutVersionReadsPackages() throws {
    let archiver = NSKeyedArchiver(requiringSecureCoding: true)
    archiver.encode(UUID() as NSUUID, forKey: "identifier")
    archiver.encode("Synthetic" as NSString, forKey: "search")
    archiver.finishEncoding()
    let unarchiver = try NSKeyedUnarchiver(forReadingFrom: archiver.encodedData)
    let decoded = try #require(BrewMDMManagedCatalogueQueryXPC(coder: unarchiver))
    #expect(decoded.query.version == .packages)
    #expect(decoded.query.search == "Synthetic")
  }

  // 259 and -253 would read as version 3 if the number were cut to one byte.
  @Test("a query that names a version this daemon does not know is refused", arguments: [1, 5, 259, -253])
  func queryWithUnknownVersionIsRefused(_ version: Int) throws {
    #expect(try Self.query(version: 3)?.query.version == .storeApps)
    #expect(try Self.query(version: version) == nil)
  }

  private static func query(version: Int) throws -> BrewMDMManagedCatalogueQueryXPC? {
    let archiver = NSKeyedArchiver(requiringSecureCoding: true)
    archiver.encode(UUID() as NSUUID, forKey: "identifier")
    archiver.encode(version, forKey: "version")
    archiver.finishEncoding()
    return try BrewMDMManagedCatalogueQueryXPC(coder: NSKeyedUnarchiver(forReadingFrom: archiver.encodedData))
  }

  @Test("the replay key and per-exchange reply identifier stay separate")
  func selectionRoundTripUsesDistinctIdentifiers() throws {
    let selection = try BrewMDMManagedCatalogueSelection(
      itemID: "11111111-1111-4111-8111-111111111111", offerID: "22222222-2222-4222-8222-222222222222",
      revisionID: "33333333-3333-4333-8333-333333333333", targetVersion: "2.1"
    )
    let key = UUID()
    let call = BrewMDMManagedCatalogueSelectionXPC(identifier: UUID(), key: key, selection: selection)
    let archive = try NSKeyedArchiver.archivedData(withRootObject: call, requiringSecureCoding: true)
    let unarchived = try NSKeyedUnarchiver.unarchivedObject(ofClass: BrewMDMManagedCatalogueSelectionXPC.self, from: archive)
    let decoded = try #require(unarchived)
    #expect(decoded.selection == selection)
    #expect(decoded.key == key)
    let old = BrewMDMDaemonCatalogueXPCReply(requestIdentifier: decoded.identifier, outcome: .available, payload: Data())
    #expect(throws: BrewMDMDaemonCatalogueClientError.replyMismatch) {
      try BrewMDMDaemonCatalogueReplyValidator.payload(old, for: UUID())
    }
  }

  /// A PNG signature and image header with the given size, padded to the given byte count.
  static func png(width: Int, height: Int, bytes: Int) -> String {
    func big(_ value: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> (24 - 8 * $0)) } }
    var data: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + big(13) + Array("IHDR".utf8)
    data += big(width) + big(height)
    data += [UInt8](repeating: 0, count: bytes - data.count)
    return Data(data).base64EncodedString()
  }
}
