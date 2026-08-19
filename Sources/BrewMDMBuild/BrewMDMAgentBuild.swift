public enum BrewMDMAgentBuildVariant: String, CaseIterable, Codable, Equatable, Sendable {
    case test
    case production

    public var rootEligibility: String {
        switch self {
        case .test: "test-only"
        case .production: "production"
        }
    }

    public var endpointUpdateVariant: EndpointUpdateVariantV1 {
        switch self {
        case .test: .test
        case .production: .production
        }
    }

    public var productIdentifierPrefix: String {
        switch self {
        case .test: ["uk", "brewmdm"].joined(separator: ".")
        case .production: "app.brewmdm"
        }
    }

    public var installerPackageIdentifier: String {
        "\(productIdentifierPrefix).agent.\(rawValue)"
    }

    public func packageVersion(baseVersion: String) -> String {
        "\(baseVersion)-\(rawValue)"
    }
}

public enum BrewMDMAgentBuild {
#if BREWMDM_BUILD_VARIANT_TEST
    public static let variant = BrewMDMAgentBuildVariant.test
#elseif BREWMDM_BUILD_VARIANT_PRODUCTION
    public static let variant = BrewMDMAgentBuildVariant.production
#else
#error("A BrewMDM build variant must be selected by Package.swift")
#endif

#if BREWMDM_PROTOCOL_REVISION_1b8999df67e7f45f3a2b829b042a6509a9a9949d
    public static let compiledProtocolRevision = "1b8999df67e7f45f3a2b829b042a6509a9a9949d"
#else
#error("A compiled BrewMDM protocol revision must be selected by Package.swift")
#endif
}
import BrewMDMProtocol
