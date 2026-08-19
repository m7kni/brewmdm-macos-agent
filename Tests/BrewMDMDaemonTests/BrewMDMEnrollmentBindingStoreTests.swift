import BrewMDMProtocol
import Darwin
import Foundation
import Testing

@testable import BrewMDMDaemon

@Suite("daemon enrollment binding store")
struct BrewMDMEnrollmentBindingStoreTests {
    @Test("creates one integrity-checked binding and reads it back exactly")
    func createsAndReadsBinding() throws {
        let fixture = try BindingStoreFixture()
        let binding = try fixture.binding()

        try fixture.store().persist(binding)

        #expect(try fixture.store().read() == binding)
        let persistedBinding = try fixture.store().read()
        let platform: String = persistedBinding.platform
        let homebrewPrefix: String = persistedBinding.homebrewPrefix
        #expect(platform == "macos")
        #expect(homebrewPrefix == "/opt/homebrew")
        let persisted = try Data(contentsOf: fixture.bindingURL)
        #expect(persisted.prefix(4) == Data([0x42, 0x4d, 0x42, 0x03]))
        #expect(!persisted.isEmpty)
        #expect(!String(decoding: persisted, as: UTF8.self).contains("claim-secret"))
        #expect(!String(decoding: persisted, as: UTF8.self).contains("bearer-token"))
    }

    @Test("an exact replay and any platform-prefix rebinding both fail closed")
    func refusesBindingChanges() throws {
        let fixture = try BindingStoreFixture()
        let binding = try fixture.binding()
        let store = fixture.store()
        try store.persist(binding)

        #expect(throws: BrewMDMEnrollmentBindingError.conflict) {
            try store.persist(binding)
        }
        #expect(throws: BrewMDMEnrollmentBindingError.conflict) {
            try store.persist(fixture.binding(
                platform: "linux",
                homebrewPrefix: "/home/linuxbrew/.linuxbrew"
            ))
        }
        #expect(try store.read() == binding)
    }

    @Test("an exact pre-change v2 remains untouched while authenticated state creates v3")
    func preservesLegacyV2AndCreatesV3() throws {
        let fixture = try BindingStoreFixture()
        let legacyURL = fixture.directory.appending(path: "enrollment-binding.v2")
        let v3URL = fixture.directory.appending(path: "enrollment-binding.v3")
        let legacy = try #require(Data(base64Encoded: preChangeV2BindingBase64))
        #expect(legacy.prefix(4) == Data([0x42, 0x4d, 0x42, 0x02]))
        try legacy.write(to: legacyURL)
        #expect(chmod(legacyURL.path, S_IRUSR | S_IWUSR) == 0)
        let store = fixture.store()

        #expect(throws: BrewMDMEnrollmentBindingError.absent) {
            _ = try store.read()
        }
        #expect(try Data(contentsOf: legacyURL) == legacy)

        let authenticatedBinding = try fixture.binding()
        try store.persist(authenticatedBinding)

        #expect(try store.read() == authenticatedBinding)
        #expect(try Data(contentsOf: legacyURL) == legacy)
        let v3 = try Data(contentsOf: v3URL)
        #expect(v3.prefix(4) == Data([0x42, 0x4d, 0x42, 0x03]))
    }

    @Test("legacy lookup distinguishes confirmed absence from indeterminate failure")
    func legacyLookupFailsClosedUnlessAbsentIsConfirmed() throws {
        #expect(try DarwinBrewMDMEnrollmentBindingStore.interpretEntryLookup(
            result: 0,
            failureErrno: EIO
        ))
        #expect(try !DarwinBrewMDMEnrollmentBindingStore.interpretEntryLookup(
            result: -1,
            failureErrno: ENOENT
        ))
        for failureErrno in [EACCES, EIO, ESTALE] {
            #expect(throws: BrewMDMEnrollmentBindingError.unsafeRecord) {
                try DarwinBrewMDMEnrollmentBindingStore.interpretEntryLookup(
                    result: -1,
                    failureErrno: failureErrno
                )
            }
        }
    }

    @Test("rejects content corruption trailing data and unsafe record metadata")
    func rejectsCorruptOrUnsafeBinding() throws {
        let fixture = try BindingStoreFixture()
        let store = fixture.store()
        try store.persist(fixture.binding())

        var data = try Data(contentsOf: fixture.bindingURL)
        data[data.startIndex] ^= 0xff
        try data.write(to: fixture.bindingURL)
        #expect(chmod(fixture.bindingURL.path, S_IRUSR | S_IWUSR) == 0)
        #expect(throws: BrewMDMEnrollmentBindingError.corrupt) { try store.read() }

        try FileManager.default.removeItem(at: fixture.bindingURL)
        try store.persist(fixture.binding())
        var trailing = try Data(contentsOf: fixture.bindingURL)
        trailing.append(0)
        try trailing.write(to: fixture.bindingURL)
        #expect(chmod(fixture.bindingURL.path, S_IRUSR | S_IWUSR) == 0)
        #expect(throws: BrewMDMEnrollmentBindingError.corrupt) { try store.read() }

        try FileManager.default.removeItem(at: fixture.bindingURL)
        try store.persist(fixture.binding())
        #expect(chmod(fixture.bindingURL.path, S_IRUSR | S_IWUSR | S_IRGRP) == 0)
        #expect(throws: BrewMDMEnrollmentBindingError.unsafeRecord) { try store.read() }
    }

    @Test("rejects a symlink in place of the service-owned binding")
    func rejectsSymlink() throws {
        let fixture = try BindingStoreFixture()
        let store = fixture.store()
        try store.persist(fixture.binding())
        let replacement = fixture.directory.appending(path: "replacement")
        try FileManager.default.moveItem(at: fixture.bindingURL, to: replacement)
        try FileManager.default.createSymbolicLink(
            at: fixture.bindingURL,
            withDestinationURL: replacement
        )

        #expect(throws: BrewMDMEnrollmentBindingError.unsafeRecord) { try store.read() }
    }

    @Test("binding fields require canonical HTTPS and protocol-sized immutable identities")
    func validatesBindingFields() throws {
        let fixture = try BindingStoreFixture()
        #expect(throws: BrewMDMEnrollmentBindingError.invalid) {
            try fixture.binding(origin: "https://brewmdm.uk/path")
        }
        #expect(throws: BrewMDMEnrollmentBindingError.invalid) {
            try fixture.binding(deviceID: "not-a-uuid")
        }
        #expect(throws: BrewMDMEnrollmentBindingError.invalid) {
            try fixture.binding(
                fingerprint: Data(
                    repeating: 0,
                    count: DeviceAuthenticationV2Limits.digestBytes - 1
                )
            )
        }
    }

    @Test("only a committed policy epoch floor can mint bootstrap authority")
    func mintsBootstrapAuthorityFromCommittedFloor() throws {
        let fixture = try BindingStoreFixture()

        #expect(
            String(describing: try fixture.binding().policyBootstrapAuthority())
                == "PolicyBootstrapAuthority(<redacted>)"
        )
        #expect(throws: BrewMDMEnrollmentBindingError.policyTrustUnavailable) {
            _ = try fixture.binding(expectedPolicyKeyEpoch: nil).policyBootstrapAuthority()
        }
    }
}

