import BrewMDMProtocol
import Foundation

/// The managed catalogue page versions the companion reads. A cursor belongs to the
/// version that issued it.
package enum BrewMDMManagedCatalogueVersion: UInt8, Equatable, Sendable {
  /// Signed packages only.
  case packages = 2
  /// Signed packages and licensed App Store apps.
  case storeApps = 3
  /// Both kinds of item, each with what the server knows is installed on this Mac.
  case installState = 4

  /// The version to browse with when a server does not know this one.
  package var older: Self? { Self(rawValue: rawValue - 1) }
}

/// What the server says about a listed item on this Mac. The companion never compares
/// versions itself.
package struct BrewMDMManagedInstall: Equatable, Sendable {
  package let state: ManagedCatalogueInstallStateV4
  package let version: String?

  package init(state: ManagedCatalogueInstallStateV4, version: String? = nil) {
    self.state = state
    self.version = version
  }
}

package struct BrewMDMManagedCatalogueQuery: Equatable, Sendable {
  package let version: BrewMDMManagedCatalogueVersion
  package let search: String?
  /// An exact category filter. Absent browses every category; it is never trimmed,
  /// because the protocol refuses an empty or untrimmed category instead of browsing.
  package let category: String?
  package let cursor: String?

  package init(
    search: String?, category: String? = nil, cursor: String?, version: BrewMDMManagedCatalogueVersion = .installState
  ) throws {
    guard search.map({ $0.utf8.count <= CatalogueLimitsV1.managedSearchUtf8BytesMaximum }) ?? true,
      category.map(BrewMDMManagedCataloguePayload.validCategory) ?? true,
      cursor.map(BrewMDMManagedCataloguePayload.validCursor) ?? true
    else { throw BrewMDMDaemonCatalogueClientError.invalidReply }
    let trimmed = search?.trimmingCharacters(in: .whitespacesAndNewlines)
    self.search = trimmed?.isEmpty == false ? trimmed : nil
    self.category = category
    self.cursor = cursor
    self.version = version
  }
}

