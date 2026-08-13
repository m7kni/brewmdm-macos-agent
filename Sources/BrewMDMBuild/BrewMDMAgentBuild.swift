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

    public var installerPackageIdentifier: String {
        "uk.brewmdm.agent.\(rawValue)"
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

#if BREWMDM_PROTOCOL_REVISION_E729D34E9DB15395609965A2C95B32B269E5CCD5
    public static let compiledProtocolRevision = "e729d34e9db15395609965a2c95b32b269e5ccd5"
#else
#error("A compiled BrewMDM protocol revision must be selected by Package.swift")
#endif
}
import BrewMDMProtocol
