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
