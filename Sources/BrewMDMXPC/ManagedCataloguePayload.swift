import BrewMDMProtocol
import Foundation

package struct BrewMDMManagedCatalogueQuery: Equatable, Sendable {
  package let search: String?
  package let cursor: String?

  package init(search: String?, cursor: String?) throws {
    guard search.map({ $0.utf8.count <= CatalogueLimitsV1.managedSearchUtf8BytesMaximum }) ?? true,
      cursor.map(BrewMDMManagedCataloguePayload.validCursor) ?? true
    else { throw BrewMDMDaemonCatalogueClientError.invalidReply }
    let trimmed = search?.trimmingCharacters(in: .whitespacesAndNewlines)
    self.search = trimmed?.isEmpty == false ? trimmed : nil
    self.cursor = cursor
  }
}

package struct BrewMDMManagedCatalogueSelection: Equatable, Sendable {
  package let itemID: String
  package let offerID: String
  package let revisionID: String
  package let targetVersion: String

  package init(itemID: String, offerID: String, revisionID: String, targetVersion: String) throws {
    guard [itemID, offerID, revisionID].allSatisfy(BrewMDMManagedCataloguePayload.validID),
      BrewMDMManagedCataloguePayload.validText(targetVersion)
    else { throw BrewMDMDaemonCatalogueClientError.invalidReply }
    self.itemID = itemID
    self.offerID = offerID
    self.revisionID = revisionID
    self.targetVersion = targetVersion
  }

  package init(_ item: ManagedCatalogueItemV1) throws {
    try self.init(itemID: item.itemId, offerID: item.offerId, revisionID: item.revisionId, targetVersion: item.targetVersion)
  }

  package func matches(_ request: ManagedCatalogueRequestSummaryV1) -> Bool {
    request.itemId == itemID && request.offerId == offerID && request.revisionId == revisionID
      && request.targetVersion.utf8.elementsEqual(targetVersion.utf8)
  }
}

package enum BrewMDMManagedCataloguePayload {
  // Only the page has the 2 MiB frame. A selection result contains one summary;
  // 32 KiB fits its maximum 4096-byte reason even escaped six-fold.
  package static let pageBytes = CatalogueLimitsV1.managedPageResponseBytesMaximum
  package static let resultBytes = 32 * 1024
  package static let requestBytes = 2048
  private static let itemKeys: Set<String> = [
    "itemId", "displayName", "offerId", "revisionId", "targetVersion", "approval", "requestAvailable", "request",
  ]
  private static let summaryKeys: Set<String> = [
    "id", "source", "itemId", "offerId", "revisionId", "targetVersion", "requestedAt", "state", "stateAt", "reason",
  ]

  package static func page(_ data: Data, for query: BrewMDMManagedCatalogueQuery) throws -> ManagedCatalogueQueryResponseV1 {
    let object = try root(data, keys: ["schemaVersion", "items", "nextCursor"], limit: pageBytes, depth: 4)
    guard let rows = object["items"] as? [[String: Any]], rows.count <= CatalogueLimitsV1.managedPageSizeMaximum,
      rows.allSatisfy({ Set($0.keys) == itemKeys && ($0["request"] is NSNull || exactSummary($0["request"])) }),
      let page = try? JSONDecoder().decode(ManagedCatalogueQueryResponseV1.self, from: data),
      page.schemaVersion == 1, page.items.allSatisfy(validItem),
      zip(page.items, page.items.dropFirst()).allSatisfy({ $0.0.itemId < $0.1.itemId }),
      page.nextCursor.map({ validCursor($0) && $0 != query.cursor && !page.items.isEmpty }) ?? true
    else { throw BrewMDMDaemonCatalogueClientError.invalidReply }
    return page
  }

  package static func result(_ data: Data, for selection: BrewMDMManagedCatalogueSelection) throws -> ManagedCatalogueRequestSummaryV1 {
    let object = try root(data, keys: ["schemaVersion", "request"], limit: resultBytes, depth: 2)
    guard exactSummary(object["request"]),
      let result = try? JSONDecoder().decode(ManagedCatalogueSelectionResultV1.self, from: data),
      result.schemaVersion == 1, validSummary(result.request), selection.matches(result.request)
    else { throw BrewMDMDaemonCatalogueClientError.invalidReply }
    return result.request
  }

  fileprivate static func validID(_ value: String) -> Bool {
    value != "00000000-0000-0000-0000-000000000000" && UUID(uuidString: value)?.uuidString.lowercased() == value
  }

  fileprivate static func validText(_ value: String) -> Bool {
    !value.isEmpty && value.utf8.count <= CatalogueLimitsV1.managedTextUtf8BytesMaximum
  }

  fileprivate static func validCursor(_ cursor: String) -> Bool {
    guard cursor.utf8.count == CatalogueLimitsV1.managedCursorUtf8Bytes else { return false }
    // The final symbol of the unpadded 49-byte frame has only two significant bits.
    return cursor.utf8.last.map { [65, 81, 103, 119].contains($0) } == true
      && cursor.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }
  }

  private static func validItem(_ item: ManagedCatalogueItemV1) -> Bool {
    (try? BrewMDMManagedCatalogueSelection(item)) != nil && validText(item.displayName)
      && (item.request.map { $0.itemId == item.itemId && validSummary($0) } ?? true)
  }

  private static func exactSummary(_ value: Any?) -> Bool {
    guard let value = value as? [String: Any] else { return false }
    return Set(value.keys) == summaryKeys
  }

  private static func validSummary(_ request: ManagedCatalogueRequestSummaryV1) -> Bool {
    [request.id, request.itemId, request.offerId, request.revisionId].allSatisfy(validID)
      && validText(request.targetVersion) && validTimestamp(request.requestedAt) && validTimestamp(request.stateAt)
      && (request.reason.map(validReason) ?? (request.state != .rejected))
  }

  private static func validReason(_ value: String) -> Bool {
    !value.isEmpty && value.utf8.count <= CatalogueLimitsV1.rejectionReasonUtf8BytesMaximum
      && !value.utf8.contains { $0 < 32 || $0 == 127 }
  }

  private static func validTimestamp(_ value: String) -> Bool {
    guard value.utf8.count <= 30, value.range(
      of: #"\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,9})?Z\z"#,
      options: .regularExpression
    ) != nil else { return false }
    let format = Date.ISO8601FormatStyle(includingFractionalSeconds: value.contains("."))
    return (try? format.parse(value)) != nil
  }

  private static func root(_ data: Data, keys: Set<String>, limit: Int, depth: Int) throws -> [String: Any] {
    guard data.count <= limit, String(data: data, encoding: .utf8) != nil,
      ManagedCatalogueJSONMembers.valid(data, depth: depth),
      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      Set(object.keys) == keys
    else { throw BrewMDMDaemonCatalogueClientError.invalidReply }
    return object
  }
}

