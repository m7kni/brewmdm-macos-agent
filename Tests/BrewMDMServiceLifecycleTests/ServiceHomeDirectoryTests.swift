import Darwin
import Foundation
import Testing
@testable import BrewMDMServiceLifecycle

@Suite("BrewMDM service home directory")
struct ServiceHomeDirectoryTests {
    @Test("an exact descriptor-relative service home is accepted")
    func exactHomeIsAccepted() throws {
        let fixture = try ServiceHomeDirectoryFixture()
        try fixture.createHome(mode: S_IRWXU)

        #expect(fixture.isExact(expectedUserID: geteuid(), expectedGroupID: getegid()))
    }

    @Test("a missing service home is rejected")
    func missingHomeIsRejected() throws {
        let fixture = try ServiceHomeDirectoryFixture()

        #expect(!fixture.isExact(expectedUserID: geteuid(), expectedGroupID: getegid()))
    }

    @Test("a symlink service home is rejected without following it")
    func symlinkHomeIsRejected() throws {
        let fixture = try ServiceHomeDirectoryFixture()
        let target = fixture.parentURL.appending(path: "target")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: fixture.homeURL, withDestinationURL: target)

        #expect(!fixture.isExact(expectedUserID: geteuid(), expectedGroupID: getegid()))
    }

    @Test("a service home with a different expected owner is rejected")
    func wrongOwnerIsRejected() throws {
        let fixture = try ServiceHomeDirectoryFixture()
        try fixture.createHome(mode: S_IRWXU)
        let wrongUser = geteuid() == uid_t.max ? 0 : geteuid() + 1

        #expect(!fixture.isExact(expectedUserID: wrongUser, expectedGroupID: getegid()))
    }

    @Test("a service home with a non-private mode is rejected")
    func wrongModeIsRejected() throws {
        let fixture = try ServiceHomeDirectoryFixture()
        try fixture.createHome(mode: S_IRWXU | S_IRGRP)

        #expect(!fixture.isExact(expectedUserID: geteuid(), expectedGroupID: getegid()))
    }
}

private final class ServiceHomeDirectoryFixture {
    let parentURL: URL
    let homeURL: URL

    init() throws {
        parentURL = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appending(path: "brewmdm-service-home-\(UUID().uuidString)", directoryHint: .isDirectory)
        homeURL = parentURL.appending(path: "brewmdm", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: parentURL, withIntermediateDirectories: false)
    }

    deinit { try? FileManager.default.removeItem(at: parentURL) }

    func createHome(mode: mode_t) throws {
        guard mkdir(homeURL.path, mode) == 0,
              lchown(homeURL.path, geteuid(), getegid()) == 0
        else { throw POSIXError(.EIO) }
    }

    func isExact(expectedUserID: uid_t, expectedGroupID: gid_t) -> Bool {
        let parent = open(parentURL.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard parent >= 0 else { return false }
        defer { _ = close(parent) }
        return BrewMDMServiceHomeDirectory.isExact(
            parentDescriptor: parent,
            expectedUserID: expectedUserID,
            expectedGroupID: expectedGroupID
        )
    }
}
