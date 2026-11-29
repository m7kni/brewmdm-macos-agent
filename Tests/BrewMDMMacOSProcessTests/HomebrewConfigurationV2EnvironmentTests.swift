import BrewMDMProtocol
import Foundation
import Testing
@testable import BrewMDMMacOSProcess

private func v2Document(_ settings: [BrewConfigurationSettingV2]) throws -> Data {
    try BrewConfigurationProtocolV2.encode(BrewConfigurationV2(
        hashRevision: BrewConfigurationV2Constants.hashRevision,
        revision: 3,
        issuedAt: "2026-11-28T12:00:00Z",
        settings: settings
    ))
}

@Test("a v2 document with HOMEBREW_VERIFY_ATTESTATIONS true changes the Homebrew environment")
func v2AttestationOptInChangesHomebrewEnvironment() throws {
    let baseline = ["PATH": "/usr/bin", "HOMEBREW_NO_ANALYTICS": "1"]
    let bytes = try v2Document([
        .init(name: "HOMEBREW_VERIFY_ATTESTATIONS", value: .bool(true)),
        .init(name: "HOMEBREW_VERBOSE", value: .bool(false)),
    ])

    let applied = try HomebrewConfigurationEnvironment.applying(bytes, to: baseline)

    #expect(applied["HOMEBREW_VERIFY_ATTESTATIONS"] == "1")
    #expect(applied["HOMEBREW_VERBOSE"] == "0")
    #expect(applied["PATH"] == "/usr/bin")
    #expect(applied["HOMEBREW_NO_ANALYTICS"] == "1")
}

@Test("an explicit false never emits a value Homebrew would read as an opt-in")
func v2AttestationFalseRemovesTheVariable() throws {
    let baseline = ["PATH": "/usr/bin", "HOMEBREW_VERIFY_ATTESTATIONS": "1"]
    let bytes = try v2Document([.init(name: "HOMEBREW_VERIFY_ATTESTATIONS", value: .bool(false))])

    let applied = try HomebrewConfigurationEnvironment.applying(bytes, to: baseline)

    #expect(applied["HOMEBREW_VERIFY_ATTESTATIONS"] == nil)
    #expect(applied["PATH"] == "/usr/bin")
}

@Test("no attestation entry applies no managed setting and never inherits a previous value")
func v2WithoutAttestationEntryAppliesNothing() throws {
    let baseline = ["PATH": "/usr/bin"]
    let bytes = try v2Document([.init(name: "HOMEBREW_VERBOSE", value: .bool(true))])

    let applied = try HomebrewConfigurationEnvironment.applying(bytes, to: baseline)

    #expect(applied["HOMEBREW_VERIFY_ATTESTATIONS"] == nil)
    #expect(applied["HOMEBREW_VERBOSE"] == "1")
}

@Test("v1 refuses the attestation setting and a corrupt v2 document leaves the environment alone")
func v1RefusesAttestationAndInvalidV2IsRejected() throws {
    let baseline = ["PATH": "/usr/bin"]
    let v1WithAttestation = Data(
        #"{"hashRevision":"brewmdm.brew-configuration/v1","revision":3,"issuedAt":"2026-11-28T12:00:00Z","settings":[{"name":"HOMEBREW_VERIFY_ATTESTATIONS","value":true}]}"#.utf8
    )
    #expect(throws: HomebrewConfigurationEnvironment.Error.rejected) {
        try HomebrewConfigurationEnvironment.applying(v1WithAttestation, to: baseline)
    }
    let v2Integer = Data(
        #"{"hashRevision":"brewmdm.brew-configuration/v2","revision":3,"issuedAt":"2026-11-28T12:00:00Z","settings":[{"name":"HOMEBREW_VERIFY_ATTESTATIONS","value":1}]}"#.utf8
    )
    #expect(throws: HomebrewConfigurationEnvironment.Error.rejected) {
        try HomebrewConfigurationEnvironment.applying(v2Integer, to: baseline)
    }
}

