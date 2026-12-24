import BrewMDMDeviceIdentity
import BrewMDMInventoryCollector
import BrewMDMProtocol
import Darwin
import Dispatch
import Foundation
import Synchronization
import Testing

@testable import BrewMDMDaemon
@testable import BrewMDMEnrollmentTransport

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
        #expect(configuration.enrollmentTokenSource == nil)
    }

    @Test("deployment token delivery is explicit and cannot mix with a retired one-use coordinate", arguments: ["file", "profile"])
    func managedEnrollmentSource(_ source: String) throws {
        let fields = #""origin":"https://brewmdm.uk","proposedDeviceName":"Build Mac","proposedPlacement":null,"enrollmentTokenSource":"\#(source)""#
        let configuration = try readConfiguration("{\(fields)}")
        #expect(configuration.enrollmentTokenSource?.rawValue == source)
        let coordinate = #""instanceId":"11111111-1111-4111-8111-111111111111","authorizationId":"22222222-2222-4222-8222-222222222222""#
        #expect(throws: BrewMDMEnrollmentConfigurationError.invalid) {
            try readConfiguration("{\(fields),\(coordinate)}")
        }
    }

    @Test("only a forced token for the configured API origin is usable")
    func managedPreferenceAdmission() {
        let origin = "https://brewmdm.uk"
        let bytes = Data(repeating: 7, count: DeviceAuthenticationV2Limits.credentialBytes)
        let value = ["origin": origin, "token": DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(bytes)]
        #expect(ManagedEnrollmentPreference.decode(value, forced: true, origin: origin) == bytes)
        #expect(ManagedEnrollmentPreference.decode(value, forced: false, origin: origin) == nil)
        #expect(ManagedEnrollmentPreference.decode(value, forced: true, origin: "https://other.example.com") == nil)
        #expect(ManagedEnrollmentPreference.decode(["origin": origin, "token": "invalid"], forced: true, origin: origin) == nil)
    }

    @Test("a forced dictionary outside the closed token shape supplies no token")
    func managedPreferenceRefusesOpenShapes() {
        let origin = "https://brewmdm.uk"
        let token = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
            Data(repeating: 7, count: DeviceAuthenticationV2Limits.credentialBytes)
        )
        #expect(ManagedEnrollmentPreference.decode(nil, forced: true, origin: origin) == nil)
        #expect(ManagedEnrollmentPreference.decode(["origin": origin], forced: true, origin: origin) == nil)
        #expect(ManagedEnrollmentPreference.decode(["token": token], forced: true, origin: origin) == nil)
        #expect(ManagedEnrollmentPreference.decode(
            ["origin": origin, "token": token, "proposedDeviceName": "Build Mac"], forced: true, origin: origin
        ) == nil)
    }

    @Test("a retired one-use coordinate names the staged token file and nothing else")
    func readsRetiredCoordinate() throws {
        let fixture = try ConfigurationFixture(
            #"{"origin":"https://brewmdm.uk","proposedDeviceName":"Build Mac","proposedPlacement":null"#
                + #", "instanceId":"11111111-1111-4111-8111-111111111111""#
                + #", "authorizationId":"22222222-2222-4222-8222-222222222222"}"#
        )

        let configuration = try fixture.reader().read()

        #expect(configuration.enrollmentTokenSource == .file)
        #expect(configuration.proposedDeviceName == "Build Mac")
    }

    @Test(
        "rejects partial noncanonical and open retired coordinate shapes",
        arguments: [
            #"{"origin":"https://brewmdm.uk","proposedDeviceName":"Build Mac","proposedPlacement":null,"instanceId":"11111111-1111-4111-8111-111111111111"}"#,
            #"{"origin":"https://brewmdm.uk","proposedDeviceName":"Build Mac","proposedPlacement":null,"authorizationId":"22222222-2222-4222-8222-222222222222"}"#,
            #"{"origin":"https://brewmdm.uk","proposedDeviceName":"Build Mac","proposedPlacement":null"#
                + #", "instanceId":"11111111-1111-4111-8111-111111111111""#
                + #", "authorizationId":"22222222-2222-4222-8222-222222222222","extra":null}"#,
            #"{"origin":"https://brewmdm.uk","proposedDeviceName":"Build Mac","proposedPlacement":null"#
                + #", "instanceId":"11111111-1111-4111-8111-111111111111""#
                + #", "authorizationId":"22222222-2222-4222-8222-22222222222A"}"#,
        ]
    )
    func rejectsInvalidRetiredCoordinateShape(_ contents: String) throws {
        let fixture = try ConfigurationFixture(contents)

        #expect(throws: BrewMDMEnrollmentConfigurationError.invalid) {
            try fixture.reader().read()
        }
    }

    @Test("rejects BOM trailing bytes and duplicate coordinate keys")
    func rejectsNonCanonicalJSONEnvelope() throws {
        let valid =
            #"{"origin":"https://brewmdm.uk","proposedDeviceName":"Build Mac","proposedPlacement":null"#
            + #", "instanceId":"11111111-1111-4111-8111-111111111111""#
            + #", "authorizationId":"22222222-2222-4222-8222-222222222222"}"#
        let values = [
            Data([0xef, 0xbb, 0xbf]) + Data(valid.utf8),
            Data((valid + "x").utf8),
            Data((
                #"{"origin":"https://brewmdm.uk","proposedDeviceName":"Build Mac","proposedPlacement":null"#
                    + #", "instanceId":"11111111-1111-4111-8111-111111111111""#
                    + #", "instanceId":"11111111-1111-4111-8111-111111111111""#
                    + #", "authorizationId":"22222222-2222-4222-8222-222222222222"}"#
            ).utf8),
        ]

        for value in values {
            let fixture = try ConfigurationFixture(value)
            #expect(throws: BrewMDMEnrollmentConfigurationError.invalid) {
                try fixture.reader().read()
            }
        }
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

    @Test(
        "reads an optional approval origin in both forms and leaves the API origin alone",
        arguments: [
            #"{"origin":"https://brewmdm.uk","proposedDeviceName":"Build Mac","proposedPlacement":null"#,
            #"{"origin":"https://brewmdm.uk","proposedDeviceName":"Build Mac","proposedPlacement":null"#
                + #", "instanceId":"11111111-1111-4111-8111-111111111111""#
                + #", "authorizationId":"22222222-2222-4222-8222-222222222222""#,
        ]
    )
    func readsApprovalOrigin(_ form: String) throws {
        for approval in ["https://approve.example", "https://approve.example:8443", "https://brewmdm.uk"] {
            let split = try readConfiguration(form + #","approvalOrigin":"\#(approval)"}"#)
            let plain = try readConfiguration(form + "}")

            #expect(split.approvalOrigin == (try EnrollmentApprovalOrigin(approval)))
            #expect(plain.approvalOrigin == nil)
            #expect(split.origin == plain.origin)
            #expect(split.origin.url.absoluteString == "https://brewmdm.uk")
            #expect(split.enrollmentTokenSource == plain.enrollmentTokenSource)
        }
    }

    @Test(
        "rejects an approval origin that is not one bare canonical HTTPS origin string",
        arguments: [
            #""http://approve.example""#, #""https://approve.example/""#,
            #""https://approve.example/activate-device""#, #""https://approve.example?x=1""#,
            #""https://approve.example#x""#, #""https://user@approve.example""#,
            #""https://approve.example:443""#, #""https://Approve.example""#,
            #""https://approve.example\n""#, #""https://approve.example\u0000""#,
            #""https://approve.example https://other.example""#, #""""#,
            "null", "true", "1", "{}", #"["https://approve.example"]"#,
        ]
    )
    func rejectsInvalidApprovalOrigin(_ value: String) throws {
        let contents = #"{"origin":"https://brewmdm.uk","proposedDeviceName":"Build Mac","proposedPlacement":null"#
            + #","approvalOrigin":\#(value)}"#

        #expect(throws: BrewMDMEnrollmentConfigurationError.invalid) {
            try readConfiguration(contents)
        }
    }

    @Test("an approval origin relaxes no other key")
    func approvalOriginRelaxesNothing() throws {
        let valid = [
            "proposedDeviceName": #""Build Mac""#,
            "origin": #""https://brewmdm.uk""#,
            "proposedPlacement": "null",
            "approvalOrigin": #""https://approve.example""#,
        ]
        func document(_ members: [String: String], appending extra: String = "") -> String {
            "{" + members.sorted { $0.key < $1.key }.map { #""\#($0.key)":\#($0.value)"# }.joined(separator: ",") + extra + "}"
        }
        _ = try readConfiguration(document(valid))

        var rejected = [
            // Duplicates, plain and spelled with an escape.
            document(valid, appending: #","approvalOrigin":"https://approve.example""#),
            document(valid, appending: #","approval\u004frigin":"https://other.example""#),
            // Unknown and near-miss names.
            document(valid, appending: #","extra":null"#),
            document(valid, appending: #","approvalorigin":"https://approve.example""#),
            // Half of the retired one-use coordinate.
            document(valid, appending: #","instanceId":"11111111-1111-4111-8111-111111111111""#),
            document(valid, appending: #","authorizationId":"22222222-2222-4222-8222-222222222222""#),
            // The API origin keeps its own rule.
            document(valid.merging(["origin": #""http://brewmdm.uk""#]) { $1 }),
        ]
        // Every required key is still required.
        for key in ["origin", "proposedDeviceName", "proposedPlacement"] {
            rejected.append(document(valid.filter { $0.key != key }))
        }
        for contents in rejected {
            #expect(throws: BrewMDMEnrollmentConfigurationError.invalid, "\(contents)") {
                try readConfiguration(contents)
            }
        }
    }

    @Test("uses the generated canonical origin byte bound for the approval origin")
    func usesGeneratedApprovalOriginBound() throws {
        let labels = "https://" + Array(repeating: String(repeating: "a", count: 63), count: 3)
            .joined(separator: ".") + "."
        let longest = labels + String(
            repeating: "b",
            count: EffectivePolicyV2Generated.canonicalOriginUtf8Bytes - labels.utf8.count
        )
        #expect(longest.utf8.count == EffectivePolicyV2Generated.canonicalOriginUtf8Bytes)
        let prefix = #"{"origin":"https://brewmdm.uk","proposedDeviceName":"Build Mac","proposedPlacement":null"#

        let accepted = try readConfiguration(prefix + #","approvalOrigin":"\#(longest)"}"#)
        #expect(try accepted.approvalOrigin == EnrollmentApprovalOrigin(longest))

        #expect(throws: BrewMDMEnrollmentConfigurationError.invalid) {
            try readConfiguration(prefix + #","approvalOrigin":"\#(longest)b"}"#)
        }
    }

    @Test(
        "the production interactive client takes both origins from the configuration",
        arguments: [nil, "https://approve.example"] as [String?]
    )
    func composesInteractiveClient(_ approval: String?) throws {
        let approvalOrigin = try approval.map { try EnrollmentApprovalOrigin($0) }
        let client = ProductionBrewMDMEnrollmentStarter.interactiveClient(
            configuration: BrewMDMEnrollmentConfiguration(
                origin: try EnrollmentOrigin(#require(URL(string: "https://brewmdm.uk"))),
                approvalOrigin: approvalOrigin,
                proposedDeviceName: "Build Mac",
                proposedPlacement: nil
            ),
            signingKey: UnusedSigningKey()
        )

        #expect(client.origin.url.absoluteString == "https://brewmdm.uk")
        #expect(client.approvalOrigin == approvalOrigin)
        #expect(client.macIdentity == EnrollmentMacIdentity(
            serialNumber: platformSerialNumber(), hardwareUUID: platformHardwareUUID()
        ))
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

    @Test("retains valid capability until it is explicitly removed")
    func consumesPreauthorisation() throws {
        let material = Data((0..<DeviceAuthenticationV2Limits.credentialBytes).map(UInt8.init))
        let fixture = try PreauthorisationFixture(
            DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(material)
        )

        let consumer = fixture.consumer()
        let consumed = try consumer.consume()

        #expect(consumed == material)
        #expect(FileManager.default.fileExists(atPath: fixture.file.path))
        try consumer.remove(material)
        #expect(!FileManager.default.fileExists(atPath: fixture.file.path))
    }

    @Test("pins the accepted trusted same-UID capability unlink residual")
    func preservesCapabilityReplacementAtUnlinkBoundary() throws {
        let material = Data(repeating: 0x31, count: DeviceAuthenticationV2Limits.credentialBytes)
        let fixture = try PreauthorisationFixture(
            DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(material)
        )
        let original = fixture.directory.appending(path: "retained-original")
        let replacementBytes = Data(DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
            Data(repeating: 0x32, count: DeviceAuthenticationV2Limits.credentialBytes)
        ).utf8)
        let capabilityFile = fixture.file
        let consumer = DarwinBrewMDMPreauthorisationConsumer(
            testPath: capabilityFile.path,
            parentOwner: geteuid(),
            parentGroup: getegid(),
            parentMode: 0o700,
            fileOwner: geteuid(),
            fileGroup: getegid(),
            beforeCapabilityUnlink: {
                try FileManager.default.moveItem(at: capabilityFile, to: original)
                try replacementBytes.write(to: capabilityFile)
                guard chmod(capabilityFile.path, 0o600) == 0 else {
                    throw BrewMDMPreauthorisationCustodyError.unsafeRecord
                }
            }
        )
        try consumer.remove(material)
        #expect(!FileManager.default.fileExists(atPath: capabilityFile.path))
        #expect(try Data(contentsOf: original) == Data(
            DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(material).utf8
        ))
    }

    @Test(
        "rejects and preserves invalid capability bytes and metadata",
        arguments: [
            String(repeating: "a", count: 42),
            String(repeating: "a", count: 44),
            String(repeating: "*", count: 43),
        ]
    )
    func rejectsInvalidPreauthorisationContents(_ contents: String) throws {
        let fixture = try PreauthorisationFixture(contents)

        #expect(throws: BrewMDMPreauthorisationCustodyError.unsafeRecord) {
            _ = try fixture.consumer().consume()
        }
        #expect(try Data(contentsOf: fixture.file) == Data(contents.utf8))
    }

    @Test("rejects and preserves wrong owner group mode and link count")
    func rejectsUnsafePreauthorisationMetadata() throws {
        let material = Data(repeating: 0x31, count: DeviceAuthenticationV2Limits.credentialBytes)
        let encoded = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(material)
        let fixtures = [
            try PreauthorisationFixture(encoded),
            try PreauthorisationFixture(encoded),
            try PreauthorisationFixture(encoded, mode: 0o400),
            try PreauthorisationFixture(encoded, hardLinked: true),
        ]
        let consumers = [
            fixtures[0].mismatchedOwnerConsumer(),
            fixtures[1].mismatchedGroupConsumer(),
            fixtures[2].consumer(),
            fixtures[3].consumer(),
        ]

        for consumer in consumers {
            let path = consumer.testPath
            #expect(throws: BrewMDMPreauthorisationCustodyError.unsafeRecord) {
                _ = try consumer.consume()
            }
            #expect(throws: BrewMDMPreauthorisationCustodyError.unsafeRecord) {
                try consumer.remove(material)
            }
            #expect(try Data(contentsOf: URL(filePath: path)) == Data(encoded.utf8))
        }
    }

    @Test("rejects and preserves wrong parent owner group and mode")
    func rejectsUnsafePreauthorisationParentMetadata() throws {
        let encoded = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
            Data(repeating: 0x31, count: DeviceAuthenticationV2Limits.credentialBytes)
        )
        let fixtures = [
            try PreauthorisationFixture(encoded),
            try PreauthorisationFixture(encoded),
            try PreauthorisationFixture(encoded),
        ]
        let consumers = [
            fixtures[0].consumer(parentOwner: geteuid() == uid_t.max ? 0 : geteuid() + 1),
            fixtures[1].consumer(parentGroup: getegid() == gid_t.max ? 0 : getegid() + 1),
            fixtures[2].consumer(parentMode: 0o770),
        ]

        for consumer in consumers {
            #expect(throws: BrewMDMPreauthorisationCustodyError.unsafeRecord) {
                _ = try consumer.consume()
            }
            #expect(try Data(contentsOf: URL(filePath: consumer.testPath)) == Data(encoded.utf8))
        }
    }

    @Test("rejects and preserves symlink and non-regular leaf records")
    func rejectsUnsafePreauthorisationLeafTypes() throws {
        let symlink = try PreauthorisationFixture.symlink()
        #expect(throws: BrewMDMPreauthorisationCustodyError.unsafeRecord) {
            _ = try symlink.consumer().consume()
        }
        var linkStatus = stat()
        #expect(lstat(symlink.file.path, &linkStatus) == 0)
        #expect(linkStatus.st_mode & S_IFMT == S_IFLNK)

        let fifo = try PreauthorisationFixture.fifo()
        #expect(throws: BrewMDMPreauthorisationCustodyError.unsafeRecord) {
            _ = try fifo.consumer().consume()
        }
        var fifoStatus = stat()
        #expect(lstat(fifo.file.path, &fifoStatus) == 0)
        #expect(fifoStatus.st_mode & S_IFMT == S_IFIFO)
    }

    @Test("rejects an ancestor substitution without following it")
    func rejectsAncestorSubstitution() throws {
        let fixture = try PreauthorisationFixture.ancestorSymlink()

        #expect(throws: BrewMDMPreauthorisationCustodyError.unsafeRecord) {
            _ = try fixture.consumer().consume()
        }
        #expect(FileManager.default.fileExists(atPath: fixture.targetFile.path))
    }

    @Test("freezes the corrected custody paths and modes")
    func correctedCustodyContract() {
        #expect(
            DarwinBrewMDMPreauthorisationHandoff.stagingPath
                == "/private/var/db/brewmdm-bootstrap/pre-authorisation.v1"
        )
        #expect(
            DarwinBrewMDMPreauthorisationConsumer.daemonPath
                == "/private/var/db/brewmdm-preauthorisation/pre-authorisation.v1"
        )
        #expect(DarwinBrewMDMPreauthorisationCustodyContract.fileMode == 0o600)
        #expect(DarwinBrewMDMPreauthorisationCustodyContract.stagingParentMode == 0o700)
        #expect(DarwinBrewMDMPreauthorisationCustodyContract.daemonParentMode == 0o1770)
    }

    @Test("install creates separate custody and reuses it without replaying the handoff", arguments: [false, true])
    func installCustodyAndConsumeOnce(upgrade: Bool) throws {
        let fixture = try PreauthorisationHandoffFixture(targetExists: false, targetDirectoryExists: false)
        let home = fixture.container.appending(path: "brewmdm")
        let existingStore = home.appending(path: "policy-trust-state.v2")
        let existingStoreBytes = Data("synthetic existing store".utf8)
        if upgrade {
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
            try #require(chmod(home.path, 0o700) == 0)
            try existingStoreBytes.write(to: existingStore)
        }
        let handoff = fixture.handoff(targetParentMode: 0o1770)
        let service = LifecycleServiceSystemFixture(initialState: upgrade ? .exact : .absent)
        let lifecycle = BrewMDMInstallLifecycle(
            serviceSystem: service,
            ownershipSystem: LifecycleOwnershipSystemFixture(initiallyMigrated: upgrade),
            stateStore: LifecycleStateStoreFixture(state: upgrade ? .fixture(createdAccount: true) : nil)
        )
        try lifecycle.install { try handoff.install() }
        #expect(service.createCalls == (upgrade ? 0 : 1))
        var custody = stat()
        try #require(lstat(fixture.targetParent.path, &custody) == 0)
        #expect(custody.st_uid == geteuid())
        #expect(custody.st_gid == getegid())
        #expect(custody.st_mode & 0o7777 == 0o1770)
        #expect(!FileManager.default.fileExists(atPath: fixture.source.path))
        try lifecycle.install { try handoff.install() }
        var after = stat()
        try #require(lstat(fixture.targetParent.path, &after) == 0)
        #expect(after.st_ino == custody.st_ino)

        let consumer = fixture.consumer()
        let material = Data(repeating: 0x31, count: DeviceAuthenticationV2Limits.credentialBytes)
        #expect(try consumer.consume() == material)
        try consumer.remove(material)
        try lifecycle.install { try handoff.install() }
        #expect(try consumer.consume() == nil)
        if upgrade {
            var homeStatus = stat()
            try #require(lstat(home.path, &homeStatus) == 0)
            #expect(homeStatus.st_mode & 0o7777 == 0o700)
            #expect(homeStatus.st_uid == geteuid())
            #expect(try Data(contentsOf: existingStore) == existingStoreBytes)
        }
        let helperBinding = fixture.targetParent.appending(path: "preauthorised-prepare-binding.v1")
        let orphan = fixture.targetParent.appending(path: ".pre-authorisation.v1.tmp.\(UUID().uuidString)")
        try Data().write(to: helperBinding)
        try Data().write(to: orphan)
        try lifecycle.uninstall {
            #expect(try service.inspectBrewMDMServiceAccount() == .exact)
            try handoff.uninstall()
        }
        #expect(try service.inspectBrewMDMServiceAccount() == .absent)
        try handoff.uninstall()
        #expect(!FileManager.default.fileExists(atPath: fixture.targetParent.path))
        #expect(FileManager.default.fileExists(atPath: fixture.sourceParent.path))
        #expect(FileManager.default.fileExists(atPath: home.path) == upgrade)
    }

    @Test("install ignores staging outside the custody contract", arguments: ["world-parent", "world-file", "wrong-owner"])
    func installIgnoresUnsafeStage(mismatch: String) throws {
        let fixture = try PreauthorisationHandoffFixture(targetExists: false, targetDirectoryExists: false)
        if mismatch == "world-parent" { try #require(chmod(fixture.sourceParent.path, 0o777) == 0) }
        if mismatch == "world-file" { try #require(chmod(fixture.source.path, 0o606) == 0) }
        let handoff = fixture.handoff(
            targetParentMode: 0o1770,
            sourceOwner: mismatch == "wrong-owner" ? geteuid() + 1 : geteuid()
        )
        try handoff.install()
        #expect(FileManager.default.fileExists(atPath: fixture.targetParent.path))
        #expect(!FileManager.default.fileExists(atPath: fixture.target.path))
        #expect(FileManager.default.fileExists(atPath: fixture.source.path))
    }

    @Test("installer refuses a pre-existing world-writable custody directory without changing it")
    func installDoesNotRepairUntrustedCustody() throws {
        let fixture = try PreauthorisationHandoffFixture(targetExists: false)
        try #require(chmod(fixture.targetParent.path, 0o777) == 0)
        let handoff = fixture.handoff(targetParentMode: 0o1770)
        #expect(throws: BrewMDMPreauthorisationCustodyError.unsafeRecord) { try handoff.install() }
        var custody = stat()
        try #require(lstat(fixture.targetParent.path, &custody) == 0)
        #expect(custody.st_mode & 0o7777 == 0o777)
        #expect(!FileManager.default.fileExists(atPath: fixture.target.path))
    }

    @Test("handoff preserves staged capability when the durable target cannot be created")
    func handoffPreservesSourceOnTargetFailure() throws {
        let fixture = try PreauthorisationHandoffFixture(targetExists: true)

        #expect(throws: BrewMDMPreauthorisationCustodyError.unsafeRecord) {
            try fixture.handoff().transferIfPresent()
        }
        #expect(FileManager.default.fileExists(atPath: fixture.source.path))
    }

    @Test("a newer staged token replaces the one left in custody")
    func installReplacesRetainedToken() throws {
        let fixture = try PreauthorisationHandoffFixture(targetExists: false, targetDirectoryExists: false)
        let handoff = fixture.handoff(targetParentMode: 0o1770)
        try handoff.install()
        let newer = try fixture.stage(0x32)

        try handoff.install()

        #expect(try fixture.consumer().consume() == newer)
        #expect(!FileManager.default.fileExists(atPath: fixture.source.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.targetParent.path) == ["pre-authorisation.v1"])
    }

    @Test("a token whose claim is held stays in custody and the newer one stays staged")
    func installKeepsTokenWithHeldClaim() throws {
        let fixture = try PreauthorisationHandoffFixture(targetExists: false, targetDirectoryExists: false)
        let handoff = fixture.handoff(targetParentMode: 0o1770)
        #expect(try handoff.install() == .stored)
        #expect(try handoff.install() == .nothingStaged)
        let newer = try fixture.stage(0x32)
        let claim = open(fixture.target.path, O_RDONLY)
        try #require(claim >= 0)
        #expect(flock(claim, LOCK_EX | LOCK_NB) == 0)

        #expect(try handoff.install() == .claimHeld)

        #expect(FileManager.default.fileExists(atPath: fixture.source.path))
        _ = close(claim)
        #expect(try fixture.consumer().consume()
            == Data(repeating: 0x31, count: DeviceAuthenticationV2Limits.credentialBytes))
        #expect(try handoff.install() == .replaced)
        #expect(try fixture.consumer().consume() == newer)

        // A file that the installer did not put there is refused, not replaced.
        _ = try fixture.stage(0x33)
        try #require(chmod(fixture.target.path, 0o644) == 0)
        #expect(try handoff.install() == .refused)
        #expect(FileManager.default.fileExists(atPath: fixture.source.path))
    }

    // Each step below runs exactly between opening the token's file and locking it.
    @Test("a token replaced before its lock is taken is not held")
    func replacedBeforeLockIsNotHeld() throws {
        let fixture = try PreauthorisationHandoffFixture(targetExists: false, targetDirectoryExists: false)
        let handoff = fixture.handoff(targetParentMode: 0o1770)
        try handoff.install()
        let newer = try fixture.stage(0x32)
        let consumer = fixture.consumer(beforeTokenLock: { try handoff.install() })

        #expect(throws: BrewMDMPreauthorisationCustodyError.unsafeRecord) {
            _ = try consumer.hold(Data(repeating: 0x31, count: DeviceAuthenticationV2Limits.credentialBytes))
        }
        #expect(try fixture.consumer().consume() == newer)
    }

    @Test("a token replaced before its lock is taken reads as the newer one")
    func replacedBeforeLockReadsAsNewer() throws {
        let fixture = try PreauthorisationHandoffFixture(targetExists: false, targetDirectoryExists: false)
        let handoff = fixture.handoff(targetParentMode: 0o1770)
        try handoff.install()
        let newer = try fixture.stage(0x32)

        #expect(try fixture.consumer(beforeTokenLock: { try handoff.install() }).consume() == newer)
    }

    @Test("a token staged again before its lock is taken is still removed")
    func replacedBeforeLockIsRemoved() throws {
        let fixture = try PreauthorisationHandoffFixture(targetExists: false, targetDirectoryExists: false)
        let handoff = fixture.handoff(targetParentMode: 0o1770)
        try handoff.install()
        let same = try fixture.stage(0x31)

        #expect(throws: Never.self) {
            try fixture.consumer(beforeTokenLock: { try handoff.install() }).remove(same)
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.target.path))
    }

    @Test("a token the daemon removes before the installer's lock is not reported as replaced")
    func removedBeforeInstallerLockIsNotReplaced() throws {
        let fixture = try PreauthorisationHandoffFixture(targetExists: false, targetDirectoryExists: false)
        try fixture.handoff(targetParentMode: 0o1770).install()
        let newer = try fixture.stage(0x32)
        let consumer = fixture.consumer()
        let handoff = fixture.handoff(targetParentMode: 0o1770, beforeTokenLock: {
            try consumer.remove(Data(repeating: 0x31, count: DeviceAuthenticationV2Limits.credentialBytes))
        })

        #expect(try handoff.install() == .stored)
        #expect(try consumer.consume() == newer)
    }

    @Test("a token that is replaced on every try is reported as busy after a fixed number of tries")
    func alwaysReplacedTokenIsBusy() throws {
        let fixture = try PreauthorisationHandoffFixture(targetExists: false, targetDirectoryExists: false)
        try fixture.handoff(targetParentMode: 0o1770).install()
        let same = try fixture.stage(0x31)
        let tries = Mutex(0)
        let replace: @Sendable () throws -> Void = { [target = fixture.target] in
            tries.withLock { $0 += 1 }
            try replaceWithCopy(target)
        }
        let attempts = DarwinBrewMDMPreauthorisationCustodyContract.tokenLockAttempts

        #expect(throws: BrewMDMPreauthorisationCustodyError.busy) {
            _ = try fixture.consumer(beforeTokenLock: replace).hold(same)
        }
        #expect(tries.withLock { $0 } == attempts)
        #expect(try fixture.handoff(targetParentMode: 0o1770, beforeTokenLock: replace).install() == .busy)
        #expect(tries.withLock { $0 } == 2 * attempts)
        #expect(FileManager.default.fileExists(atPath: fixture.source.path))
        #expect(try fixture.consumer().consume() == same)
    }

    @Test("handoff removes malformed staged one-shot material")
    func handoffRemovesMalformedSource() throws {
        let fixture = try PreauthorisationHandoffFixture(
            targetExists: false,
            sourceContents: String(repeating: "!", count: 43)
        )

        #expect(throws: BrewMDMPreauthorisationCustodyError.unsafeRecord) {
            try fixture.handoff().transferIfPresent()
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.source.path))
        #expect(!FileManager.default.fileExists(atPath: fixture.target.path))
    }

    @Test("capability reads tolerate partial descriptor delivery")
    func capabilityReadAccumulatesPartialReads() throws {
        var descriptors = [Int32](repeating: -1, count: 2)
        #expect(pipe(&descriptors) == 0)
        let reader = descriptors[0]
        let writer = descriptors[1]
        defer { _ = close(reader) }
        let expected = [UInt8](repeating: 0x31, count: 43)
        #expect(Darwin.write(writer, expected, 10) == 10)
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(10)) {
            expected.withUnsafeBytes { bytes in
                _ = Darwin.write(writer, bytes.baseAddress!.advanced(by: 10), 33)
            }
            _ = close(writer)
        }

        #expect(try readExactly43(from: reader) == expected)
    }
}

