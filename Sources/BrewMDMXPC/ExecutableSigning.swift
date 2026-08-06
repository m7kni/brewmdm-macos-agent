import Foundation
import Security

public enum BrewMDMExecutableContract {
    public static let machServiceName = "uk.brewmdm.root-helper"
    public static let rootHelperBundleIdentifier = "uk.brewmdm.root-helper"
    public static let daemonBundleIdentifier = "uk.brewmdm.daemon"
    public static let cliBundleIdentifier = "uk.brewmdm.cli"
    public static let appBundleIdentifier = "uk.brewmdm.app"
}

public struct BrewMDMSelfSigningInfo: Equatable, Sendable {
    public let teamIdentifier: String
    public let bundleIdentifier: String

    public init(teamIdentifier: String, bundleIdentifier: String) {
        self.teamIdentifier = teamIdentifier
        self.bundleIdentifier = bundleIdentifier
    }
}

public protocol BrewMDMSelfSigningInfoProviding: Sendable {
    func selfSigningInfo() throws -> BrewMDMSelfSigningInfo
}

public enum BrewMDMSelfSigningInfoError: Error, Equatable, Sendable {
    case unavailable
}

public struct BrewMDMSecuritySelfSigningInfoProvider: BrewMDMSelfSigningInfoProviding {
    static let signingInformationFlags = SecCSFlags(rawValue: kSecCSSigningInformation)

    public init() {}

    public func selfSigningInfo() throws -> BrewMDMSelfSigningInfo {
        var code: SecCode?
        guard SecCodeCopySelf(SecCSFlags(), &code) == errSecSuccess,
              let code,
              SecCodeCheckValidity(code, SecCSFlags(), nil) == errSecSuccess
        else {
            throw BrewMDMSelfSigningInfoError.unavailable
        }

        var staticCode: SecStaticCode?
        var information: CFDictionary?
        guard SecCodeCopyStaticCode(code, SecCSFlags(), &staticCode) == errSecSuccess,
              let staticCode,
              SecCodeCopySigningInformation(
                staticCode,
                Self.signingInformationFlags,
                &information
              ) == errSecSuccess,
              let information = information as? [CFString: Any],
              let flags = information[kSecCodeInfoFlags] as? NSNumber,
              flags.uint32Value & SecCodeSignatureFlags.adhoc.rawValue == 0,
              let teamIdentifier = information[kSecCodeInfoTeamIdentifier] as? String,
              let bundleIdentifier = information[kSecCodeInfoIdentifier] as? String
        else {
            throw BrewMDMSelfSigningInfoError.unavailable
        }
        return BrewMDMSelfSigningInfo(
            teamIdentifier: teamIdentifier,
            bundleIdentifier: bundleIdentifier
        )
    }
}
