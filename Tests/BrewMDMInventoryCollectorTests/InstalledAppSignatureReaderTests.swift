import BrewMDMProtocol
import Foundation
import Synchronization
import Testing

@testable import BrewMDMInventoryCollector

@Suite("Installed app signature reader")
struct InstalledAppSignatureReaderTests {
    private static let app = "example.invalid.App"
    private static let unreadable = InstalledSignatureV2(result: .unreadable)

    private static func signed(_ team: String) -> InstalledSignatureV2 {
        InstalledSignatureV2(result: .signed, teamIdentifier: team)
    }

    /// An Applications folder with these bundles, by path below it, and their identifiers.
    private func withApplications<Result>(
        _ bundles: [String: String], _ body: (String) throws -> Result
    ) throws -> Result {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (path, identifier) in bundles {
            let contents = root.appendingPathComponent(path).appendingPathComponent("Contents")
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            try PropertyListSerialization.data(
                fromPropertyList: ["CFBundleIdentifier": identifier], format: .xml, options: 0
            ).write(to: contents.appendingPathComponent("Info.plist"))
        }
        return try body(root.path)
    }

    @Test("mixed-case bundle extensions count at both search depths")
    func mixedCaseBundleExtensions() throws {
        let second = "example.invalid.Nested"
        let answers = try withApplications(["Editor.APP": Self.app, "Vendor/Viewer.App": second]) { root in
            DarwinInstalledAppSignatureReader(applicationsPath: root) { _ in Self.signed("ABCDE12345") }
                .installedSignatures(bundleIdentifiers: [Self.app, second])
        }
        #expect(answers == [Self.app: Self.signed("ABCDE12345"), second: Self.signed("ABCDE12345")])
    }

    @Test("reads the signature of a named app only, in the folder and one level below")
    func readsNamedAppsOnly() throws {
        let read = Mutex<Set<String>>([])
        let answers = try withApplications([
            "App.app": Self.app, "Vendor/Nested.app": "example.invalid.Nested", "Other.app": "example.invalid.Other",
            "Vendor/Deep/Deep.app": "example.invalid.Deep", "Case.app": "example.invalid.app",
        ]) { root in
            DarwinInstalledAppSignatureReader(applicationsPath: root) { path in
                read.withLock { _ = $0.insert(String(path.dropFirst(root.count + 1))) }
                return Self.signed(path.hasSuffix("/App.app") ? "ABCDE12345" : "FGHIJ67890")
            }.installedSignatures(bundleIdentifiers: [Self.app, "example.invalid.Nested", "example.invalid.Deep"])
        }
        #expect(answers == [
            Self.app: Self.signed("ABCDE12345"),
            "example.invalid.Nested": Self.signed("FGHIJ67890"),
            "example.invalid.Deep": Self.unreadable,
        ])
        #expect(read.withLock { $0 } == ["App.app", "Vendor/Nested.app"])
    }

    @Test("two copies count only when they agree", arguments: [
        (["ABCDE12345", "ABCDE12345"], "ABCDE12345"), (["ABCDE12345", "FGHIJ67890"], nil),
        (["ABCDE12345", nil], nil), (["ABCDE12345", "FGHIJ67890", "ABCDE12345"], nil),
    ] as [([String?], String?)])
    func copiesMustAgree(_ teams: [String?], _ expected: String?) throws {
        let bundles = Dictionary(uniqueKeysWithValues: teams.indices.map { ("Copy\($0).app", Self.app) })
        let answers = try withApplications(bundles) { root in
            DarwinInstalledAppSignatureReader(applicationsPath: root) { path in
                let copy = Int(String(path.dropLast(4).last ?? "0")) ?? 0
                return teams[copy].map(Self.signed) ?? Self.unreadable
            }.installedSignatures(bundleIdentifiers: [Self.app])
        }
        #expect(answers == [Self.app: expected.map(Self.signed) ?? Self.unreadable])
    }

    @Test("a folder that is absent or too long is unreadable, not unsigned")
    func unlistedFolderIsUnreadable() throws {
        let answers = try withApplications(["App.app": Self.app, "Vendor/Other.app": "example.invalid.Other"]) { root in
            [("\(root)/absent", 10), (root, 2), (root, 3)].map { path, limit in
                DarwinInstalledAppSignatureReader(applicationsPath: path, maximumEntries: limit) { _ in
                    Self.signed("ABCDE12345")
                }.installedSignatures(bundleIdentifiers: [Self.app])[Self.app]
            }
        }
        #expect(answers == [Self.unreadable, Self.unreadable, Self.signed("ABCDE12345")])
    }

    @Test("a team is ten capital letters or digits, and no team is unsigned")
    func teamForm() {
        #expect(DarwinInstalledAppSignatureReader.signature(namingTeam: nil) == InstalledSignatureV2(result: .unsigned))
        #expect(DarwinInstalledAppSignatureReader.signature(namingTeam: "ABCDE12345") == Self.signed("ABCDE12345"))
        for other in ["", "abcde12345", "ABCDE1234", "ABCDE123456", "ABCDE1234\u{C9}", 1_234_567_890] as [Any] {
            #expect(DarwinInstalledAppSignatureReader.signature(namingTeam: other) == Self.unreadable)
        }
    }

    @Test("reads the code signatures of apps on this Mac")
    func readsRealSignatures() throws {
        // A signature by the system itself names no team.
        #expect(
            DarwinInstalledAppSignatureReader.signature(ofBundleAtPath: "/System/Applications/Calculator.app")
                == InstalledSignatureV2(result: .unsigned)
        )
        #expect(DarwinInstalledAppSignatureReader.signature(ofBundleAtPath: "/absent.app") == Self.unreadable)
        // Every Mac that builds this has Xcode, whose signature names a team.
        let teams = try FileManager.default.contentsOfDirectory(atPath: "/Applications")
            .filter { $0.hasSuffix(".app") }
            .map { DarwinInstalledAppSignatureReader.signature(ofBundleAtPath: "/Applications/\($0)") }
        #expect(teams.contains { $0.result == .signed })
    }
}