// Exact output of the pre-change v2 encoder for the fixture binding below.
// It intentionally contains no platform or Homebrew-prefix fields.
private let preChangeV2BindingBase64 =
    "Qk1CAgASaHR0cHM6Ly9icmV3bWRtLnVrACQxMjNlNDU2Ny1lODliLTQyZDMtYTQ1Ni00MjY2MTQxNzQwMDAAJDEyM2U0NTY3LWU4OWItNDJkMy1hNDU2LTQyNjYxNDE3NDAwMgAkMTIzZTQ1NjctZTg5Yi00MmQzLWE0NTYtNDI2NjE0MTc0MDAzACBaWlpaWlpaWlpaWlpaWlpaWlpaWlpaWlpaWlpaWlpaWgAIAAAAAAAAAAEAAQEACAAAAAAAAAABpM0uiVR0+2Mrb7KiPpEaYzRUMq5U4i1gjlIuqiODIG8="

private final class BindingStoreFixture {
    let directory: URL
    let bindingURL: URL

    init() throws {
        directory = URL(filePath: "/private/tmp", directoryHint: .isDirectory).appending(
            path: "brewmdm-enrollment-binding-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        bindingURL = directory.appending(path: "enrollment-binding.v3")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        guard chown(directory.path, geteuid(), getegid()) == 0,
              chmod(directory.path, S_IRWXU) == 0
        else {
            throw BrewMDMEnrollmentBindingError.unsafeRecord
        }
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    func store() -> DarwinBrewMDMEnrollmentBindingStore {
        DarwinBrewMDMEnrollmentBindingStore(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid()
        )
    }

    func binding(
        origin: String = "https://brewmdm.uk",
        deviceID: String = "123e4567-e89b-42d3-a456-426614174002",
        fingerprint: Data = Data(
            repeating: 0x5a,
            count: DeviceAuthenticationV2Limits.digestBytes
        ),
        platform: String = "macos",
        homebrewPrefix: String = "/opt/homebrew",
        expectedPolicyKeyEpoch: UInt64? = 1
    ) throws -> BrewMDMEnrollmentBinding {
        try BrewMDMEnrollmentBinding(
            origin: origin,
            instanceID: "123e4567-e89b-42d3-a456-426614174000",
            deviceID: deviceID,
            keyID: "123e4567-e89b-42d3-a456-426614174003",
            keyFingerprint: fingerprint,
            deviceAuthorityVersion: 1,
            expectedPolicyKeyEpoch: expectedPolicyKeyEpoch,
            platform: platform,
            homebrewPrefix: homebrewPrefix
        )
    }
}
