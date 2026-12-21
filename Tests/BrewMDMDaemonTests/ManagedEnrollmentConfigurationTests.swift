import BrewMDMProtocol
import Darwin
import Foundation
import Testing

@testable import BrewMDMDaemon
@testable import BrewMDMEnrollmentTransport

@Suite("managed preference enrollment configuration")
struct ManagedEnrollmentConfigurationTests {
    @Test("with no configuration file a forced dictionary is the whole configuration")
    func managedPreferenceIsWholeConfiguration() throws {
        let token = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
            Data(repeating: 7, count: DeviceAuthenticationV2Limits.credentialBytes))
        let full = try managedReader(.dictionary([
            "origin": "https://brewmdm.uk", "approvalOrigin": "https://approve.example", "token": token,
        ])).read()
        #expect(full.origin.url.absoluteString == "https://brewmdm.uk")
        let approvalOrigin = try EnrollmentApprovalOrigin("https://approve.example")
        #expect(full.approvalOrigin == approvalOrigin)
        #expect(full.proposedDeviceName == "Build Mac SERIAL0001")
        #expect(full.proposedPlacement == nil)
        #expect(full.enrollmentTokenSource == .profile)
        #expect(full.instanceId == nil)
        #expect(full.authorizationId == nil)

        let originOnly = try managedReader(.dictionary(["origin": "https://brewmdm.uk"])).read()
        #expect(originOnly.origin.url.absoluteString == "https://brewmdm.uk")
        #expect(originOnly.approvalOrigin == nil)
        #expect(originOnly.enrollmentTokenSource == .profile)
    }

    @Test("with neither a file nor a forced dictionary the Mac is not configured")
    func absentFileAndPreferenceIsNotConfigured() {
        #expect(throws: BrewMDMEnrollmentNotConfigured.self) {
            try managedReader(.absent).read()
        }
        // An unforced value is the same as no value: a local default configures nothing.
        let unforced = ManagedEnrollmentPreference.classify(["origin": "https://brewmdm.uk"], forced: false)
        #expect(unforced == .absent)
        #expect(throws: BrewMDMEnrollmentNotConfigured.self) {
            try managedReader(unforced).read()
        }
    }

    @Test("a forced value is classified by its shape, never coerced")
    func classifiesForcedValues() {
        #expect(ManagedEnrollmentPreference.classify(nil, forced: true) == .malformed)
        #expect(ManagedEnrollmentPreference.classify("https://brewmdm.uk", forced: true) == .malformed)
        #expect(ManagedEnrollmentPreference.classify(["origin": 1], forced: true) == .malformed)
        #expect(
            ManagedEnrollmentPreference.classify(["origin": "https://brewmdm.uk"], forced: true)
                == .dictionary(["origin": "https://brewmdm.uk"]))
    }

    @Test(
        "a forced dictionary outside the closed shape refuses instead of waiting",
        arguments: [
            [:],
            ["token": "AAAA"],
            ["origin": "http://brewmdm.uk"],
            ["origin": "https://brewmdm.uk/"],
            ["origin": "https://brewmdm.uk/api"],
            ["origin": "https://brewmdm.uk", "approvalOrigin": "https://approve.example/activate-device"],
            ["origin": "https://brewmdm.uk", "proposedDeviceName": "Build Mac"],
            ["origin": "https://brewmdm.uk", "proposedPlacement": "engineering/macos"],
        ] as [[String: String]]
    )
    func malformedManagedPreferenceIsInvalid(_ value: [String: String]) {
        #expect(throws: BrewMDMEnrollmentConfigurationError.invalid) {
            try managedReader(.dictionary(value)).read()
        }
    }

    @Test("a forced value that is not a string dictionary refuses instead of waiting")
    func nonDictionaryManagedPreferenceIsInvalid() {
        #expect(throws: BrewMDMEnrollmentConfigurationError.invalid) {
            try managedReader(.malformed).read()
        }
    }

    @Test("an existing configuration file wins over a forced dictionary, valid or not")
    func configurationFileWins() throws {
        let preference = ManagedEnrollmentPreference.Forced.dictionary(["origin": "https://other.example"])
        let valid = try ManagedConfigurationFile(
            #"{"origin":"https://brewmdm.uk","proposedDeviceName":"Build Mac","proposedPlacement":null}"#
        )
        let configuration = try valid.reader(preference).read()
        #expect(configuration.origin.url.absoluteString == "https://brewmdm.uk")
        #expect(configuration.proposedDeviceName == "Build Mac")
        #expect(configuration.enrollmentTokenSource == nil)

        let invalid = try ManagedConfigurationFile(#"{"origin":"https://brewmdm.uk"}"#)
        #expect(throws: BrewMDMEnrollmentConfigurationError.invalid) {
            try invalid.reader(preference).read()
        }
        // The file exists but is not the expected owner's: still no hand-over.
        #expect(throws: BrewMDMEnrollmentConfigurationError.unsafeRecord) {
            try valid.reader(preference, expectedOwnerID: geteuid() == uid_t.max ? 0 : geteuid() + 1).read()
        }
    }

    @Test("the forced token is admitted beside an approval origin and only for its own origin")
    func managedTokenBesideApprovalOrigin() {
        let origin = "https://brewmdm.uk"
        let material = Data(repeating: 7, count: DeviceAuthenticationV2Limits.credentialBytes)
        let token = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(material)
        let value = ["origin": origin, "approvalOrigin": "https://approve.example", "token": token]
        #expect(ManagedEnrollmentPreference.decode(value, forced: true, origin: origin) == material)
        #expect(ManagedEnrollmentPreference.decode(value, forced: false, origin: origin) == nil)
        #expect(ManagedEnrollmentPreference.decode(value, forced: true, origin: "https://other.example") == nil)
        #expect(ManagedEnrollmentPreference.decode(
            ["origin": origin, "approvalOrigin": "https://approve.example"], forced: true, origin: origin) == nil)
    }

    @Test(
        "the managed device name is the computer name and serial number inside the protocol bound",
        arguments: [
            ManagedDeviceNameCase("Build Mac", "SERIAL0001", "Build Mac SERIAL0001"),
            ManagedDeviceNameCase("  Dana\u{2019}s MacBook Pro (2)  ", "SERIAL0001", "Danas MacBook Pro 2 SERIAL0001"),
            ManagedDeviceNameCase(
                String(repeating: "a", count: 60), "SERIAL0001", String(repeating: "a", count: 48) + " SERIAL0001"),
            ManagedDeviceNameCase("", "SERIAL0001", "Mac SERIAL0001"),
            ManagedDeviceNameCase("\u{00E9}\u{00E8}", "SERIAL0001", "Mac SERIAL0001"),
            ManagedDeviceNameCase("Build Mac", "", "Build Mac"),
            ManagedDeviceNameCase("Build Mac", "--/ ", "Build Mac"),
            ManagedDeviceNameCase("Build Mac", "SER-IAL 0001", "Build Mac SERIAL0001"),
        ]
    )
    func managedDeviceName(_ testCase: ManagedDeviceNameCase) {
        #expect(
            ManagedEnrollmentDeviceName.compose(
                computerName: testCase.computerName, serialNumber: testCase.serialNumber) == testCase.expected)
    }

    @Test("the managed device name never exceeds the protocol bound or ends in a space")
    func managedDeviceNameIsBounded() {
        let limit = DeviceAuthenticationV2Limits.deviceNameUtf8Bytes
        let long = ManagedEnrollmentDeviceName.compose(
            computerName: String(repeating: "a", count: 200), serialNumber: String(repeating: "9", count: 400))
        #expect(long.utf8.count == limit)
        #expect(long.hasPrefix(String(repeating: "a", count: 48) + " 9"))
        #expect(ManagedEnrollmentDeviceName.compose(computerName: nil, serialNumber: nil) == "Mac")
        #expect(ManagedEnrollmentDeviceName.compose(computerName: " . ", serialNumber: nil) == ".")
        #expect(ManagedEnrollmentDeviceName.compose(computerName: "   ", serialNumber: " ") == "Mac")
    }
}