/// Foundation checks JSON grammar and field types, but both decoders can discard duplicate
/// keys. Walk the original member names (including escapes) before either decoder sees them.
private enum ManagedCatalogueJSONMembers {
  static func valid(_ data: Data, depth: Int) -> Bool {
    let bytes = Array(data)
    var frames: [Set<String>?] = []
    var arraySeparators = 0
    var index = 0
    while index < bytes.count {
      switch bytes[index] {
      case 123: // {
        guard frames.count < depth else { return false }
        frames.append([])
      case 91: // [ - only the page's top-level items can be an array
        guard depth == 4, frames.count == 1 else { return false }
        arraySeparators = 0
        frames.append(nil)
      case 44: // ,
        if let frame = frames.indices.last, frames[frame] == nil {
          arraySeparators += 1
          guard arraySeparators < CatalogueLimitsV1.managedPageSizeMaximum else { return false }
        }
      case 125, 93: // } or ]
        guard !frames.isEmpty else { return false }
        frames.removeLast()
      case 34: // quoted string
        let start = index
        guard let end = endOfString(bytes, after: index + 1) else { return false }
        index = end
        let next = afterWhitespace(bytes, from: end + 1)
        if next < bytes.count, bytes[next] == 58 {
          guard addMember(bytes, from: start, through: end, colon: next, frames: &frames) else { return false }
        }
      default:
        break
      }
      index += 1
    }
    return frames.isEmpty
  }

  private static func addMember(
    _ bytes: [UInt8], from start: Int, through end: Int, colon: Int, frames: inout [Set<String>?]
  ) -> Bool {
    // The longest member name is shorter than 32 bytes even before JSON escaping.
    guard end - start <= 192, let frame = frames.indices.last, frames[frame] != nil,
      let key = try? JSONDecoder().decode(String.self, from: Data(bytes[start...end])),
      (frames[frame]?.count ?? 0) < 10
    else { return false }
    if key == "schemaVersion" {
      let value = afterWhitespace(bytes, from: colon + 1)
      guard value + 1 < bytes.count, bytes[value] == 49,
        [9, 10, 13, 32, 44, 125].contains(bytes[value + 1])
      else { return false }
    }
    return frames[frame]?.insert(key).inserted == true
  }

  private static func endOfString(_ bytes: [UInt8], after start: Int) -> Int? {
    var index = start
    while index < bytes.count {
      if bytes[index] == 34 { return index }
      index += bytes[index] == 92 ? 2 : 1
    }
    return nil
  }

  private static func afterWhitespace(_ bytes: [UInt8], from start: Int) -> Int {
    var index = start
    while index < bytes.count, [9, 10, 13, 32].contains(bytes[index]) { index += 1 }
    return index
  }
}
