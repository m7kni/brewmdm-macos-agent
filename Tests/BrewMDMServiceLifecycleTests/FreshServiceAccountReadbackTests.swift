import Darwin
import Foundation
import OpenDirectory
import Testing
@testable import BrewMDMServiceLifecycle

@Suite("Fresh service account readback")
struct FreshServiceAccountReadbackTests {
    @Test("the lifecycle executable returns a complete read-only POSIX snapshot from a fresh process")
    func lifecycleExecutableReturnsFreshSnapshot() throws {
        let output = Pipe()
        let child = try readbackChild()
        child.standardOutput = output
        let finished = DispatchSemaphore(value: 0)
        child.terminationHandler = { _ in finished.signal() }

        try child.run()
        try #require(finished.wait(timeout: .now() + 10) == .success, "fresh service account readback child did not exit")
        try #require(
            child.terminationReason == .exit && child.terminationStatus == 0,
            "lifecycle executable did not return a fresh POSIX snapshot"
        )
        let data = try output.fileHandleForReading.readToEnd() ?? Data()
        let reply = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        // Do not depend on whether the host has the service identity. Both
        // lookups must have an explicit result, including explicit absence.
        #expect(Set(reply.keys) == ["user", "group"])
    }

    @Test("the readback child ends its own lifetime when its reply cannot be written")
    func childDeadlineCoversBlockedReply() throws {
        let output = Pipe()
        let writer = output.fileHandleForWriting
        let reader = output.fileHandleForReading
        defer {
            try? reader.close()
            try? writer.close()
        }
        // Hold the read end open without consuming anything. The child only
        // inherits its writer, so cleanup unblocks it even if the timer is broken.
        try #require(fcntl(reader.fileDescriptor, F_SETFD, FD_CLOEXEC) == 0)
        try fillPipe(writer.fileDescriptor)
        let child = try readbackChild()
        child.standardOutput = writer
        let finished = DispatchSemaphore(value: 0)
        child.terminationHandler = { _ in finished.signal() }

        try child.run()
        try writer.close()
        try #require(finished.wait(timeout: .now() + 10) == .success, "readback child stayed blocked on stdout")
        #expect(child.terminationReason == .uncaughtSignal)
        #expect(child.terminationStatus == SIGALRM)
    }

    private func fillPipe(_ descriptor: Int32) throws {
        let flags = fcntl(descriptor, F_GETFL)
        try #require(flags >= 0 && fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0)
        var byte: UInt8 = 0
        for _ in 0..<1_048_576 {
            if Darwin.write(descriptor, &byte, 1) == -1 {
                let code = errno
                if code == EINTR { continue }
                try #require(code == EAGAIN)
                try #require(fcntl(descriptor, F_SETFL, flags) == 0)
                return
            }
        }
        Issue.record("could not fill the readback pipe")
        throw POSIXError(.EIO)
    }

    private func readbackChild() throws -> Process {
        let child = Process()
        child.executableURL = try #require(lifecycleExecutable())
        child.arguments = []
        child.environment = ["BREWMDM_INTERNAL_SERVICE_ACCOUNT_READBACK": "1"]
        child.standardInput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        return child
    }

    private func lifecycleExecutable() -> URL? {
        var directory = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        // SwiftPM puts the executable beside the test bundle, which on macOS
        // may contain the runner under Contents/MacOS.
        for _ in 0..<4 {
            let executable = directory.appendingPathComponent("brewmdm-install-lifecycle")
            if FileManager.default.isExecutableFile(atPath: executable.path) { return executable }
            directory.deleteLastPathComponent()
        }
        return nil
    }

    @Test("the parent launcher decodes the lifecycle executable's read-only reply")
    func parentLauncherDecodesFreshSnapshot() throws {
        let executable = try #require(lifecycleExecutable())
        try BrewMDMServiceRecordDeletionReadback.waitForAbsence(
            maximumAttempts: 3,
            pause: {},
            isAbsentBefore: { deadline in
                _ = try BrewMDMServiceAccountPOSIXReadback.read(executable: executable, before: deadline)
                return true
            }
        )
    }

    @Test("removal converges from an exact pair and from its surviving group", arguments: [true, false])
    func removalConvergesAfterFreshReadback(startWithUser: Bool) throws {
        let fixture = RemovalReadbackFixture(startWithUser: startWithUser)

        try fixture.remove()

        #expect(fixture.deletions == (startWithUser ? ["home", "user", "group"] : ["group"]))
        #expect(!fixture.userPresent && !fixture.groupPresent && !fixture.homePresent)
    }

    @Test("disagreement or an incomplete fresh reply never authorises the next step", arguments: ReadbackFault.allCases)
    func removalFailsClosedOnFreshReadback(fault: ReadbackFault) {
        let fixture = RemovalReadbackFixture(startWithUser: fault != .incompleteAfterGroup, fault: fault)

        #expect(throws: BrewMDMServiceAccountLifecycleError.readbackFailed) {
            try fixture.remove()
        }
        if fault == .incompleteAfterGroup {
            #expect(fixture.deletions == ["group"])
        } else {
            #expect(fixture.deletions == ["home", "user"])
            #expect(fixture.groupPresent)
        }
    }
}

