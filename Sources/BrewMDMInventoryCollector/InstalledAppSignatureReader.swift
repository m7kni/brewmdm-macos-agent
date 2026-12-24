import BrewMDMProtocol
import Foundation
import Security

/// Reads which team signed the installed copies of the apps that reporting scopes name.
public protocol InstalledAppSignatureReading: Sendable {
    /// One answer for each identifier.
    func installedSignatures(bundleIdentifiers: Set<String>) -> [String: InstalledSignatureV2]
}

/// Finds each app in the Applications folder and in its direct subfolders, then
/// reads the team from the code signature. A copy elsewhere is not found. It runs
/// nothing and reports the team as it is: the server decides whether it is the
/// right one. No signature but a named app's is read.
public struct DarwinInstalledAppSignatureReader: InstalledAppSignatureReading {
    package static let maximumEntries = 4_096

    private let applicationsPath: String
    private let maximumEntries: Int
    private let readSignature: @Sendable (String) -> InstalledSignatureV2

    public init() {
        self.init(applicationsPath: "/Applications")
    }

    package init(
        applicationsPath: String,
        maximumEntries: Int = DarwinInstalledAppSignatureReader.maximumEntries,
        readSignature: @escaping @Sendable (String) -> InstalledSignatureV2 = {
            DarwinInstalledAppSignatureReader.signature(ofBundleAtPath: $0)
        }
    ) {
        self.applicationsPath = applicationsPath
        self.maximumEntries = maximumEntries
        self.readSignature = readSignature
    }

    public func installedSignatures(bundleIdentifiers: Set<String>) -> [String: InstalledSignatureV2] {
        var found: [String: InstalledSignatureV2] = [:]
        for path in applicationBundlePaths() ?? [] {
            guard case .identifier(let identifier) = DarwinPendingAppRunningStateObserver.readBundleIdentifier(
                atBundlePath: path,
                maximumBytes: DarwinPendingAppRunningStateObserver.defaultMaximumInfoPlistBytes
            ), let wanted = bundleIdentifiers.first(where: { $0.utf8.elementsEqual(identifier.utf8) })
            else { continue }
            let signature = readSignature(path)
            // Two copies that differ do not say which one is in use.
            found[wanted] = (found[wanted] ?? signature) == signature
                ? signature : InstalledSignatureV2(result: .unreadable)
        }
        return Dictionary(uniqueKeysWithValues: bundleIdentifiers.map {
            ($0, found[$0] ?? InstalledSignatureV2(result: .unreadable))
        })
    }

    /// Nil when a listing fails or is too long: the app could be in the part not seen.
    private func applicationBundlePaths() -> [String]? {
        let files = FileManager.default
        guard let names = try? files.contentsOfDirectory(atPath: applicationsPath) else { return nil }
        var bundles: [String] = []
        var entries = names.count
        for name in names.sorted() {
            guard entries <= maximumEntries else { return nil }
            let path = "\(applicationsPath)/\(name)"
            if name.lowercased().hasSuffix(".app") {
                bundles.append(path)
                continue
            }
            let type = (try? files.attributesOfItem(atPath: path))?[.type] as? FileAttributeType
            guard type == .typeDirectory else { continue }
            guard let nested = try? files.contentsOfDirectory(atPath: path) else { return nil }
            entries += nested.count
            bundles += nested.sorted().filter { $0.lowercased().hasSuffix(".app") }.map { "\(path)/\($0)" }
        }
        return entries <= maximumEntries ? bundles : nil
    }

    /// Checks that the signature itself is intact, not every file of the app: that
    /// can take minutes for a large one and does not change who signed it.
    package static func signature(ofBundleAtPath path: String) -> InstalledSignatureV2 {
        let unreadable = InstalledSignatureV2(result: .unreadable)
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, SecCSFlags(), &code) == errSecSuccess,
              let code
        else { return unreadable }
        switch SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSBasicValidateOnly), nil) {
        case errSecSuccess: break
        case errSecCSUnsigned: return InstalledSignatureV2(result: .unsigned)
        default: return unreadable
        }
        var copied: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &copied) == errSecSuccess,
              let information = copied as? [CFString: Any]
        else { return unreadable }
        return signature(namingTeam: information[kSecCodeInfoTeamIdentifier])
    }

    /// An ad hoc signature names no team, which is the same as no signature here.
    package static func signature(namingTeam value: Any?) -> InstalledSignatureV2 {
        guard let value else { return InstalledSignatureV2(result: .unsigned) }
        guard let team = value as? String,
              UInt64(team.utf8.count) == AppObservationReceiptsLimitsV1.teamIdentifierAsciiBytes,
              team.utf8.allSatisfy({ (0x30 ... 0x39).contains($0) || (0x41 ... 0x5A).contains($0) })
        else { return InstalledSignatureV2(result: .unreadable) }
        return InstalledSignatureV2(result: .signed, teamIdentifier: team)
    }
}
