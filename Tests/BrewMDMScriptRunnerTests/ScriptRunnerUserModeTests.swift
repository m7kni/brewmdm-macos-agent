import BrewMDMProtocol
import Darwin
import Foundation
import Testing

@testable import BrewMDMScriptRunner

private typealias Vocabulary = ScriptWorkVocabularyV1

@Suite("script runner signed-in user")
struct ScriptRunnerUserModeTests {
    /// The test's own account under another of its groups, so a file's group tells whose it is.
    private func person() throws -> ScriptRunnerUser {
        var groups = [gid_t](repeating: 0, count: Int(NGROUPS_MAX))
        let count = getgroups(NGROUPS_MAX, &groups)
        let group = try #require(groups.prefix(Int(max(count, 0))).first { $0 != getegid() && $0 != 0 })
        return ScriptRunnerUser(userID: geteuid(), groupID: group, name: "person", home: "/Users/person")
    }

    @Test("a user's run waits until someone signs in")
    func waitsForSomeone() async throws {
        let (mac, server) = try await ScriptRunnerFixture.enrolled()
        let users = mac.entry(runAs: Vocabulary.runAsSignedInUser)
        let roots = mac.entry(script: "20000000-0000-4000-8000-000000000002")
        // The entry that waits does not hold back the other one.
        #expect(try await mac.run(users, roots, from: server).map(\.runAs) == [Vocabulary.runAsRoot])
        #expect(try mac.status().waiting.map(\.entryId) == [users.entryId])
        mac.signedInUser.withLock { $0 = try? person() }
        mac.advance(milliseconds: 1_000)
        try await mac.pass()
        #expect(try mac.results().map(\.runAs) == [Vocabulary.runAsRoot, Vocabulary.runAsSignedInUser])
        #expect(try mac.status().waiting.isEmpty)
    }