/// One row of the managed device name table.
struct ManagedDeviceNameCase: Sendable {
    let computerName: String
    let serialNumber: String
    let expected: String

    init(_ computerName: String, _ serialNumber: String, _ expected: String) {
        self.computerName = computerName
        self.serialNumber = serialNumber
        self.expected = expected
    }
}

/// The real reader over a path that does not exist, with the preference lookup and the
/// device-name lookup replaced by fixed values. It omits CFPreferences and IOKit only.
private func managedReader(
    _ preference: ManagedEnrollmentPreference.Forced
) -> DarwinBrewMDMEnrollmentConfigurationReader {
    DarwinBrewMDMEnrollmentConfigurationReader(
        testPath: "/private/tmp/brewmdm-enrollment-config-absent-\(UUID().uuidString)/enrollment.v1.json",
        expectedOwnerID: geteuid(),
        expectedGroupID: getegid(),
        expectedMode: S_IRUSR | S_IWUSR,
        managedPreference: { preference },
        managedDeviceName: { "Build Mac SERIAL0001" }
    )
}

/// A real configuration file owned by the test's own account, removed with the fixture.
private final class ManagedConfigurationFile {
    private let directory: URL
    private let file: URL

    init(_ contents: String) throws {
        directory = URL(filePath: "/private/tmp", directoryHint: .isDirectory).appending(
            path: "brewmdm-managed-enrollment-config-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        file = directory.appending(path: "enrollment.v1.json")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try Data(contents.utf8).write(to: file)
        guard chown(file.path, geteuid(), getegid()) == 0,
              chmod(file.path, S_IRUSR | S_IWUSR) == 0
        else {
            throw BrewMDMEnrollmentConfigurationError.unsafeRecord
        }
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    func reader(
        _ preference: ManagedEnrollmentPreference.Forced,
        expectedOwnerID: uid_t = geteuid()
    ) -> DarwinBrewMDMEnrollmentConfigurationReader {
        DarwinBrewMDMEnrollmentConfigurationReader(
            testPath: file.path,
            expectedOwnerID: expectedOwnerID,
            expectedGroupID: getegid(),
            expectedMode: S_IRUSR | S_IWUSR,
            managedPreference: { preference }
        )
    }
}
