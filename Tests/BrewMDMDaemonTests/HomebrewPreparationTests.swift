import BrewMDMHomebrewOwnership
import Darwin
import Foundation
import Testing
@testable import BrewMDMDaemon

@Suite("Opt-in Homebrew preparation")
struct HomebrewPreparationTests {
    @Test func preparesAccountAndPublishesProtectedPreferenceWithoutAnAgentInstall() throws {
        let fixture = try HomebrewPreparationFixture()
        defer { fixture.remove() }

        try fixture.preparation.prepareAccount()
        try fixture.preparation.prepareAccount()

        #expect(try fixture.service.inspectBrewMDMServiceAccount() == .exact)
        #expect(fixture.service.createCalls == 1)
        let preference = try PropertyListSerialization.propertyList(
            from: Data(contentsOf: fixture.preference), format: nil
        ) as? [String: String]
        #expect(preference == ["HOMEBREW_PKG_USER": "brewmdm"])
        var metadata = stat()
        #expect(lstat(fixture.preference.path, &metadata) == 0)
        #expect(metadata.st_mode & 0o7777 == 0o600)
        #expect(metadata.st_uid == geteuid())
        #expect(metadata.st_gid == getegid())
        #expect(!FileManager.default.fileExists(atPath: fixture.prefix.path))
        #expect(throws: BrewMDMInstallStateError.absent) { try fixture.state.read() }
    }

    @Test func ordinaryInstallCanBeResubmittedAfterThePreparedPrefixArrives() throws {
        let fixture = try HomebrewPreparationFixture()
        defer { fixture.remove() }
        let incomplete = BrewMDMInstallLifecycle(
            serviceSystem: fixture.service,
            ownershipSystem: LifecycleOwnershipSystemFixture(includesBrewExecutable: false),
            stateStore: fixture.state
        )
        #expect(throws: HomebrewOwnershipMigrationError.preflightFailed) { try incomplete.install() }
        #expect(fixture.service.createCalls == 0)

        try fixture.preparation.prepareAccount()
        // Simulate the separately delivered vendor package reporting a complete
        // prefix already owned by the service user and group.
        let ownership = LifecycleOwnershipSystemFixture()
        try BrewMDMInstallLifecycle(
            serviceSystem: fixture.service,
            ownershipSystem: ownership,
            stateStore: fixture.state
        ).install()
        #expect(ownership.applyCalls == 0)
        #expect(fixture.service.createCalls == 1)
        #expect(try fixture.state.read().createdAccount == false)
    }

    @Test(arguments: [false, true])
    func refusesExistingOrDanglingLinkedPrefixWithoutPreparingAccount(linked: Bool) throws {
        let fixture = try HomebrewPreparationFixture()
        defer { fixture.remove() }
        if linked {
            try FileManager.default.createSymbolicLink(at: fixture.prefix, withDestinationURL: fixture.preference)
        } else {
            try FileManager.default.createDirectory(at: fixture.prefix, withIntermediateDirectories: false)
        }
        var before = stat()
        #expect(lstat(fixture.prefix.path, &before) == 0)
        #expect(throws: BrewMDMHomebrewPreparationError.prefixNotAbsent) {
            try fixture.preparation.prepareAccount()
        }
        var after = stat()
        #expect(lstat(fixture.prefix.path, &after) == 0)
        #expect(before.st_ino == after.st_ino && before.st_uid == after.st_uid && before.st_mode == after.st_mode)
        #expect(fixture.service.createCalls == 0)
        #expect(!FileManager.default.fileExists(atPath: fixture.preference.path))
    }

    @Test func refusesForeignPreferenceAndCanRetryOnceCleared() throws {
        let fixture = try HomebrewPreparationFixture()
        defer { fixture.remove() }
        let foreign = Data("foreign preferences".utf8)
        try foreign.write(to: fixture.preference)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fixture.preference.path)

        #expect(throws: BrewMDMHomebrewPreparationError.unsafePreference) {
            try fixture.preparation.prepareAccount()
        }
        #expect(try Data(contentsOf: fixture.preference) == foreign)
        #expect(fixture.service.createCalls == 0)

        try FileManager.default.removeItem(at: fixture.preference)
        try fixture.preparation.prepareAccount()
        #expect(try fixture.service.inspectBrewMDMServiceAccount() == .exact)
    }

    @Test func refusesPreferenceSymlinkEvenWhenTargetIsMissing() throws {
        let fixture = try HomebrewPreparationFixture()
        defer { fixture.remove() }
        try FileManager.default.createSymbolicLink(at: fixture.preference, withDestinationURL: fixture.prefix)
        #expect(throws: BrewMDMHomebrewPreparationError.unsafePreference) {
            try fixture.preparation.prepareAccount()
        }
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: fixture.preference.path) == fixture.prefix.path)
        #expect(fixture.service.createCalls == 0)
    }
}

private struct HomebrewPreparationFixture {
    let directory: URL
    let state: DarwinBrewMDMInstallStateStore
    let service = LifecycleServiceSystemFixture(initialState: .absent)

    var preference: URL { directory.appendingPathComponent(".homebrew_pkg_user.plist") }
    var prefix: URL { directory.appendingPathComponent("homebrew") }

    var preparation: BrewMDMHomebrewPreparation {
        let path = directory.path
        return BrewMDMHomebrewPreparation(
            serviceSystem: service,
            stateStore: state,
            requireAbsentPrefix: { try BrewMDMHomebrewPreparation.checkPrefix(parentDirectory: path, owner: geteuid()) },
            preference: .init(directory: path, owner: geteuid(), group: getegid())
        )
    }

    init() throws {
        // Use the same symlink-free scratch parent as the install-state tests.
        directory = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appending(path: "brewmdm-preparation-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        // Darwin inherits the parent's group; the state store requires the fixture's effective group.
        guard chown(directory.path, geteuid(), getegid()) == 0, chmod(directory.path, S_IRWXU) == 0 else {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
        state = DarwinBrewMDMInstallStateStore(testDirectory: directory.path)
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }
}
