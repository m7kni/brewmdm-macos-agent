import BrewMDMProtocol
import Foundation

/// Converts the closed protocol configuration vocabulary into the exact
/// environment passed to a Homebrew child.  Parsing and projection are kept
/// together so an invalid bundle can never produce a partially updated
/// environment.
public enum HomebrewConfigurationEnvironment {
    static let verifyAttestationsName = "HOMEBREW_VERIFY_ATTESTATIONS"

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
            configuration = try HomebrewConfigurationCodec.decode(document)
            // Encode once more so this boundary cannot accidentally start
            // accepting a decoded value outside the compiled vocabulary.
            _ = try HomebrewConfigurationCodec.encode(configuration)
        } catch {
            throw Error.rejected
        }

        return applying(configuration.settings, to: environment)
    }

    static func applying(
        _ settings: [BrewConfigurationSettingV1], to environment: [String: String]
    ) -> [String: String] {
        // The caller supplies a fresh runner baseline for each child. A later
        // revision that removes an override therefore reverts to that baseline;
        // only explicit settings replace a baseline value.
        var successor = environment
        for setting in settings {
            if setting.name == verifyAttestationsName {
                // Presence enables the upstream boolean, so `0` or `false`
                // would opt in. An explicit false requests no managed opt-in:
                // the variable is absent from the child environment.
                if case .bool(true) = setting.value {
                    successor[setting.name] = "1"
                } else {
                    successor[setting.name] = nil
                }
                continue
            }
            switch setting.value {
            case .bool(let value):
                successor[setting.name] = value ? "1" : "0"
            case .integer(let value):
                successor[setting.name] = String(value)
            }
        }
        return successor
    }

}