    @Test("the run's directory stays root's, and only the script and tmp are the user's")
    func userRunFilesCannotBeSwapped() async throws {
        let (mac, server) = try await ScriptRunnerFixture.enrolled()
        let user = try person()
        mac.signedInUser.withLock { $0 = user }
        try await mac.run(mac.entry(runAs: Vocabulary.runAsSignedInUser), from: server)
        let root = ScriptRunnerFixture.owner.groupID
        let files = try #require(mac.text("files")).split(separator: "\n").map(String.init)
        #expect(files == [
            ". 711 \(root)", "tmp 700 \(user.groupID)", "script 400 \(user.groupID)", "start 600 \(root)",
        ])
    }

    @Test("a script's data is never on a command line")
    func dataStaysOffTheCommandLine() async throws {
        let (mac, server) = try await ScriptRunnerFixture.enrolled()
        mac.signedInUser.withLock { $0 = try? person() }
        let entry = mac.entry(
            parameters: [ScriptWorkParameterV1(name: "PARAM_SITE", value: "not for everyone")],
            runAs: Vocabulary.runAsSignedInUser
        )
        let run = try #require(try await mac.run(entry, from: server).first)
        let command = try #require(mac.text("command"))
        #expect(command.contains(run.runId))
        #expect(!command.contains("not for everyone"))
        #expect(ScriptRunnerUserMode.command(userID: 501, runId: run.runId) == [
            "/bin/launchctl", "asuser", "501",
            "/Library/Application Support/BrewMDM/brewmdm-script-runner", "as-user", run.runId, "501",
        ])

        let descriptor = open(mac.path + "/start", O_RDONLY)
        try #require(descriptor >= 0)
        defer { _ = close(descriptor) }
        let start = try ScriptRunnerUserMode.readStart(from: descriptor, owner: ScriptRunnerFixture.owner)
        #expect(start == ScriptRunnerUserStart(interpreter: Vocabulary.interpreterBash, environment: [
            "BREWMDM_SCRIPT_RUN": run.runId, "HOME": "/Users/person", "LANG": "en_US.UTF-8", "LOGNAME": "person",
            "PARAM_SITE": "not for everyone", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "TMPDIR": "\(mac.stateDirectory)/runs/\(run.runId)/tmp", "USER": "person",
        ]))
    }

    @Test("a script that never began is reported as not started, and one that began keeps its status", arguments: [
        (nil, false), ("0", false), ("", true),
    ] as [(String?, Bool)])
    func unstartedScriptIsToldApart(mark: String?, begins: Bool) async throws {
        let (mac, server) = try await ScriptRunnerFixture.enrolled()
        mac.signedInUser.withLock { $0 = try? person() }
        mac.userScriptMark.withLock { $0 = mark }
        let entry = mac.entry(runAs: Vocabulary.runAsSignedInUser)
        let run = try #require(try await mac.run(entry, from: server).first)
        #expect(run.outcome == (begins ? Vocabulary.outcomeExited : Vocabulary.outcomeStartFailed))
        #expect(run.exitCode == (begins ? 71 : nil))
        #expect(run.stdout == (begins ? "said\n" : ""))
    }

    @Test("only an empty mark of root's own says that a script began")
    func markBelongsToRoot() throws {
        let mac = try ScriptRunnerFixture()
        let pass = try #require(try ScriptRunnerPass.begin(mac.configuration()))
        let runId = "60000000-0000-4000-8000-000000000001"
        _ = try pass.runs.newChild(runId, owner: ScriptRunnerFixture.owner, mode: 0o711)
        let path = ScriptRunnerRunPaths(stateDirectory: mac.stateDirectory, runId: runId).mark
        func isSet(owner: ScriptRunnerOwner = ScriptRunnerFixture.owner) -> Bool {
            ScriptRunnerBeginMark.isSet(in: pass.runs, runId: runId, owner: owner)
        }
        #expect(!isSet())
        let mark = try #require(ScriptRunnerBeginMark(path: path))
        #expect(!isSet())
        #expect(mark.set())
        #expect(isSet())
        #expect(!isSet(owner: ScriptRunnerOwner(userID: geteuid() + 1, groupID: getegid())))
        #expect(mark.clear())
        #expect(!isSet())
        // A mark that is already there is never taken over.
        #expect(ScriptRunnerBeginMark(path: path) == nil)
    }

    @Test("the second half marks what it has open to close when the script starts")
    func secondHalfClosesItsFiles() throws {
        let file = open("/dev/null", O_RDONLY)
        try #require(file >= 0)
        defer { _ = close(file) }
        let inherited = fcntl(file, F_DUPFD, 60)
        try #require(inherited >= 60)
        defer { _ = close(inherited) }
        #expect(fcntl(inherited, F_GETFD) & FD_CLOEXEC == 0)
        ScriptRunnerUserMode.closeOnStart(inherited..<inherited + 1)
        #expect(fcntl(inherited, F_GETFD) & FD_CLOEXEC != 0)
    }

    @Test("the second half takes its input only from a file that root closed to others")
    func startComesFromRootAlone() throws {
        let mac = try ScriptRunnerFixture()
        let data = try ScriptRunnerState.encode(ScriptRunnerUserStart(interpreter: "bash", environment: [:]))
        let path = mac.path + "/start"
        func read(mode: Int, owner: ScriptRunnerOwner = ScriptRunnerFixture.owner) throws -> ScriptRunnerUserStart {
            try mac.place(data, at: path, mode: mode)
            let descriptor = open(path, O_RDONLY)
            defer { _ = close(descriptor) }
            return try ScriptRunnerUserMode.readStart(from: descriptor, owner: owner)
        }
        #expect(try read(mode: 0o600).interpreter == "bash")
        #expect(throws: ScriptRunnerFileError.unsafe) { try read(mode: 0o644) }
        #expect(throws: ScriptRunnerFileError.unsafe) {
            try read(mode: 0o600, owner: ScriptRunnerOwner(userID: geteuid() + 1, groupID: getegid()))
        }
    }

    @Test("a script starts only once the process cannot become root again", arguments: [
        (Kernel.Fault.none, true), (.keepsSavedUser, false), (.refusesGroups, false), (.refusesUser, false),
    ] as [(Kernel.Fault, Bool)])
    func userModeCannotRegainRoot(fault: Kernel.Fault, starts: Bool) {
        let kernel = Kernel(fault)
        let user = ScriptRunnerUser(userID: 501, groupID: 20, name: "person", home: "/Users/person")
        #expect(kernel.privileges.become(user) == starts)
        guard starts else { return }
        #expect(kernel.groupsOf == "person")
        #expect([kernel.real, kernel.effective, kernel.saved] == [501, 501, 501])
        #expect(kernel.group == 20)
    }

    @Test("root and macOS's own accounts are never the signed-in user", arguments: [uid_t(0), 1, 248, 499])
    func systemAccountsAreNoUsers(userID: uid_t) {
        #expect(ScriptRunnerUser.account(userID) == nil)
    }

    /// The kernel's rules for changing user: only root may take any number, and a process may
    /// always go back to its real or saved one.
    final class Kernel {
        enum Fault: Sendable { case none, keepsSavedUser, refusesGroups, refusesUser }

        let fault: Fault
        var real: uid_t = 0
        var effective: uid_t = 0
        var saved: uid_t = 0
        var group: gid_t = 0
        var groupsOf: String?

        init(_ fault: Fault) {
            self.fault = fault
        }

        var privileges: ScriptRunnerPrivileges {
            ScriptRunnerPrivileges(
                setGroups: { name, _ in
                    guard self.effective == 0, self.fault != .refusesGroups else { return -1 }
                    self.groupsOf = name
                    return 0
                },
                setGroup: { group in
                    guard self.effective == 0 || group == self.group else { return -1 }
                    self.group = group
                    return 0
                },
                setUser: { user in
                    if self.effective == 0 {
                        guard self.fault != .refusesUser else { return -1 }
                        self.real = user
                        self.effective = user
                        if self.fault != .keepsSavedUser { self.saved = user }
                        return 0
                    }
                    return self.takeEffective(user)
                },
                setEffectiveUser: { self.takeEffective($0) },
                users: { [self.real, self.effective] },
                groups: { [self.group, self.group] }
            )
        }

        private func takeEffective(_ user: uid_t) -> Int32 {
            guard effective == 0 || user == real || user == saved else { return -1 }
            effective = user
            return 0
        }
    }
}
