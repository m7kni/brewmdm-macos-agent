import BrewMDMProtocol
import Foundation

/// The durable configuration retains the full V3 document. Earlier revisions
/// share the legacy representation without losing their discriminator.
public enum HomebrewConfigurationDocument: Equatable, Sendable {
    case legacy(BrewConfigurationV1)
    case publicProxy(BrewConfigurationV3)

    var settings: [BrewConfigurationSettingV1] {
        switch self {
        case .legacy(let document): document.settings
        case .publicProxy(let document): document.settings
        }
    }
}

/// Reads and writes the two legacy brew configuration revisions. A v2 document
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

    /// Validates through the protocol encoder, then writes the compact form with
    /// the member order the control plane stores and digests (hashRevision,
    /// revision, issuedAt, settings; name then value). `JSONEncoder` leaves key
    /// order unspecified and `.sortedKeys` would put issuedAt before revision, so
    /// neither can give the acknowledgement digest the control plane verifies.
    public static func encode(_ document: BrewConfigurationV1) throws -> Data {
        if document.hashRevision == BrewConfigurationV2Constants.hashRevision {
            _ = try BrewConfigurationProtocolV2.encode(BrewConfigurationV2(
                hashRevision: document.hashRevision,
                revision: document.revision,
                issuedAt: document.issuedAt,
                settings: document.settings
            ))
        } else {
            _ = try BrewConfigurationProtocolV1.encode(document)
        }
        return Data(canonicalJSON(document).utf8)
    }

    static func decodeStored(_ data: Data) throws -> HomebrewConfigurationDocument {
        if let legacy = try? decode(data), (try? encode(legacy)) != nil { return .legacy(legacy) }
        return .publicProxy(try decodeCanonicalV3(data))
    }

    /// The authenticated selection route delivers canonical bytes. Reject a
    /// different byte representation rather than acknowledging its normalisation.
    static func decodeCanonicalV3(_ data: Data) throws -> BrewConfigurationV3 {
        let document = try BrewConfigurationProtocolV3.decode(data)
        let fields = proxyFields(document.proxy).compactMap { key, value in
            value.map { "\(quoted(key)):\(quoted($0))" }
        }.joined(separator: ",")
        let canonical = canonicalPrefix(
            hashRevision: document.hashRevision, revision: document.revision,
            issuedAt: document.issuedAt, settings: document.settings
        ) + ",\"proxy\":{\(fields)}}"
        guard document.revision != 0, data == Data(canonical.utf8),
              HomebrewPublicProxyAddresses.permits(document.proxy)
        else {
            throw BrewConfigurationProtocolError.invalidEnvelope
        }
        return document
    }

    static func proxyFields(_ proxy: BrewConfigurationProxyV3) -> [(String, String?)] {
        [("https_proxy", proxy.httpsProxy), ("http_proxy", proxy.httpProxy),
         ("all_proxy", proxy.allProxy), ("no_proxy", proxy.noProxy)]
    }

    private static func canonicalJSON(_ document: BrewConfigurationV1) -> String {
        canonicalPrefix(
            hashRevision: document.hashRevision, revision: document.revision,
            issuedAt: document.issuedAt, settings: document.settings
        ) + "}"
    }

    private static func canonicalPrefix(
        hashRevision: String, revision: UInt64, issuedAt: String, settings: [BrewConfigurationSettingV1]
    ) -> String {
        let encodedSettings = settings.map { setting -> String in
            let value: String
            switch setting.value {
            case .bool(let flag): value = flag ? "true" : "false"
            case .integer(let number): value = String(number)
            }
            return "{\"name\":\(quoted(setting.name)),\"value\":\(value)}"
        }.joined(separator: ",")
        return "{\"hashRevision\":\(quoted(hashRevision)),\"revision\":\(revision),"
            + "\"issuedAt\":\(quoted(issuedAt)),\"settings\":[\(encodedSettings)]"
    }

    /// The validated strings are closed vocabulary and RFC 3339 characters, so
    /// only the two JSON metacharacters need guarding.
    private static func quoted(_ text: String) -> String {
        let escaped = text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"" + escaped + "\""
    }
}
