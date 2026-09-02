import Foundation

package enum EndpointUpdateManifestID {
    package static func isCanonical(_ value: String) -> Bool {
        guard let identifier = UUID(uuidString: value) else { return false }
        return identifier.uuidString.lowercased() == value
    }
}