/// Reads one document through the real reader, holding its file until the read ends.
@discardableResult
private func readConfiguration(_ contents: String) throws -> BrewMDMEnrollmentConfiguration {
    let fixture = try ConfigurationFixture(contents)
    return try withExtendedLifetime(fixture) { try fixture.reader().read() }
}

private struct UnusedSigningKey: DeviceIdentitySigningKey {
    // Omits all custody and signing: the composition test sends and signs nothing.
    let backing = DeviceIdentityKeyBacking.systemKeychainRootHelper
    func publicKeyX963() async throws -> Data { throw DeviceIdentityError.invalidCredential }
    func sign(_: Data, purpose _: DeviceIdentitySigningPurpose) async throws -> Data {
        throw DeviceIdentityError.invalidCredential
    }
}

private final class ConfigurationFixture {
    let directory: URL
    let file: URL

    convenience init(_ contents: String) throws {
        try self.init(Data(contents.utf8))
    }

    init(_ contents: Data) throws {
        directory = URL(filePath: "/private/tmp", directoryHint: .isDirectory).appending(
            path: "brewmdm-enrollment-config-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        file = directory.appending(path: "enrollment.v1.json")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try contents.write(to: file)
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

private final class PreauthorisationFixture {
    let directory: URL
    let file: URL
    let targetFile: URL
    private let retainedDirectories: [URL]

    init(_ contents: String, mode: mode_t = 0o600, hardLinked: Bool = false) throws {
        directory = Self.temporaryDirectory()
        file = directory.appending(path: "pre-authorisation.v1")
        targetFile = file
        retainedDirectories = [directory]
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try Data(contents.utf8).write(to: file)
        guard chown(directory.path, geteuid(), getegid()) == 0,
              chown(file.path, geteuid(), getegid()) == 0,
              chmod(directory.path, 0o700) == 0,
              chmod(file.path, mode) == 0
        else { throw BrewMDMPreauthorisationCustodyError.unsafeRecord }
        if hardLinked {
            let other = directory.appending(path: "other")
            guard link(file.path, other.path) == 0 else {
                throw BrewMDMPreauthorisationCustodyError.unsafeRecord
            }
        }
    }

    private init(directory: URL, file: URL, targetFile: URL, retainedDirectories: [URL]) {
        self.directory = directory
        self.file = file
        self.targetFile = targetFile
        self.retainedDirectories = retainedDirectories
    }

    deinit {
        for directory in retainedDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    func consumer(
        parentOwner: uid_t = geteuid(),
        parentGroup: gid_t = getegid(),
        parentMode: mode_t = 0o700
    ) -> DarwinBrewMDMPreauthorisationConsumer {
        DarwinBrewMDMPreauthorisationConsumer(
            testPath: file.path,
            parentOwner: parentOwner,
            parentGroup: parentGroup,
            parentMode: parentMode,
            fileOwner: geteuid(),
            fileGroup: getegid()
        )
    }

    func mismatchedOwnerConsumer() -> DarwinBrewMDMPreauthorisationConsumer {
        DarwinBrewMDMPreauthorisationConsumer(
            testPath: file.path,
            parentOwner: geteuid(),
            parentGroup: getegid(),
            parentMode: 0o700,
            fileOwner: geteuid() == uid_t.max ? 0 : geteuid() + 1,
            fileGroup: getegid()
        )
    }

    func mismatchedGroupConsumer() -> DarwinBrewMDMPreauthorisationConsumer {
        DarwinBrewMDMPreauthorisationConsumer(
            testPath: file.path,
            parentOwner: geteuid(),
            parentGroup: getegid(),
            parentMode: 0o700,
            fileOwner: geteuid(),
            fileGroup: getegid() == gid_t.max ? 0 : getegid() + 1
        )
    }

    static func symlink() throws -> PreauthorisationFixture {
        let directory = temporaryDirectory()
        let target = directory.appending(path: "target")
        let file = directory.appending(path: "pre-authorisation.v1")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try Data(repeating: 0x31, count: 43).write(to: target)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
        guard chown(directory.path, geteuid(), getegid()) == 0,
              chmod(directory.path, 0o700) == 0 else {
            throw BrewMDMPreauthorisationCustodyError.unsafeRecord
        }
        return Self(directory: directory, file: file, targetFile: target, retainedDirectories: [directory])
    }

    static func fifo() throws -> PreauthorisationFixture {
        let directory = temporaryDirectory()
        let file = directory.appending(path: "pre-authorisation.v1")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        guard chown(directory.path, geteuid(), getegid()) == 0,
              chmod(directory.path, 0o700) == 0,
              mkfifo(file.path, 0o600) == 0,
              chown(file.path, geteuid(), getegid()) == 0
        else {
            throw BrewMDMPreauthorisationCustodyError.unsafeRecord
        }
        return Self(directory: directory, file: file, targetFile: file, retainedDirectories: [directory])
    }

    static func ancestorSymlink() throws -> PreauthorisationFixture {
        let container = temporaryDirectory()
        let target = temporaryDirectory()
        let file = container.appending(path: "substituted/pre-authorisation.v1")
        let targetFile = target.appending(path: "pre-authorisation.v1")
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try Data(repeating: 0x31, count: 43).write(to: targetFile)
        try FileManager.default.createSymbolicLink(
            at: container.appending(path: "substituted"),
            withDestinationURL: target
        )
        guard chown(container.path, geteuid(), getegid()) == 0,
              chown(target.path, geteuid(), getegid()) == 0,
              chown(targetFile.path, geteuid(), getegid()) == 0,
              chmod(container.path, 0o700) == 0,
              chmod(target.path, 0o700) == 0,
              chmod(targetFile.path, 0o600) == 0
        else { throw BrewMDMPreauthorisationCustodyError.unsafeRecord }
        return Self(
            directory: container,
            file: file,
            targetFile: targetFile,
            retainedDirectories: [container, target]
        )
    }

    private static func temporaryDirectory() -> URL {
        URL(filePath: "/private/tmp", directoryHint: .isDirectory).appending(
            path: "brewmdm-preauthorisation-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
    }
}

/// Puts another file with the same bytes and metadata in place of `file`, as an installer does.
func replaceWithCopy(_ file: URL) throws {
    let copy = file.deletingLastPathComponent().appending(path: "replacement")
    try Data(contentsOf: file).write(to: copy)
    guard chown(copy.path, geteuid(), getegid()) == 0, chmod(copy.path, 0o600) == 0,
          rename(copy.path, file.path) == 0
    else { throw BrewMDMPreauthorisationCustodyError.unsafeRecord }
}

private final class PreauthorisationHandoffFixture {
    let container: URL
    let sourceParent: URL
    let targetParent: URL
    let source: URL
    let target: URL

    init(targetExists: Bool, sourceContents: String? = nil, targetDirectoryExists: Bool = true) throws {
        container = URL(filePath: "/private/tmp", directoryHint: .isDirectory).appending(
            path: "brewmdm-preauthorisation-handoff-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        sourceParent = container.appending(path: "source", directoryHint: .isDirectory)
        targetParent = container.appending(path: "target", directoryHint: .isDirectory)
        source = sourceParent.appending(path: "pre-authorisation.v1")
        target = targetParent.appending(path: "pre-authorisation.v1")
        try FileManager.default.createDirectory(at: sourceParent, withIntermediateDirectories: true)
        guard chmod(container.path, 0o700) == 0 else {
            throw BrewMDMPreauthorisationCustodyError.unsafeRecord
        }
        if targetDirectoryExists {
            try FileManager.default.createDirectory(at: targetParent, withIntermediateDirectories: false)
            guard chown(targetParent.path, geteuid(), getegid()) == 0,
                  chmod(targetParent.path, 0o700) == 0 else {
                throw BrewMDMPreauthorisationCustodyError.unsafeRecord
            }
        }
        let encoded = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
            Data(repeating: 0x31, count: DeviceAuthenticationV2Limits.credentialBytes)
        )
        try Data((sourceContents ?? encoded).utf8).write(to: source)
        if targetExists {
            try Data("occupied".utf8).write(to: target)
        }
        guard chown(sourceParent.path, geteuid(), getegid()) == 0,
              chown(source.path, geteuid(), getegid()) == 0,
              chmod(sourceParent.path, 0o700) == 0,
              chmod(source.path, 0o600) == 0
        else { throw BrewMDMPreauthorisationCustodyError.unsafeRecord }
    }

    deinit { try? FileManager.default.removeItem(at: container) }

    /// Stages another token the way a deployment tool does, and returns its bytes.
    func stage(_ byte: UInt8) throws -> Data {
        let material = Data(repeating: byte, count: DeviceAuthenticationV2Limits.credentialBytes)
        try Data(DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(material).utf8).write(to: source)
        guard chown(source.path, geteuid(), getegid()) == 0, chmod(source.path, 0o600) == 0
        else { throw BrewMDMPreauthorisationCustodyError.unsafeRecord }
        return material
    }

    func handoff(
        targetParentMode: mode_t = 0o700, sourceOwner: uid_t = geteuid(),
        beforeTokenLock: @escaping @Sendable () throws -> Void = {}
    ) -> DarwinBrewMDMPreauthorisationHandoff {
        DarwinBrewMDMPreauthorisationHandoff(
            testSourcePath: source.path,
            testTargetPath: target.path,
            sourceParentOwner: geteuid(),
            sourceParentGroup: getegid(),
            sourceParentMode: 0o700,
            sourceOwner: sourceOwner,
            sourceGroup: getegid(),
            targetParentOwner: geteuid(),
            targetParentGroup: getegid(),
            targetParentMode: targetParentMode,
            targetOwner: geteuid(),
            targetGroup: getegid(),
            beforeTokenLock: beforeTokenLock
        )
    }

    func consumer(
        beforeTokenLock: @escaping @Sendable () throws -> Void = {}
    ) -> DarwinBrewMDMPreauthorisationConsumer {
        DarwinBrewMDMPreauthorisationConsumer(
            testPath: target.path, parentOwner: geteuid(), parentGroup: getegid(), parentMode: 0o1770,
            fileOwner: geteuid(), fileGroup: getegid(), beforeTokenLock: { _ in try beforeTokenLock() }
        )
    }
}
