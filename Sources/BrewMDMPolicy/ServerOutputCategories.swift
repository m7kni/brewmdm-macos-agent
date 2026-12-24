import Foundation
import Synchronization

/// The output categories the server last named in `BrewMDM-Output-Categories`.
/// The protocol's category list is closed, so a server refuses a whole summary
/// that holds a category it does not know. A category added to the list is sent
/// only to a server that names it. Nothing is kept across a restart: until the
/// next offer response the agent sends the earlier categories.
package final class ServerOutputCategories: Sendable {
  package static let shared = ServerOutputCategories()

  private let named = Mutex<Set<String>>([])

  package init() {}

  package func record(_ header: String?) {
    let categories = (header ?? "").split(separator: ",").map {
      $0.trimmingCharacters(in: .whitespaces)
    }
    named.withLock { $0 = Set(categories) }
  }

  package func names(_ category: String) -> Bool {
    named.withLock { $0.contains(category) }
  }
}