@Test("the codec keeps the revision it decoded and never downconverts a v2 document")
func codecRoundTripsTheRevision() throws {
    let bytes = try v2Document([.init(name: "HOMEBREW_VERIFY_ATTESTATIONS", value: .bool(true))])
    let decoded = try HomebrewConfigurationCodec.decode(bytes)
    #expect(decoded.hashRevision == BrewConfigurationV2Constants.hashRevision)
    let reencoded = try HomebrewConfigurationCodec.encode(decoded)
    #expect(try BrewConfigurationProtocolV2.decode(reencoded).hashRevision == BrewConfigurationV2Constants.hashRevision)
    #expect(try HomebrewConfigurationCodec.decode(reencoded) == decoded)

    let v1 = BrewConfigurationV1(
        hashRevision: BrewConfigurationV1Constants.hashRevision,
        revision: 4,
        issuedAt: "2026-11-28T12:00:00Z",
        settings: [.init(name: "HOMEBREW_VERBOSE", value: .bool(true))]
    )
    let v1Bytes = try HomebrewConfigurationCodec.encode(v1)
    #expect(try BrewConfigurationProtocolV1.decode(v1Bytes) == v1)
    #expect(try HomebrewConfigurationCodec.decode(v1Bytes) == v1)
}

// Byte-for-byte the strings the protocol's Go encoder produces (the shared v2
// conformance vectors, plus a v1 document in the same member order). The control
// plane digests these bytes when it verifies an acknowledgement, so the agent
// must emit exactly them whatever order the Swift encoder would pick.
private func setting(_ name: String, _ value: String) -> String {
    #"{"name":"\#(name)","value":\#(value)}"#
}

private func canonicalDocument(
    revision: String,
    issuedAt: String,
    settings: [String],
    version: String = "v2"
) -> String {
    #"{"hashRevision":"brewmdm.brew-configuration/\#(version)","revision":\#(revision),"#
        + #""issuedAt":"\#(issuedAt)","settings":[\#(settings.joined(separator: ","))]}"#
}

private let attestationOffDocument = canonicalDocument(
    revision: "8",
    issuedAt: "2026-11-26T10:20:00Z",
    settings: [setting("HOMEBREW_VERIFY_ATTESTATIONS", "false")]
)

private let goCanonicalDocuments = [
    canonicalDocument(
        revision: "9007199254740991",
        issuedAt: "2028-02-29T10:20:00.0123+01:30",
        settings: [
            setting("HOMEBREW_VERIFY_ATTESTATIONS", "true"), setting("HOMEBREW_NO_ANALYTICS", "true"),
            setting("HOMEBREW_NO_AUTO_UPDATE", "true"), setting("HOMEBREW_NO_INSTALL_CLEANUP", "false"),
            setting("HOMEBREW_NO_INSTALL_UPGRADE", "false"), setting("HOMEBREW_NO_ENV_HINTS", "true"),
            setting("HOMEBREW_DISPLAY_INSTALL_TIMES", "false"), setting("HOMEBREW_VERBOSE", "false"),
            setting("HOMEBREW_BAT", "true"), setting("HOMEBREW_NO_COLOR", "true"),
            setting("HOMEBREW_NO_EMOJI", "true"), setting("HOMEBREW_AUTO_UPDATE_SECS", "604800"),
            setting("HOMEBREW_CLEANUP_MAX_AGE_DAYS", "0"), setting("HOMEBREW_DOWNLOAD_CONCURRENCY", "16"),
        ]
    ),
    attestationOffDocument,
    canonicalDocument(
        revision: "4",
        issuedAt: "2026-11-28T12:00:00Z",
        settings: [setting("HOMEBREW_VERBOSE", "true"), setting("HOMEBREW_AUTO_UPDATE_SECS", "3600")],
        version: "v1"
    ),
]

@Test("the codec emits the control plane's canonical bytes, whatever order the input used")
func codecEmitsGoCanonicalBytes() throws {
    for canonical in goCanonicalDocuments {
        let decoded = try HomebrewConfigurationCodec.decode(Data(canonical.utf8))
        let encoded = try #require(String(bytes: try HomebrewConfigurationCodec.encode(decoded), encoding: .utf8))
        #expect(encoded == canonical)
    }
    // Reordered members decode to the same document and re-encode to the same bytes.
    let reordered = #"{"settings":[{"value":false,"name":"HOMEBREW_VERIFY_ATTESTATIONS"}],"#
        + #""issuedAt":"2026-11-26T10:20:00Z","revision":8,"hashRevision":"brewmdm.brew-configuration/v2"}"#
    let decoded = try HomebrewConfigurationCodec.decode(Data(reordered.utf8))
    let encoded = try #require(String(bytes: try HomebrewConfigurationCodec.encode(decoded), encoding: .utf8))
    #expect(encoded == attestationOffDocument)
}
