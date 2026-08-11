import BrewMDMProtocol
import Foundation

/// Converts the closed protocol configuration vocabulary into the exact
/// environment passed to a Homebrew child.  Parsing and projection are kept
/// together so an invalid bundle can never produce a partially updated
/// environment.
public enum HomebrewConfigurationEnvironment {
    public enum Error: Swift.Error, Equatable, Sendable {
        case rejected
    }

    /// Validates the received bytes a second time at the process boundary and
    /// returns a replacement environment.  Callers retain their old effective
    /// environment if this throws.
    public static func applying(
        _ document: Data,
        to environment: [String: String]
    ) throws -> [String: String] {
        let configuration: BrewConfigurationV1
        do {
            configuration = try BrewConfigurationProtocolV1.decode(document)
            // Encode once more so this boundary cannot accidentally start
            // accepting a decoded value outside the compiled vocabulary.
            _ = try BrewConfigurationProtocolV1.encode(configuration)
        } catch {
            throw Error.rejected
        }

        // A later revision can remove a setting. Remove the complete closed
        // vocabulary first so a prior effective configuration cannot leak
        // into the successor environment, then project only after validation.
        var successor = environment
        for name in managedNames {
            successor.removeValue(forKey: name)
        }
        for setting in configuration.settings {
            switch setting.value {
            case .bool(let value):
                successor[setting.name] = value ? "1" : "0"
            case .integer(let value):
                successor[setting.name] = String(value)
            }
        }
        return successor
    }

    private static let managedNames: Set<String> = [
        "HOMEBREW_NO_ANALYTICS", "HOMEBREW_NO_AUTO_UPDATE",
        "HOMEBREW_NO_INSTALL_CLEANUP", "HOMEBREW_NO_INSTALL_UPGRADE",
        "HOMEBREW_NO_ENV_HINTS", "HOMEBREW_DISPLAY_INSTALL_TIMES",
        "HOMEBREW_VERBOSE", "HOMEBREW_BAT", "HOMEBREW_NO_COLOR",
        "HOMEBREW_NO_EMOJI", "HOMEBREW_AUTO_UPDATE_SECS",
        "HOMEBREW_CLEANUP_MAX_AGE_DAYS", "HOMEBREW_DOWNLOAD_CONCURRENCY",
    ]
}
