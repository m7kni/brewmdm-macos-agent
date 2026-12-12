import BrewMDMProtocol
import Foundation

package protocol BrewMDMManagedCatalogueSubmitting: Sendable {
  func managedCatalogue(_ query: BrewMDMManagedCatalogueQuery, for user: BrewMDMLocalMacOSUser)
    async -> BrewMDMDaemonCataloguePayloadResult
  func requestManagedPackage(
    _ selection: BrewMDMManagedCatalogueSelection, key: UUID, for user: BrewMDMLocalMacOSUser
  ) async -> BrewMDMDaemonCataloguePayloadResult
}

package protocol BrewMDMManagedCatalogueRequesting: Sendable {
  func managedCatalogue(_ query: BrewMDMManagedCatalogueQuery) async throws -> ManagedCatalogueQueryResponseV2
  func requestManagedPackage(_ selection: BrewMDMManagedCatalogueSelection, key: UUID) async throws -> ManagedCatalogueRequestSummaryV1
}

public final class BrewMDMManagedCatalogueQueryXPC: NSObject, NSSecureCoding {
  public static let supportsSecureCoding = true
  let identifier: UUID
  let query: BrewMDMManagedCatalogueQuery

  init(identifier: UUID, query: BrewMDMManagedCatalogueQuery) {
    self.identifier = identifier
    self.query = query
  }

  public required init?(coder: NSCoder) {
    guard let identifier = coder.decodeObject(of: NSUUID.self, forKey: "identifier") as UUID?,
      let search = Self.optionalString(coder, key: "search"),
      let category = Self.optionalString(coder, key: "category"),
      let cursor = Self.optionalString(coder, key: "cursor"),
      let query = try? BrewMDMManagedCatalogueQuery(search: search, category: category, cursor: cursor)
    else { return nil }
    self.identifier = identifier
    self.query = query
  }

  public func encode(with coder: NSCoder) {
    coder.encode(identifier as NSUUID, forKey: "identifier")
    if let search = query.search { coder.encode(search as NSString, forKey: "search") }
    if let category = query.category { coder.encode(category as NSString, forKey: "category") }
    if let cursor = query.cursor { coder.encode(cursor as NSString, forKey: "cursor") }
  }

  private static func optionalString(_ coder: NSCoder, key: String) -> String?? {
    guard coder.containsValue(forKey: key) else { return .some(nil) }
    guard let value = coder.decodeObject(of: NSString.self, forKey: key) as String? else { return nil }
    return .some(value)
  }
}

public final class BrewMDMManagedCatalogueSelectionXPC: NSObject, NSSecureCoding {
  public static let supportsSecureCoding = true
  let identifier: UUID
  let key: UUID
  let selection: BrewMDMManagedCatalogueSelection

  init(identifier: UUID, key: UUID, selection: BrewMDMManagedCatalogueSelection) {
    self.identifier = identifier
    self.key = key
    self.selection = selection
  }

  public required init?(coder: NSCoder) {
    guard let identifier = coder.decodeObject(of: NSUUID.self, forKey: "identifier") as UUID?,
      let key = coder.decodeObject(of: NSUUID.self, forKey: "key") as UUID?,
      let item = coder.decodeObject(of: NSString.self, forKey: "item") as String?,
      let offer = coder.decodeObject(of: NSString.self, forKey: "offer") as String?,
      let revision = coder.decodeObject(of: NSString.self, forKey: "revision") as String?,
      let version = coder.decodeObject(of: NSString.self, forKey: "version") as String?,
      let selection = try? BrewMDMManagedCatalogueSelection(itemID: item, offerID: offer, revisionID: revision, targetVersion: version)
    else { return nil }
    self.identifier = identifier
    self.key = key
    self.selection = selection
  }

  public func encode(with coder: NSCoder) {
    coder.encode(identifier as NSUUID, forKey: "identifier")
    coder.encode(key as NSUUID, forKey: "key")
    coder.encode(selection.itemID as NSString, forKey: "item")
    coder.encode(selection.offerID as NSString, forKey: "offer")
    coder.encode(selection.revisionID as NSString, forKey: "revision")
    coder.encode(selection.targetVersion as NSString, forKey: "version")
  }
}
