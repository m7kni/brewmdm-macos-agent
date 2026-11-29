import BrewMDMProtocol
import Foundation

/// Reads and writes the two closed brew configuration revisions. A v2 document
/// is carried in the same value type as v1 (the setting vocabulary is the same
/// shape), with its `hashRevision` naming the revision, so a document is never
/// silently downconverted: encoding follows the revision it was decoded as.
public enum HomebrewConfigurationCodec {
    /// Strictly decodes v1, else v2. There is no coercion between them: v1
    /// refuses the v2 discriminator and the v2-only setting name.
    public static func decode(_ data: Data) throws -> BrewConfigurationV1 {
        if let v1 = try? BrewConfigurationProtocolV1.decode(data) { return v1 }
        let v2 = try BrewConfigurationProtocolV2.decode(data)
        return BrewConfigurationV1(
            hashRevision: v2.hashRevision,
            revision: v2.revision,
            issuedAt: v2.issuedAt,
            settings: v2.settings
        )
    }

    public static func encode(_ document: BrewConfigurationV1) throws -> Data {
        guard document.hashRevision == BrewConfigurationV2Constants.hashRevision else {
            return try BrewConfigurationProtocolV1.encode(document)
        }
        return try BrewConfigurationProtocolV2.encode(BrewConfigurationV2(
            hashRevision: document.hashRevision,
            revision: document.revision,
            issuedAt: document.issuedAt,
            settings: document.settings
        ))
    }
}
