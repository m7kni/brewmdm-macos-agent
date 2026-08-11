import BrewMDMProtocol
import Foundation
import Testing
@testable import BrewMDMMacOSProcess

@Test("configuration projection is atomic and only admits the compiled vocabulary")
func configurationProjectionIsAtomic() throws {
    let original = ["HOMEBREW_NO_ANALYTICS": "1", "PATH": "/usr/bin"]
    let valid = BrewConfigurationV1(
        hashRevision: BrewConfigurationV1Constants.hashRevision,
        revision: 7,
        issuedAt: "2026-08-11T12:00:00Z",
        settings: [
            .init(name: "HOMEBREW_NO_ANALYTICS", value: .bool(false)),
            .init(name: "HOMEBREW_DOWNLOAD_CONCURRENCY", value: .integer(4)),
        ]
    )
    let bytes = try BrewConfigurationProtocolV1.encode(valid)
    let applied = try HomebrewConfigurationEnvironment.applying(bytes, to: original)
    #expect(applied["HOMEBREW_NO_ANALYTICS"] == "0")
    #expect(applied["HOMEBREW_DOWNLOAD_CONCURRENCY"] == "4")
    #expect(applied["PATH"] == "/usr/bin")

    let invalid = Data("{\"hashRevision\":\"brewmdm.brew-configuration/v1\",\"revision\":8,\"issuedAt\":\"2026-08-11T12:00:00Z\",\"settings\":[{\"name\":\"HOMEBREW_BOTTLE_DOMAIN\",\"value\":true}]}".utf8)
    #expect(throws: HomebrewConfigurationEnvironment.Error.rejected) {
        try HomebrewConfigurationEnvironment.applying(invalid, to: original)
    }
    #expect(original == ["HOMEBREW_NO_ANALYTICS": "1", "PATH": "/usr/bin"])
}
