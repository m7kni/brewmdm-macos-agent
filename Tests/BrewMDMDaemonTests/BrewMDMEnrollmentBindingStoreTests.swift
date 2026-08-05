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
        let persisted = try Data(contentsOf: fixture.bindingURL)
        #expect(!persisted.isEmpty)
        #expect(!String(decoding: persisted, as: UTF8.self).contains("claim-secret"))
        #expect(!String(decoding: persisted, as: UTF8.self).contains("bearer-token"))
    }

    @Test("an exact replay is idempotent but any binding change fails closed")
    func refusesBindingChanges() throws {
        let fixture = try BindingStoreFixture()
        let binding = try fixture.binding()
        let store = fixture.store()
        try store.persist(binding)

        try store.persist(binding)
        #expect(throws: BrewMDMEnrollmentBindingError.conflict) {
            try store.persist(fixture.binding(deviceID: "123e4567-e89b-42d3-a456-426614174099"))
        }
        #expect(try store.read() == binding)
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

private final class BindingStoreFixture {
    let directory: URL
    let bindingURL: URL

    init() throws {
        directory = URL(filePath: "/private/tmp", directoryHint: .isDirectory).appending(
            path: "brewmdm-enrollment-binding-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        bindingURL = directory.appending(path: "enrollment-binding.v2")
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
        expectedPolicyKeyEpoch: UInt64? = 1
    ) throws -> BrewMDMEnrollmentBinding {
        try BrewMDMEnrollmentBinding(
            origin: origin,
            instanceID: "123e4567-e89b-42d3-a456-426614174000",
            deviceID: deviceID,
            keyID: "123e4567-e89b-42d3-a456-426614174003",
            keyFingerprint: fingerprint,
            deviceAuthorityVersion: 1,
            expectedPolicyKeyEpoch: expectedPolicyKeyEpoch
        )
    }
}
