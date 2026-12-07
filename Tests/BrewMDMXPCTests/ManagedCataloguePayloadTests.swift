import BrewMDMProtocol
import Foundation
import Testing

@testable import BrewMDMXPC

struct ManagedCataloguePayloadTests {
  @Test("the maximum signed-package page with escaped reasons fits the frame")
  func decodesMaximumFrame() throws {
    let text = String(repeating: "<", count: CatalogueLimitsV1.managedTextUtf8BytesMaximum)
    let reason = String(repeating: "<", count: CatalogueLimitsV1.rejectionReasonUtf8BytesMaximum)
    let rows = (0..<CatalogueLimitsV1.managedPageSizeMaximum).map { index in
      let itemID = "11111111-1111-4111-8111-\(String(format: "%012d", index))"
      let offerID = "22222222-2222-4222-8222-222222222222"
      let revisionID = "33333333-3333-4333-8333-333333333333"
      let timestamp = "2026-01-01T12:30:00.123456789Z"
      return ManagedCatalogueItemV1(
        itemId: itemID, displayName: text, offerId: offerID, revisionId: revisionID, targetVersion: text,
        approval: .required, requestAvailable: false,
        request: .init(id: "44444444-4444-4444-8444-444444444444", source: .signedPackage,
          itemId: itemID, offerId: offerID, revisionId: revisionID, targetVersion: text, requestedAt: timestamp,
          state: .rejected, stateAt: timestamp, reason: reason)
      )
    }
    let page = ManagedCatalogueQueryResponseV1(schemaVersion: 1, items: rows, nextCursor: nil)
    let encoded = try JSONEncoder().encode(page)
    let json = try #require(String(bytes: encoded, encoding: .utf8))
    let frame = Data((json.replacingOccurrences(of: "<", with: #"\u003c"#) + "\n").utf8)
    let query = try BrewMDMManagedCatalogueQuery(search: nil, cursor: nil)
    #expect(try BrewMDMManagedCataloguePayload.page(frame, for: query) == page)
    let oversize = frame + Data(repeating: 32, count: CatalogueLimitsV1.managedPageResponseBytesMaximum - frame.count + 1)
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
      {"schemaVersion":1,"items":[\(row)], "nextCursor":null}
      """
    #expect(try BrewMDMManagedCataloguePayload.page(Data(page.utf8), for: query).items.first?.displayName == "Synthetic Utility")
    let invalid = [
      page.replacingOccurrences(of: #", "nextCursor":null"#, with: ""),
      page.replacingOccurrences(of: #""nextCursor":null"#, with: #""nextCursor":"""#),
      page.replacingOccurrences(of: #""displayName":"Synthetic Utility""#, with: #""displayName":"Synthetic Utility","display\u004eame":"Other""#),
      page.replacingOccurrences(of: #""request":null"#, with: #""request":null,"localUid":502"#),
      page.replacingOccurrences(of: #""requestAvailable":true"#, with: #""requestAvailable":1"#),
      page.replacingOccurrences(of: "[\(row)]", with: "[\(row),\(row)]"),
      #"{"schemaVersion":1,"request":null}"#,
    ]
    for frame in invalid {
      #expect(throws: BrewMDMDaemonCatalogueClientError.invalidReply) {
        try BrewMDMManagedCataloguePayload.page(Data(frame.utf8), for: query)
      }
    }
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
}