/// A checked page of any version. A signed-package page has no store items, and only a
/// v4 page says what is installed.
package struct BrewMDMManagedCataloguePage: Equatable, Sendable {
  package let version: BrewMDMManagedCatalogueVersion
  package let items: [ManagedCatalogueItemV2]
  package let storeItems: [ManagedCatalogueStoreItemV3]
  /// Keyed by item ID. Empty for a page from a server older than v4.
  package let installs: [String: BrewMDMManagedInstall]
  package let nextCursor: String?

  package init(
    version: BrewMDMManagedCatalogueVersion, items: [ManagedCatalogueItemV2],
    storeItems: [ManagedCatalogueStoreItemV3] = [], installs: [String: BrewMDMManagedInstall] = [:],
    nextCursor: String?
  ) {
    self.version = version
    self.items = items
    self.storeItems = storeItems
    self.installs = installs
    self.nextCursor = nextCursor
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

  package init(_ item: ManagedCatalogueItemV2) throws {
    try self.init(itemID: item.itemId, offerID: item.offerId, revisionID: item.revisionId, targetVersion: item.targetVersion)
  }

  package func matches(_ request: ManagedCatalogueRequestSummaryV1) -> Bool {
    request.itemId == itemID && request.offerId == offerID && request.revisionId == revisionID
      && request.targetVersion.utf8.elementsEqual(targetVersion.utf8)
  }
}

/// A licensed App Store app as offered. The App Store supplies the version, so there is
/// no revision to bind.
package struct BrewMDMManagedCatalogueStoreSelection: Equatable, Sendable {
  package let itemID: String
  package let offerID: String
  package let appStoreID: String

  package init(itemID: String, offerID: String, appStoreID: String) throws {
    guard [itemID, offerID].allSatisfy(BrewMDMManagedCataloguePayload.validID),
      BrewMDMManagedCataloguePayload.validAppStoreID(appStoreID)
    else { throw BrewMDMDaemonCatalogueClientError.invalidReply }
    self.itemID = itemID
    self.offerID = offerID
    self.appStoreID = appStoreID
  }

  package init(_ item: ManagedCatalogueStoreItemV3) throws {
    try self.init(itemID: item.itemId, offerID: item.offerId, appStoreID: item.appStoreId)
  }

  package func matches(_ request: ManagedCatalogueStoreRequestSummaryV3) -> Bool {
    request.itemId == itemID && request.offerId == offerID && request.appStoreId == appStoreID
  }
}

package enum BrewMDMManagedCataloguePayload {
  // Only the page has the 4 MiB frame. A selection result contains one summary;
  // 32 KiB fits its maximum 4096-byte reason even escaped six-fold.
  package static let pageBytes = max(
    CatalogueLimitsV1.managedPageV2ResponseBytesMaximum, CatalogueLimitsV1.managedPageV3ResponseBytesMaximum,
    CatalogueLimitsV1.managedPageV4ResponseBytesMaximum)
  package static let resultBytes = 32 * 1024
  package static let requestBytes = 2048
  private static let itemKeys: Set<String> = [
    "itemId", "displayName", "offerId", "revisionId", "targetVersion", "approval", "requestAvailable", "request",
  ]
  // Each presentation member is optional: absent means the administrator set no value.
  private static let presentationKeys: Set<String> = ["description", "category", "iconPng"]
  private static let installOptionalKeys: Set<String> = presentationKeys.union(["installedVersion"])
  private static let summaryKeys: Set<String> = [
    "id", "source", "itemId", "offerId", "revisionId", "targetVersion", "requestedAt", "state", "stateAt", "reason",
  ]
  private static let storeItemKeys: Set<String> = [
    "itemId", "displayName", "offerId", "appStoreId", "requestAvailable", "request",
  ]
  private static let storeSummaryKeys: Set<String> = [
    "id", "source", "itemId", "offerId", "appStoreId", "requestedAt", "state", "stateAt", "reason",
  ]

  /// Reads a managed catalogue page. The first page of a browse may be older than asked for,
  /// because the daemon browses again when the server does not know the version. Every later page keeps
  /// the version of its cursor. A v1 page is refused: the companion never asks for one.
  package static func page(_ data: Data, for query: BrewMDMManagedCatalogueQuery) throws -> BrewMDMManagedCataloguePage {
    let page = try versionedPage(data)
    let categories = page.items.map(\.category) + page.storeItems.map(\.category)
    guard page.version == query.version || (page.version.rawValue < query.version.rawValue && query.cursor == nil),
      page.items.count + page.storeItems.count <= CatalogueLimitsV1.managedPageSizeMaximum,
      page.items.allSatisfy(validItem), page.storeItems.allSatisfy(validStoreItem),
      query.category.map({ category in categories.allSatisfy { sameCategory($0, category) } }) ?? true,
      ascending(page.items.map(\.itemId)), ascending(page.storeItems.map(\.itemId)),
      Set(page.items.map(\.itemId)).isDisjoint(with: page.storeItems.map(\.itemId)),
      page.nextCursor.map({ validCursor($0) && $0 != query.cursor && !categories.isEmpty }) ?? true
    else { throw BrewMDMDaemonCatalogueClientError.invalidReply }
    return page
  }

  /// Checks the exact members of the page's own version before decoding it.
  private static func versionedPage(_ data: Data) throws -> BrewMDMManagedCataloguePage {
    struct Version: Decodable { let schemaVersion: UInt8 }
    guard data.count <= pageBytes, let found = try? JSONDecoder().decode(Version.self, from: data),
      let version = BrewMDMManagedCatalogueVersion(rawValue: found.schemaVersion)
    else { throw BrewMDMDaemonCatalogueClientError.invalidReply }
    switch version {
    case .packages:
      let object = try root(
        data, keys: ["schemaVersion", "items", "nextCursor"],
        limit: CatalogueLimitsV1.managedPageV2ResponseBytesMaximum, depth: 4, version: 2)
      guard exactRows(object["items"], exactItem),
        let page = try? JSONDecoder().decode(ManagedCatalogueQueryResponseV2.self, from: data)
      else { throw BrewMDMDaemonCatalogueClientError.invalidReply }
      return .init(version: version, items: page.items, nextCursor: page.nextCursor)
    case .storeApps:
      let object = try root(
        data, keys: ["schemaVersion", "items", "storeItems", "nextCursor"],
        limit: CatalogueLimitsV1.managedPageV3ResponseBytesMaximum, depth: 4, version: 3)
      guard exactRows(object["items"], exactItem), exactRows(object["storeItems"], exactStoreItem),
        let page = try? JSONDecoder().decode(ManagedCatalogueQueryResponseV3.self, from: data)
      else { throw BrewMDMDaemonCatalogueClientError.invalidReply }
      return .init(version: version, items: page.items, storeItems: page.storeItems, nextCursor: page.nextCursor)
    case .installState:
      let object = try root(
        data, keys: ["schemaVersion", "items", "storeItems", "nextCursor"],
        limit: CatalogueLimitsV1.managedPageV4ResponseBytesMaximum, depth: 4, version: 4)
      guard exactRows(object["items"], exactInstallItem), exactRows(object["storeItems"], exactInstallStoreItem),
        let page = try? JSONDecoder().decode(ManagedCatalogueQueryResponseV4.self, from: data),
        page.items.allSatisfy({ validInstall($0.installState, $0.installedVersion, $0.requestAvailable) }),
        page.storeItems.allSatisfy({ validInstall($0.installState, $0.installedVersion, $0.requestAvailable) })
      else { throw BrewMDMDaemonCatalogueClientError.invalidReply }
      return installStatePage(page)
    }
  }

  /// Rows keep the shapes a request is made from; the install state travels beside them,
  /// so rewriting a row after a request cannot drop it.
  private static func installStatePage(_ page: ManagedCatalogueQueryResponseV4) -> BrewMDMManagedCataloguePage {
    let installs =
      page.items.map { ($0.itemId, BrewMDMManagedInstall(state: $0.installState, version: $0.installedVersion)) }
      + page.storeItems.map { ($0.itemId, BrewMDMManagedInstall(state: $0.installState, version: $0.installedVersion)) }
    return .init(
      version: .installState,
      items: page.items.map { row in
        ManagedCatalogueItemV2(
          itemId: row.itemId, displayName: row.displayName, offerId: row.offerId, revisionId: row.revisionId,
          targetVersion: row.targetVersion, approval: row.approval, requestAvailable: row.requestAvailable,
          request: row.request, description: row.description, category: row.category, iconPng: row.iconPng)
      },
      storeItems: page.storeItems.map { row in
        ManagedCatalogueStoreItemV3(
          itemId: row.itemId, displayName: row.displayName, offerId: row.offerId, appStoreId: row.appStoreId,
          requestAvailable: row.requestAvailable, request: row.request,
          description: row.description, category: row.category, iconPng: row.iconPng)
      },
      // A repeated ID is refused by the page checks; it must not trap here first.
      installs: Dictionary(installs, uniquingKeysWith: { first, _ in first }),
      nextCursor: page.nextCursor)
  }

  /// A version is only ever reported for an app the Mac has, and a current or unplaceable
  /// app is never offered.
  private static func validInstall(
    _ state: ManagedCatalogueInstallStateV4, _ version: String?, _ requestAvailable: Bool
  ) -> Bool {
    switch state {
    case .notInstalled, .unknown: version == nil
    case .updateAvailable: version.map(validText) ?? true
    case .upToDate, .installed: !requestAvailable && (version.map(validText) ?? true)
    }
  }

  package static func result(_ data: Data, for selection: BrewMDMManagedCatalogueSelection) throws -> ManagedCatalogueRequestSummaryV1 {
    let object = try root(data, keys: ["schemaVersion", "request"], limit: resultBytes, depth: 2, version: 1)
    guard exactSummary(object["request"], summaryKeys),
      let result = try? JSONDecoder().decode(ManagedCatalogueSelectionResultV1.self, from: data),
      result.schemaVersion == 1, validSummary(result.request), selection.matches(result.request)
    else { throw BrewMDMDaemonCatalogueClientError.invalidReply }
    return result.request
  }

  package static func storeResult(
    _ data: Data, for selection: BrewMDMManagedCatalogueStoreSelection
  ) throws -> ManagedCatalogueStoreRequestSummaryV3 {
    let object = try root(data, keys: ["schemaVersion", "request"], limit: resultBytes, depth: 2, version: 3)
    guard exactSummary(object["request"], storeSummaryKeys),
      let result = try? JSONDecoder().decode(ManagedCatalogueStoreSelectionResultV3.self, from: data),
      validStoreSummary(result.request), selection.matches(result.request)
    else { throw BrewMDMDaemonCatalogueClientError.invalidReply }
    return result.request
  }

  private static func ascending(_ ids: [String]) -> Bool {
    zip(ids, ids.dropFirst()).allSatisfy { $0.0 < $0.1 }
  }

  /// Apple's numeric identifier: a decimal string with no sign and no leading zero.
  fileprivate static func validAppStoreID(_ value: String) -> Bool {
    let digits = value.utf8
    return !digits.isEmpty && digits.count <= CatalogueLimitsV1.managedAppStoreIdUtf8BytesMaximum
      && digits.first != 48 && digits.allSatisfy { (48...57).contains($0) }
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

  fileprivate static func validCategory(_ value: String) -> Bool {
    value.utf8.count <= CatalogueLimitsV1.managedCategoryUtf8BytesMaximum
      && validPresentationText(value) { !isControl($0) }
  }

  /// The protocol compares categories by code point, without normalisation; Swift's
  /// String equality is canonical equivalence, so compare the UTF-8 bytes.
  fileprivate static func sameCategory(_ lhs: String?, _ rhs: String?) -> Bool {
    switch (lhs, rhs) {
    case (nil, nil): true
    case (let lhs?, let rhs?): lhs.utf8.elementsEqual(rhs.utf8)
    default: false
    }
  }

  private static func validItem(_ item: ManagedCatalogueItemV2) -> Bool {
    (try? BrewMDMManagedCatalogueSelection(item)) != nil && validText(item.displayName)
      && (item.request.map { $0.itemId == item.itemId && validSummary($0) } ?? true)
      && validPresentation(description: item.description, category: item.category, iconPng: item.iconPng)
  }

  private static func validStoreItem(_ item: ManagedCatalogueStoreItemV3) -> Bool {
    (try? BrewMDMManagedCatalogueStoreSelection(item)) != nil && validText(item.displayName)
      && (item.request.map { $0.itemId == item.itemId && validStoreSummary($0) } ?? true)
      && validPresentation(description: item.description, category: item.category, iconPng: item.iconPng)
  }

  private static func validPresentation(description: String?, category: String?, iconPng: String?) -> Bool {
    (description.map(validDescription) ?? true) && (category.map(validCategory) ?? true)
      && (iconPng.map(validIcon) ?? true)
  }

  private static func exactRows(_ value: Any?, _ exact: ([String: Any]) -> Bool) -> Bool {
    guard let rows = value as? [[String: Any]] else { return false }
    return rows.count <= CatalogueLimitsV1.managedPageSizeMaximum && rows.allSatisfy(exact)
  }

  private static func exactItem(_ row: [String: Any]) -> Bool {
    exactRow(row, keys: itemKeys, summary: summaryKeys)
  }

  private static func exactStoreItem(_ row: [String: Any]) -> Bool {
    exactRow(row, keys: storeItemKeys, summary: storeSummaryKeys)
  }

  private static func exactInstallItem(_ row: [String: Any]) -> Bool {
    exactRow(row, keys: itemKeys.union(["installState"]), optional: installOptionalKeys, summary: summaryKeys)
  }

  private static func exactInstallStoreItem(_ row: [String: Any]) -> Bool {
    exactRow(row, keys: storeItemKeys.union(["installState"]), optional: installOptionalKeys, summary: storeSummaryKeys)
  }

  private static func exactRow(
    _ row: [String: Any], keys required: Set<String>, optional: Set<String> = presentationKeys, summary: Set<String>
  ) -> Bool {
    let keys = Set(row.keys)
    return required.isSubset(of: keys) && keys.isSubset(of: required.union(optional))
      && (row["request"] is NSNull || exactSummary(row["request"], summary))
  }

  private static func validDescription(_ value: String) -> Bool {
    value.utf8.count <= CatalogueLimitsV1.managedDescriptionUtf8BytesMaximum
      && validPresentationText(value) { $0 == "\n" || !isControl($0) }
  }

  /// Present presentation text is never empty and has no leading or trailing Unicode White_Space.
  private static func validPresentationText(_ value: String, allows: (Unicode.Scalar) -> Bool) -> Bool {
    guard let first = value.unicodeScalars.first, let last = value.unicodeScalars.last else { return false }
    return !first.properties.isWhitespace && !last.properties.isWhitespace && value.unicodeScalars.allSatisfy(allows)
  }

  private static func isControl(_ scalar: Unicode.Scalar) -> Bool {
    scalar.value < 0x20 || (0x7F...0x9F).contains(scalar.value)
  }

  /// Canonical padded standard base64 of a PNG whose header sizes are within the limits.
  /// Re-encoding the decoded bytes refuses line breaks, the URL-safe alphabet, a data: prefix,
  /// missing padding and non-zero padding bits in one comparison.
  private static func validIcon(_ value: String) -> Bool {
    let encodedMaximum = (CatalogueLimitsV1.managedIconPngBytesMaximum + 2) / 3 * 4
    guard value.utf8.count <= encodedMaximum, let data = Data(base64Encoded: value),
      data.base64EncodedString() == value, data.count <= CatalogueLimitsV1.managedIconPngBytesMaximum,
      data.count >= 24
    else { return false }
    let bytes = Array(data)
    let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    guard bytes[0..<8].elementsEqual(signature), bytes[12..<16].elementsEqual(Array("IHDR".utf8)) else { return false }
    let width = bytes[16..<20].reduce(0) { $0 << 8 | Int($1) }
    let height = bytes[20..<24].reduce(0) { $0 << 8 | Int($1) }
    let pixels = 1...CatalogueLimitsV1.managedIconDimensionPixelsMaximum
    return pixels.contains(width) && pixels.contains(height)
  }

  private static func exactSummary(_ value: Any?, _ keys: Set<String>) -> Bool {
    guard let value = value as? [String: Any] else { return false }
    return Set(value.keys) == keys
  }

  private static func validSummary(_ request: ManagedCatalogueRequestSummaryV1) -> Bool {
    [request.id, request.itemId, request.offerId, request.revisionId].allSatisfy(validID)
      && validText(request.targetVersion) && validTimestamp(request.requestedAt) && validTimestamp(request.stateAt)
      && (request.reason.map(validReason) ?? (request.state != .rejected))
  }

  private static func validStoreSummary(_ request: ManagedCatalogueStoreRequestSummaryV3) -> Bool {
    [request.id, request.itemId, request.offerId].allSatisfy(validID)
      && validAppStoreID(request.appStoreId) && validTimestamp(request.requestedAt) && validTimestamp(request.stateAt)
      && (request.reason.map(validReason) ?? (request.state != .onHold && request.state != .failed))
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

  private static func root(_ data: Data, keys: Set<String>, limit: Int, depth: Int, version: UInt8) throws -> [String: Any] {
    guard data.count <= limit, String(data: data, encoding: .utf8) != nil,
      ManagedCatalogueJSONMembers.valid(data, depth: depth, version: version),
      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      Set(object.keys) == keys
    else { throw BrewMDMDaemonCatalogueClientError.invalidReply }
    return object
  }
}

/// Foundation checks JSON grammar and field types, but both decoders can discard duplicate
/// keys. Walk the original member names (including escapes) before either decoder sees them.
private enum ManagedCatalogueJSONMembers {
  static func valid(_ data: Data, depth: Int, version: UInt8) -> Bool {
    let bytes = Array(data)
    var frames: [Set<String>?] = []
    var arraySeparators = 0
    var index = 0
    while index < bytes.count {
      switch bytes[index] {
      case 123: // {
        guard frames.count < depth else { return false }
        frames.append([])
      case 91: // [ - only the page's top-level item lists can be arrays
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
          guard addMember(bytes, name: start...end, colon: next, version: version, frames: &frames) else { return false }
        }
      default:
        break
      }
      index += 1
    }
    return frames.isEmpty
  }

  private static func addMember(
    _ bytes: [UInt8], name: ClosedRange<Int>, colon: Int, version: UInt8, frames: inout [Set<String>?]
  ) -> Bool {
    // The longest member name is shorter than 32 bytes even before JSON escaping,
    // and a v4 signed-package item, with thirteen members, is the widest record.
    guard name.count <= 193, let frame = frames.indices.last, frames[frame] != nil,
      let key = try? JSONDecoder().decode(String.self, from: Data(bytes[name])),
      (frames[frame]?.count ?? 0) < 13
    else { return false }
    if key == "schemaVersion" {
      let value = afterWhitespace(bytes, from: colon + 1)
      guard value + 1 < bytes.count, bytes[value] == 48 + version,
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
