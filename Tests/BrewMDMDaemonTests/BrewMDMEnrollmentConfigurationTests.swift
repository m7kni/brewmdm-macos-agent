import BrewMDMProtocol
import Darwin
import Foundation
import Testing

@testable import BrewMDMDaemon

@Suite("daemon enrollment configuration")
struct BrewMDMEnrollmentConfigurationTests {
    @Test("reads only the canonical origin and protocol-bounded presentation inputs")
    func readsExactConfiguration() throws {
        let fixture = try ConfigurationFixture(
            #"{"origin":"https://brewmdm.uk","proposedDeviceName":"Build Mac","proposedPlacement":"engineering/macos"}"#
        )

        let configuration = try fixture.reader().read()

        #expect(configuration.origin.url.absoluteString == "https://brewmdm.uk")
        #expect(configuration.proposedDeviceName == "Build Mac")
        #expect(configuration.proposedPlacement == "engineering/macos")
    }

    @Test("accepts an explicit null placement")
    func acceptsNullPlacement() throws {
        let fixture = try ConfigurationFixture(
            #"{"origin":"https://brewmdm.uk","proposedDeviceName":"Build Mac","proposedPlacement":null}"#
        )

        #expect(try fixture.reader().read().proposedPlacement == nil)
    }

    @Test(
        "rejects noncanonical origins unknown duplicate and protocol-out-of-bound fields",
        arguments: [
            #"{"origin":"http://brewmdm.uk","proposedDeviceName":"Build Mac","proposedPlacement":null}"#,
            #"{"origin":"https://brewmdm.uk/path","proposedDeviceName":"Build Mac","proposedPlacement":null}"#,
            #"{"origin":"https://brewmdm.uk","proposedDeviceName":"Build Mac","proposedPlacement":null,"secret":"forbidden"}"#,
            #"{"origin":"https://brewmdm.uk","origin":"https://other.example","proposedDeviceName":"Build Mac","proposedPlacement":null}"#,
            #"{"origin":"https://brewmdm.uk","proposedDeviceName":"","proposedPlacement":null}"#,
            #"{"origin":"https://brewmdm.uk","proposedDeviceName":"Build\u007fMac","proposedPlacement":null}"#,
            #"{"origin":"https://brewmdm.uk","proposedDeviceName":"Build Mac","proposedPlacement":""}"#,
        ]
    )
    func rejectsInvalidConfiguration(_ contents: String) throws {
        let fixture = try ConfigurationFixture(contents)

        #expect(throws: BrewMDMEnrollmentConfigurationError.invalid) {
            try fixture.reader().read()
        }
    }

    @Test("uses the generated name and placement byte bounds")
    func usesGeneratedBounds() throws {
        let name = String(repeating: "n", count: DeviceAuthenticationV2Limits.deviceNameUtf8Bytes)
        let placement = String(
            repeating: "p",
            count: DeviceAuthenticationV2Limits.placementUtf8Bytes
        )
        let accepted = try ConfigurationFixture(
            #"{"origin":"https://brewmdm.uk","proposedDeviceName":"\#(name)","proposedPlacement":"\#(placement)"}"#
        )
        #expect(try accepted.reader().read().proposedDeviceName == name)

        let rejected = try ConfigurationFixture(
            #"{"origin":"https://brewmdm.uk","proposedDeviceName":"\#(name)n","proposedPlacement":null}"#
        )
        #expect(throws: BrewMDMEnrollmentConfigurationError.invalid) {
            try rejected.reader().read()
        }
    }

    @Test("rejects symlinks unexpected ownership and writable modes")
    func rejectsUnsafeRecord() throws {
        let fixture = try ConfigurationFixture(
            #"{"origin":"https://brewmdm.uk","proposedDeviceName":"Build Mac","proposedPlacement":null}"#
        )
        #expect(chmod(fixture.file.path, S_IRUSR | S_IWUSR | S_IRGRP) == 0)
        #expect(throws: BrewMDMEnrollmentConfigurationError.unsafeRecord) {
            try fixture.reader().read()
        }

        #expect(chmod(fixture.file.path, S_IRUSR | S_IWUSR) == 0)
        let wrongOwner = geteuid() == uid_t.max ? 0 : geteuid() + 1
        #expect(throws: BrewMDMEnrollmentConfigurationError.unsafeRecord) {
            try fixture.reader(expectedOwnerID: wrongOwner).read()
        }

        let replacement = fixture.directory.appending(path: "replacement")
        try FileManager.default.moveItem(at: fixture.file, to: replacement)
        try FileManager.default.createSymbolicLink(
            at: fixture.file,
            withDestinationURL: replacement
        )
        #expect(throws: BrewMDMEnrollmentConfigurationError.unsafeRecord) {
            try fixture.reader().read()
        }
    }
}

private final class ConfigurationFixture {
    let directory: URL
    let file: URL

    init(_ contents: String) throws {
        directory = URL(filePath: "/private/tmp", directoryHint: .isDirectory).appending(
            path: "brewmdm-enrollment-config-\(UUID().uuidString)",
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
        expectedOwnerID: uid_t = geteuid()
    ) -> DarwinBrewMDMEnrollmentConfigurationReader {
        DarwinBrewMDMEnrollmentConfigurationReader(
            testPath: file.path,
            expectedOwnerID: expectedOwnerID,
            expectedGroupID: getegid(),
            expectedMode: S_IRUSR | S_IWUSR
        )
    }
}
