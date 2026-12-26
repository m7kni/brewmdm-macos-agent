import BrewMDMProtocol
import BrewMDMEnrollmentTransport
import BrewMDMXPC
import CryptoKit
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

        try fixture.persist(binding)

        #expect(try fixture.read() == binding)
        let persistedBinding = try fixture.read()
        let platform: String = persistedBinding.platform
        let homebrewPrefix: String = persistedBinding.homebrewPrefix
        #expect(platform == "macos")
        #expect(homebrewPrefix == "/opt/homebrew")
        let persisted = try Data(contentsOf: fixture.bindingURL)
        #expect(persisted.prefix(4) == Data([0x42, 0x4d, 0x42, 0x04]))
        #expect(!persisted.isEmpty)
        #expect(!String(decoding: persisted, as: UTF8.self).contains("claim-secret"))
        #expect(!String(decoding: persisted, as: UTF8.self).contains("bearer-token"))
    }

    @Test("the store and helper admit the signed Mac vector only for its own key and configuration")
    func bindingV5Vectors() throws {
        let root = ProcessInfo.processInfo.environment["BREWMDM_PROTOCOL_ROOT"].map { URL(fileURLWithPath: $0) }
            ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appending(path: ".build/checkouts/brewmdm-protocol")
        let bytes = try Data(contentsOf: root.appending(path: "vectors/valid/device-enrollment-binding-v5.json"))
        let vectors = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let cases = try #require(vectors["cases"] as? [[String: Any]])
        let mac = try #require(cases.first { $0["name"] as? String == "macos" })
        let linux = try #require(cases.first { $0["name"] as? String == "linux" })
        let key = try DeviceAuthenticationProtocolV2.validateP256PublicKey(#require(vectors["publicKey"] as? String))
        let other = try DeviceAuthenticationProtocolV2.validateP256PublicKey(#require(vectors["otherPublicKey"] as? String))
        let signed = try vectorBytes(#require(mac["signedBytesHex"] as? String))
        let linuxSigned = try vectorBytes(#require(linux["signedBytesHex"] as? String))
        let signature = try DeviceAuthenticationProtocolV2.decodeCanonicalBase64URL(
            #require(mac["signature"] as? String), expectedByteCount: 64)
        let purpose = BrewMDMRootHelperDeviceIdentitySigningPurpose.deviceEnrollmentBindingV5
        #expect(purpose.admits(signed, publicKey: key))
        #expect(!purpose.admits(signed, publicKey: other))
        #expect(!purpose.admits(linuxSigned, publicKey: key))
        #expect(!purpose.admits(signed + Data([0]), publicKey: key))
        for otherPurpose in BrewMDMRootHelperDeviceIdentitySigningPurpose.allCases where otherPurpose != purpose {
            #expect(!otherPurpose.admits(signed, publicKey: key), "\(otherPurpose.rawValue)")
        }

        let fixture = try BindingStoreFixture()
        let file = fixture.directory.appending(path: "enrollment-binding.v5")
        func place(_ record: Data) throws {
            try record.write(to: file)
            try #require(chmod(file.path, S_IRUSR | S_IWUSR) == 0)
        }
        func store(_ origin: String) -> DarwinBrewMDMEnrollmentBindingStore {
            DarwinBrewMDMEnrollmentBindingStore(
                testDirectory: fixture.directory.path, expectedOwnerID: geteuid(), expectedGroupID: getegid(),
                configuration: VectorConfiguration(origin: origin))
        }
        try place(signed + signature)
        let disk = store("https://mdm.example.test")
        let binding = try disk.read(verifyingWith: key)
        #expect(binding.bindingV5?.claimId == "44556677-8899-aabb-ccdd-eeff00112233")
        #expect(try disk.signingMessage(for: binding) == signed)
        #expect(throws: BrewMDMEnrollmentBindingError.conflict) {
            try disk.persist(binding, signature: signature, verifyingWith: key)
        }
        #expect(throws: BrewMDMEnrollmentBindingError.corrupt) { try disk.read(verifyingWith: other) }
        #expect(throws: BrewMDMEnrollmentBindingError.corrupt) {
            try store("https://another.example.test").read(verifyingWith: key)
        }
        let refusals = try #require(vectors["recordRefusals"] as? [[String: String]])
        #expect(!refusals.isEmpty)
        for refusal in refusals {
            try place(vectorBytes(#require(refusal["record"])))
            do {
                _ = try disk.read(verifyingWith: key)
                Issue.record("unexpectedly opened \(refusal["name"] ?? "invalid record")")
            } catch BrewMDMEnrollmentBindingError.corrupt {
                continue
            } catch BrewMDMEnrollmentBindingError.unsafeRecord {
                continue
            }
        }
    }

    private func vectorBytes(_ text: String) throws -> Data {
        let bytes = Array(text.utf8)
        try #require(bytes.count.isMultiple(of: 2))
        return try Data(stride(from: 0, to: bytes.count, by: 2).map { index in
            let pair = try #require(String(bytes: bytes[index..<(index + 2)], encoding: .utf8))
            return try #require(UInt8(pair, radix: 16))
        })
    }

    @Test("v5 read resumes without configuration, rejects origin mismatch, and propagates config faults")
    func v5ConfigurationBoundary() throws {
        let fixture = try BindingStoreFixture()
        let key = P256.Signing.PrivateKey()
        let publicKey = key.publicKey.x963Representation
        let otherKey = P256.Signing.PrivateKey().publicKey.x963Representation
        let fingerprint = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(SHA256.hash(data: publicKey)))
        let v5 = try decodeBindingV5(fingerprint: fingerprint, approvalSource: "preauthorized")
        let binding = try BrewMDMEnrollmentBinding(v5)
        let signed = try DarwinBrewMDMEnrollmentBindingStore.signingMessage(for: binding)
        let signature = try key.signature(for: signed).rawRepresentation
        let configuredStore = DarwinBrewMDMEnrollmentBindingStore(
            testDirectory: fixture.directory.path, expectedOwnerID: geteuid(), expectedGroupID: getegid(),
            configuration: VectorConfiguration(origin: "https://mdm.example.test")
        )
        try configuredStore.persist(binding, signature: signature, verifyingWith: publicKey)

        let unconfiguredStore = DarwinBrewMDMEnrollmentBindingStore(
            testDirectory: fixture.directory.path, expectedOwnerID: geteuid(), expectedGroupID: getegid(),
            configuration: nil
        )
        #expect(try unconfiguredStore.read(verifyingWith: publicKey) == binding)
        #expect(throws: BrewMDMEnrollmentBindingError.corrupt) {
            _ = try unconfiguredStore.read(verifyingWith: otherKey)
        }
        let missingConfigStore = DarwinBrewMDMEnrollmentBindingStore(
            testDirectory: fixture.directory.path, expectedOwnerID: geteuid(), expectedGroupID: getegid(),
            configuration: FailingConfiguration(error: BrewMDMEnrollmentNotConfigured())
        )
        #expect(try missingConfigStore.read(verifyingWith: publicKey) == binding)
        let mismatchedOriginStore = DarwinBrewMDMEnrollmentBindingStore(
            testDirectory: fixture.directory.path, expectedOwnerID: geteuid(), expectedGroupID: getegid(),
            configuration: VectorConfiguration(origin: "https://other.example.test")
        )
        #expect(throws: BrewMDMEnrollmentBindingError.corrupt) {
            _ = try mismatchedOriginStore.read(verifyingWith: publicKey)
        }
        for configError in [BrewMDMEnrollmentConfigurationError.invalid, .unsafeRecord] {
            let failingStore = DarwinBrewMDMEnrollmentBindingStore(
                testDirectory: fixture.directory.path, expectedOwnerID: geteuid(), expectedGroupID: getegid(),
                configuration: FailingConfiguration(error: configError)
            )
            #expect(throws: configError) {
                _ = try failingStore.read(verifyingWith: publicKey)
            }
        }
    }

    @Test("v5 binding rejects unexpected approval source values instead of defaulting")
    func v5RejectsUnexpectedApprovalSource() throws {
        let fingerprint = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(repeating: 0x5a, count: 32))
        let interactive = try BrewMDMEnrollmentBinding(
            decodeBindingV5(fingerprint: fingerprint, approvalSource: "interactive")
        )
        #expect(interactive.approvalProvenance == .interactive)
        let preauthorised = try BrewMDMEnrollmentBinding(
            decodeBindingV5(fingerprint: fingerprint, approvalSource: "preauthorized")
        )
        #expect(preauthorised.approvalProvenance == .organisationalAuthorisation)
        for unexpected in ["", "unknown", "organisationalAuthorisation", "PREAUTHORIZED"] {
            let value = try decodeBindingV5(fingerprint: fingerprint, approvalSource: unexpected)
            #expect(throws: BrewMDMEnrollmentBindingError.invalid) {
                _ = try BrewMDMEnrollmentBinding(value)
            }
        }
    }

    private func decodeBindingV5(fingerprint: String, approvalSource: String) throws -> DeviceEnrollmentBindingV5 {
        let json = """
        {"protocolVersion":5,"origin":"https://mdm.example.test",\
        "instanceId":"123e4567-e89b-42d3-a456-426614174000",\
        "claimId":"123e4567-e89b-42d3-a456-426614174001",\
        "deviceId":"123e4567-e89b-42d3-a456-426614174002",\
        "keyId":"123e4567-e89b-42d3-a456-426614174003",\
        "deviceKeyFingerprint":"\(fingerprint)","deviceAuthorityVersion":1,\
        "expectedPolicyKeyEpoch":1,"platform":"macos",\
        "deviceIdentityCustody":"system-keychain-root-helper/v1",\
        "homebrewPrefix":"/opt/homebrew","approvalSource":"\(approvalSource)"}
        """
        return try JSONDecoder().decode(DeviceEnrollmentBindingV5.self, from: Data(json.utf8))
    }

    @Test("public organisational approval provenance survives binding restart")
    func organisationalApprovalProvenancePersists() throws {
        let fixture = try BindingStoreFixture()
        let binding = try fixture.binding(
            approvalProvenance: .organisationalAuthorisation
        )

        try fixture.persist(binding)

        #expect(try fixture.read().approvalProvenance == .organisationalAuthorisation)
        let bytes = try Data(contentsOf: fixture.bindingURL)
        #expect(!String(decoding: bytes, as: UTF8.self).contains("preAuthorization"))
        #expect(!String(decoding: bytes, as: UTF8.self).contains("claimSecret"))
    }

    @Test("an exact replay and any platform-prefix rebinding both fail closed")
    func refusesBindingChanges() throws {
        let fixture = try BindingStoreFixture()
        let binding = try fixture.binding()
        try fixture.persist(binding)

        #expect(throws: BrewMDMEnrollmentBindingError.conflict) {
            try fixture.persist(binding)
        }
        #expect(throws: BrewMDMEnrollmentBindingError.conflict) {
            try fixture.persist(fixture.binding(
                platform: "linux",
                homebrewPrefix: "/home/linuxbrew/.linuxbrew"
            ))
        }
        #expect(try fixture.read() == binding)
    }

    @Test("an exact pre-change v2 remains untouched while authenticated state creates v4")
    func preservesLegacyV2AndCreatesV4() throws {
        let fixture = try BindingStoreFixture()
        let legacyURL = fixture.directory.appending(path: "enrollment-binding.v2")
        let v4URL = fixture.directory.appending(path: "enrollment-binding.v4")
        let legacy = try #require(Data(base64Encoded: preChangeV2BindingBase64))
        #expect(legacy.prefix(4) == Data([0x42, 0x4d, 0x42, 0x02]))
        try legacy.write(to: legacyURL)
        #expect(chmod(legacyURL.path, S_IRUSR | S_IWUSR) == 0)
        #expect(throws: BrewMDMEnrollmentBindingError.absent) {
            _ = try fixture.read()
        }
        #expect(try Data(contentsOf: legacyURL) == legacy)

        let authenticatedBinding = try fixture.binding()
        try fixture.persist(authenticatedBinding)

        #expect(try fixture.read() == authenticatedBinding)
        #expect(try Data(contentsOf: legacyURL) == legacy)
        let v4 = try Data(contentsOf: v4URL)
        #expect(v4.prefix(4) == Data([0x42, 0x4d, 0x42, 0x04]))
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
        try fixture.persist(fixture.binding())

        var data = try Data(contentsOf: fixture.bindingURL)
        data[data.startIndex] ^= 0xff
        try data.write(to: fixture.bindingURL)
        #expect(chmod(fixture.bindingURL.path, S_IRUSR | S_IWUSR) == 0)
        #expect(throws: BrewMDMEnrollmentBindingError.corrupt) { try fixture.read() }

        try FileManager.default.removeItem(at: fixture.bindingURL)
        try fixture.persist(fixture.binding())
        var trailing = try Data(contentsOf: fixture.bindingURL)
        trailing.append(0)
        try trailing.write(to: fixture.bindingURL)
        #expect(chmod(fixture.bindingURL.path, S_IRUSR | S_IWUSR) == 0)
        #expect(throws: BrewMDMEnrollmentBindingError.corrupt) { try fixture.read() }

        try FileManager.default.removeItem(at: fixture.bindingURL)
        try fixture.persist(fixture.binding())
        #expect(chmod(fixture.bindingURL.path, S_IRUSR | S_IWUSR | S_IRGRP) == 0)
        #expect(throws: BrewMDMEnrollmentBindingError.unsafeRecord) { try fixture.read() }
    }

    @Test("refuses a v3 binding substitution with a recomputed unkeyed digest")
    func refusesRecomputedUnkeyedV3Forgery() throws {
        let fixture = try BindingStoreFixture()
        var forged = try #require(Data(base64Encoded: legacyV3BindingBase64))
        let digestStart = forged.count - DeviceAuthenticationV2Limits.digestBytes
        let body = forged.prefix(digestStart)
        let deviceID = try #require(body.range(of: Data("123e4567-e89b-42d3-a456-426614174002".utf8)))
        forged.replaceSubrange(
            deviceID,
            with: Data("123e4567-e89b-42d3-a456-426614174099".utf8)
        )
        forged.replaceSubrange(
            digestStart..<forged.endIndex,
            with: Data(SHA256.hash(data: forged.prefix(digestStart)))
        )
        try forged.write(to: fixture.legacyV3URL)
        #expect(chmod(fixture.legacyV3URL.path, S_IRUSR | S_IWUSR) == 0)

        #expect(throws: BrewMDMEnrollmentBindingError.absent) { try fixture.read() }
    }

    @Test("refuses a v4 frame under a different root-helper identity")
    func refusesWrongVerificationKey() throws {
        let fixture = try BindingStoreFixture()
        try fixture.persist(fixture.binding())
        let wrongKey = P256.Signing.PrivateKey().publicKey.x963Representation

        #expect(throws: BrewMDMEnrollmentBindingError.corrupt) {
            try fixture.store().read(verifyingWith: wrongKey)
        }
    }

    @Test("refuses malformed signatures and signatures replayed over another binding")
    func refusesMalformedAndReplayedSignatures() throws {
        let fixture = try BindingStoreFixture()
        let binding = try fixture.binding()
        let signature = try fixture.signature(for: binding)
        var malformed = try fixture.frame(for: binding, signature: signature)
        malformed.removeLast()
        try malformed.write(to: fixture.bindingURL)
        #expect(chmod(fixture.bindingURL.path, S_IRUSR | S_IWUSR) == 0)
        #expect(throws: BrewMDMEnrollmentBindingError.corrupt) { try fixture.read() }

        let substituted = try fixture.binding(deviceID: "123e4567-e89b-42d3-a456-426614174099")
        try fixture.frame(for: substituted, signature: signature).write(to: fixture.bindingURL)
        #expect(chmod(fixture.bindingURL.path, S_IRUSR | S_IWUSR) == 0)
        #expect(throws: BrewMDMEnrollmentBindingError.corrupt) { try fixture.read() }
    }

    @Test("refuses a signature made over a different binding frame domain")
    func refusesDomainMismatch() throws {
        let fixture = try BindingStoreFixture()
        let binding = try fixture.binding()
        let message = try DarwinBrewMDMEnrollmentBindingStore.signingMessage(for: binding)
        let body = message.dropFirst(BindingStoreFixture.bindingSignatureDomain.count)
        let signature = try fixture.sign(
            Data("brewmdm/other-frame/v1".utf8) + Data([0]) + body
        )
        try (Data(body) + signature).write(to: fixture.bindingURL)
        #expect(chmod(fixture.bindingURL.path, S_IRUSR | S_IWUSR) == 0)

        #expect(throws: BrewMDMEnrollmentBindingError.corrupt) { try fixture.read() }
    }

    @Test("rejects a symlink in place of the service-owned binding")
    func rejectsSymlink() throws {
        let fixture = try BindingStoreFixture()
        try fixture.persist(fixture.binding())
        let replacement = fixture.directory.appending(path: "replacement")
        try FileManager.default.moveItem(at: fixture.bindingURL, to: replacement)
        try FileManager.default.createSymbolicLink(
            at: fixture.bindingURL,
            withDestinationURL: replacement
        )

        #expect(throws: BrewMDMEnrollmentBindingError.unsafeRecord) { try fixture.read() }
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

private let legacyV3BindingBase64 =
    "Qk1CAwASaHR0cHM6Ly9icmV3bWRtLnVrACQxMjNlNDU2Ny1lODliLTQyZDMtYTQ1Ni00MjY2MTQxNzQwMDAAJDEyM2U0NTY3LWU4OWItNDJkMy1hNDU2LTQyNjYxNDE3NDAwMgAkMTIzZTQ1NjctZTg5Yi00MmQzLWE0NTYtNDI2NjE0MTc0MDAzACBaWlpaWlpaWlpaWlpaWlpaWlpaWlpaWlpaWlpaWlpaWgAIAAAAAAAAAAEAAQEACAAAAAAAAAABAAVtYWNvcwANL29wdC9ob21lYnJld/tnZ7y5Q5beqwqv7fj7wg/W9LxLrzAHbGHaOrbXSYzf"

private struct VectorConfiguration: BrewMDMEnrollmentConfigurationReading {
    let origin: String

    func read() throws -> BrewMDMEnrollmentConfiguration {
        try BrewMDMEnrollmentConfiguration(
            origin: EnrollmentOrigin(#require(URL(string: origin))), proposedDeviceName: "Mac", proposedPlacement: nil)
    }
}

private struct FailingConfiguration: BrewMDMEnrollmentConfigurationReading {
    let error: any Error

    func read() throws -> BrewMDMEnrollmentConfiguration {
        throw error
    }
}

private final class BindingStoreFixture {
    static let bindingSignatureDomain =
        Data("brewmdm/enrollment-binding/v4".utf8) + Data([0])
    let directory: URL
    let bindingURL: URL
    let legacyV3URL: URL
    private let signingKey = P256.Signing.PrivateKey()

    init() throws {
        directory = URL(filePath: "/private/tmp", directoryHint: .isDirectory).appending(
            path: "brewmdm-enrollment-binding-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        bindingURL = directory.appending(path: "enrollment-binding.v4")
        legacyV3URL = directory.appending(path: "enrollment-binding.v3")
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

    func persist(_ binding: BrewMDMEnrollmentBinding) throws {
        try store().persist(
            binding,
            signature: try signature(for: binding),
            verifyingWith: signingKey.publicKey.x963Representation
        )
    }

    func signature(for binding: BrewMDMEnrollmentBinding) throws -> Data {
        try sign(DarwinBrewMDMEnrollmentBindingStore.signingMessage(for: binding))
    }

    func sign(_ message: Data) throws -> Data {
        try signingKey.signature(for: message).rawRepresentation
    }

    func frame(for binding: BrewMDMEnrollmentBinding, signature: Data) throws -> Data {
        let message = try DarwinBrewMDMEnrollmentBindingStore.signingMessage(for: binding)
        return Data(message.dropFirst(Self.bindingSignatureDomain.count)) + signature
    }

    func read() throws -> BrewMDMEnrollmentBinding {
        try store().read(verifyingWith: signingKey.publicKey.x963Representation)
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
        expectedPolicyKeyEpoch: UInt64? = 1,
        approvalProvenance: EnrollmentApprovalProvenance = .interactive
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
            homebrewPrefix: homebrewPrefix,
            approvalProvenance: approvalProvenance
        )
    }
}