extension FreshServiceAccountReadbackTests {
    enum ReadbackFault: CaseIterable, Sendable {
        case replacedGroup
        case directoryStillReportsUser
        case incompleteAfterUser
        case incompleteAfterGroup
    }
}

/// Supplies OS observations and record mutations while leaving classification,
/// decoding and the bounded removal sequence to the product.
private final class RemovalReadbackFixture {
    private let userID: uid_t = 502
    private let groupID: gid_t = 702
    private let fault: FreshServiceAccountReadbackTests.ReadbackFault?
    private(set) var userPresent: Bool
    private(set) var groupPresent = true
    private(set) var homePresent: Bool
    private(set) var deletions: [String] = []
    private var directoryLag: Bool

    init(startWithUser: Bool, fault: FreshServiceAccountReadbackTests.ReadbackFault? = nil) {
        userPresent = startWithUser
        homePresent = startWithUser
        directoryLag = startWithUser
        self.fault = fault
    }

    func remove() throws {
        let readback = DarwinBrewMDMServiceAccountSystem.RemovalReadback(
            directoryRecordIsAbsent: { self.directoryRecordIsAbsent($0) },
            groupRecordIsExact: { self.groupPresent && $0 == self.observedGroupID },
            userRecordIsExact: { self.userPresent && $0 == self.userID && $1 == self.groupID },
            homeDirectoryIsAbsent: { !self.homePresent },
            hasExactHomeDirectory: { self.homePresent && $0 == self.userID && $1 == self.groupID }
        )
        try BrewMDMServiceAccountRemoval.perform(
            inspectState: { try readback.state(snapshot: self.snapshot()) },
            removeHomeDirectory: { user, group in
                try #require(self.homePresent && user == self.userID && group == self.groupID)
                self.homePresent = false
                self.deletions.append("home")
            },
            removeUserRecord: { user, group in
                try #require(!self.homePresent && self.userPresent && user == self.userID && group == self.groupID)
                self.userPresent = false
                self.deletions.append("user")
            },
            removeGroupRecord: { group in
                try #require(!self.userPresent && self.groupPresent && group == self.groupID)
                self.groupPresent = false
                self.deletions.append("group")
            },
            readback: readback.afterDeletion { _ in try self.snapshot() },
            maximumAttempts: 3,
            pause: {}
        )
    }

    private var observedGroupID: gid_t {
        fault == .replacedGroup && !userPresent ? groupID + 1 : groupID
    }

    private func directoryRecordIsAbsent(_ type: String) -> Bool {
        if type == kODRecordTypeGroups { return !groupPresent }
        guard type == kODRecordTypeUsers, !userPresent, fault != .directoryStillReportsUser else { return false }
        // The fresh POSIX read has settled, but the independent directory
        // query still sees the deleted user for one poll.
        if directoryLag {
            directoryLag = false
            return false
        }
        return true
    }

    private func snapshot() throws -> BrewMDMServiceAccountPOSIXReadback.Snapshot {
        if (fault == .incompleteAfterUser && !userPresent) || (fault == .incompleteAfterGroup && !groupPresent) {
            return try BrewMDMServiceAccountPOSIXReadback.decode(Data(#"{"user":{"absent":{}}}"#.utf8))
        }
        let user = userPresent
            ? #"{"present":{"_0":{"name":"brewmdm","userID":502,"groupID":702,"homeDirectory":"/var/db/brewmdm","shell":"/usr/bin/false"}}}"#
            : #"{"absent":{}}"#
        let group = groupPresent
            ? #"{"present":{"_0":{"name":"brewmdm","groupID":\#(observedGroupID)}}}"#
            : #"{"absent":{}}"#
        return try BrewMDMServiceAccountPOSIXReadback.decode(Data(#"{"user":\#(user),"group":\#(group)}"#.utf8))
    }
}
