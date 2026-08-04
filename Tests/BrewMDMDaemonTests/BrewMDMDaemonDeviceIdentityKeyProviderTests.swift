import BrewMDMDeviceIdentity
import Darwin
import Foundation
import Testing

@testable import BrewMDMDaemon

@Suite("daemon device-identity key custody")
struct BrewMDMDaemonDeviceIdentityKeyProviderTests {
    @Test("creates one service-owned opaque key record and reloads it")
    func createsAndReloadsKey() throws {
        let fixture = try DaemonKeyProviderFixture()
        let provider = fixture.provider()

        let first = try provider.loadOrCreateSigningKey()
        let second = try provider.loadOrCreateSigningKey()

        #expect(try first.publicKeyX963() == second.publicKeyX963())
        #expect(fixture.factory.createdCount == 1)
        #expect(try Data(contentsOf: fixture.keyURL) == fixture.factory.createdRepresentation)
        var status = stat()
        #expect(lstat(fixture.keyURL.path, &status) == 0)
        #expect(status.st_uid == geteuid())
        #expect(status.st_gid == getegid())
        #expect(status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO) == S_IRUSR | S_IWUSR)
    }

    @Test("rejects a symlink instead of following it as key authority")
    func rejectsSymlink() throws {
        let fixture = try DaemonKeyProviderFixture()
        let target = fixture.directory.appending(path: "attacker-controlled")
        let original = Data("must-remain-unchanged".utf8)
        try original.write(to: target)
        try FileManager.default.createSymbolicLink(
            at: fixture.keyURL,
            withDestinationURL: target
        )

        #expect(throws: DeviceIdentityError.keyCreationFailed) {
            try fixture.provider().loadOrCreateSigningKey()
        }
        #expect(try Data(contentsOf: target) == original)
        #expect(fixture.factory.createdCount == 0)
    }

    @Test("rejects key records whose service ownership mode is widened")
    func rejectsWidenedMode() throws {
        let fixture = try DaemonKeyProviderFixture()
        _ = try fixture.provider().loadOrCreateSigningKey()
        #expect(chmod(fixture.keyURL.path, S_IRUSR | S_IWUSR | S_IRGRP) == 0)

        #expect(throws: DeviceIdentityError.keyCreationFailed) {
            try fixture.provider().loadOrCreateSigningKey()
        }
        #expect(fixture.factory.createdCount == 1)
    }
}

private struct DaemonKeyFixture: BrewMDMDaemonPersistableSigningKey {
    let opaqueRepresentation: Data
    let backing = DeviceIdentityKeyBacking.secureEnclave

    func publicKeyX963() throws -> Data {
        Data([0x04]) + Data(repeating: opaqueRepresentation.first ?? 0, count: 64)
    }

    func sign(_: Data) throws -> Data { Data(repeating: 0, count: 64) }
}

private final class DaemonKeyFactoryFixture: @unchecked Sendable {
    let createdRepresentation = Data("opaque-secure-enclave-reference".utf8)
    private(set) var createdCount = 0

    func loadOrCreate(_ representation: Data?) throws
        -> any BrewMDMDaemonPersistableSigningKey
    {
        if let representation {
            return DaemonKeyFixture(opaqueRepresentation: representation)
        }
        createdCount += 1
        return DaemonKeyFixture(opaqueRepresentation: createdRepresentation)
    }
}

private final class DaemonKeyProviderFixture {
    let directory: URL
    let keyURL: URL
    let factory = DaemonKeyFactoryFixture()

    init() throws {
        directory = URL(filePath: "/private/tmp", directoryHint: .isDirectory).appending(
            path: "brewmdm-daemon-key-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        keyURL = directory.appending(path: "device-identity-key.v1")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        guard chown(directory.path, geteuid(), getegid()) == 0,
              chmod(directory.path, S_IRWXU) == 0
        else {
            throw CocoaError(.fileWriteNoPermission)
        }
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    func provider() -> DarwinBrewMDMDaemonDeviceIdentityKeyProvider {
        DarwinBrewMDMDaemonDeviceIdentityKeyProvider(
            testDirectory: directory.path,
            expectedOwnerID: geteuid(),
            expectedGroupID: getegid(),
            keyLoader: factory.loadOrCreate
        )
    }
}
