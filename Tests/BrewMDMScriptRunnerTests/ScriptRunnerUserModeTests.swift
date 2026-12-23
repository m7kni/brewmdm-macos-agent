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

    @Test("only tmp is the user's, who can read the script and change nothing else")
    func userRunFilesCannotBeSwapped() async throws {
        let (mac, server) = try await ScriptRunnerFixture.enrolled()
        let user = try person()
        mac.signedInUser.withLock { $0 = user }
        try await mac.run(mac.entry(runAs: Vocabulary.runAsSignedInUser), from: server)
        let root = ScriptRunnerFixture.owner.groupID
        let files = try #require(mac.text("files")).split(separator: "\n").map(String.init)
        #expect(files == [
            ". 711 \(root)", "tmp 700 \(user.groupID)", "script 400 \(root)", "start 600 \(root)",
        ])
        // One line for the file, and one for the only account that is let in beside root.
        let access = try #require(mac.text("access")).split(separator: "\n").map(String.init)
        #expect(access.count == 2)
        #expect(access.last?.trimmingCharacters(in: .whitespaces) == "0: user:\(NSUserName()) allow read")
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
        #expect(start.interpreter == Vocabulary.interpreterBash)
        var environment = start.environment
        let functionPath = environment.removeValue(forKey: "FPATH")
        #expect(functionPath?.hasPrefix("/usr/share/zsh/site-functions") == true)
        #expect(environment == [
            "BREWMDM_SCRIPT_RUN": run.runId, "HOME": "/Users/person", "LANG": "en_US.UTF-8", "LOGNAME": "person",
            "PARAM_SITE": "not for everyone", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "TMPDIR": "\(mac.stateDirectory)/runs/\(run.runId)/tmp", "USER": "person",
        ])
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

    /// The person signs out after the job chose the script and before its second half starts.
    private func signingOut(_ mac: ScriptRunnerFixture) -> ScriptRunnerConfiguration {
        var configuration = mac.configuration()
        let command = configuration.userCommand
        configuration.userCommand = { userID, runId in
            mac.signedInUser.withLock { $0 = nil }
            return command(userID, runId)
        }
        return configuration
    }

    @Test("a script that never began because its user signed out waits, and then runs once", arguments: [
        (nil, false), ("0", false), (nil, true),
    ] as [(String?, Bool)])
    func signOutBeforeTheStartWaits(mark: String?, isRequest: Bool) async throws {
        let (mac, server) = try await ScriptRunnerFixture.enrolled()
        mac.signedInUser.withLock { $0 = try? person() }
        mac.userScriptMark.withLock { $0 = mark }
        mac.advance(milliseconds: 1_000)
        let entry = mac.entry(
            request: isRequest ? "30000000-0000-4000-8000-000000000001" : nil, runAs: Vocabulary.runAsSignedInUser
        )
        try mac.deliver(mac.document([entry], from: server))
        let status = try await mac.pass(signingOut(mac))
        // The control: the start got as far as the second half.
        #expect(mac.text("command") != nil)
        #expect(status.waiting == [
            ScriptWorkWaitingV1(entryId: entry.entryId, reason: Vocabulary.waitingReasonNoSignedInUser),
        ])
        #expect(try mac.results().isEmpty)
        let history = try mac.history()
        #expect(history.starts.isEmpty)
        #expect(history.running == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: mac.stateDirectory + "/runs").isEmpty)

        mac.signedInUser.withLock { $0 = try? person() }
        mac.userScriptMark.withLock { $0 = "" }
        try await mac.pass()
        try await mac.pass()
        let runs = try mac.results()
        #expect(runs.map(\.outcome) == [Vocabulary.outcomeExited])
        #expect(history.requests.values.map(\.identity.runId) == (isRequest ? runs.map(\.runId) : []))
    }

    @Test("a script that may have begun before its user signed out never runs again")
    func signOutAfterTheStartIsFinal() async throws {
        let (mac, server) = try await ScriptRunnerFixture.enrolled()
        mac.signedInUser.withLock { $0 = try? person() }
        mac.advance(milliseconds: 1_000)
        try mac.deliver(mac.document([mac.entry(runAs: Vocabulary.runAsSignedInUser)], from: server))
        #expect(try await mac.pass(signingOut(mac)).waiting.isEmpty)
        mac.signedInUser.withLock { $0 = try? person() }
        try await mac.pass()
        #expect(try mac.results().map(\.outcome) == [Vocabulary.outcomeExited])
    }

    @Test("a recurring script that waits after a sign-out keeps its last start")
    func signOutKeepsTheLastStart() async throws {
        let (mac, server) = try await ScriptRunnerFixture.enrolled()
        mac.signedInUser.withLock { $0 = try? person() }
        try await mac.run(mac.entry(interval: 300, runAs: Vocabulary.runAsSignedInUser), from: server)
        let starts = try mac.history().starts
        #expect(starts.count == 1)
        mac.advance(milliseconds: 300_000)
        mac.userScriptMark.withLock { $0 = nil }
        try await mac.pass(signingOut(mac))
        #expect(try mac.results().count == 1)
        #expect(try mac.history().starts == starts)
        mac.signedInUser.withLock { $0 = try? person() }
        mac.userScriptMark.withLock { $0 = "" }
        try await mac.pass()
        #expect(try mac.results().count == 2)
    }

    @Test("a start whose files cannot be removed is not tried again")
    func signOutWithLeftoverFilesIsFinal() async throws {
        let (mac, server) = try await ScriptRunnerFixture.enrolled()
        mac.signedInUser.withLock { $0 = try? person() }
        mac.advance(milliseconds: 1_000)
        try mac.deliver(mac.document([mac.entry(runAs: Vocabulary.runAsSignedInUser)], from: server))
        var configuration = mac.configuration()
        configuration.userCommand = { _, runId in
            mac.signedInUser.withLock { $0 = nil }
            let locked = "\(mac.stateDirectory)/runs/\(runId)/tmp/locked"
            return ["/bin/bash", "-c", "mkdir -p \"$1/inner\" && chmod 500 \"$1\"", "lock", locked]
        }
        #expect(try await mac.pass(configuration).waiting.isEmpty)
        let run = try #require(try mac.results().first)
        #expect(run.outcome == Vocabulary.outcomeStartFailed)
        #expect(chmod("\(mac.stateDirectory)/runs/\(run.runId)/tmp/locked", 0o700) == 0)
        mac.signedInUser.withLock { $0 = try? person() }
        try await mac.pass()
        #expect(try mac.results().count == 1)
    }

    @Test("a stop request before the script began leaves it waiting when its user is gone")
    func stopBeforeTheStartWaits() async throws {
        let (mac, server) = try await ScriptRunnerFixture.enrolled()
        mac.signedInUser.withLock { $0 = try? person() }
        mac.advance(milliseconds: 1_000)
        try mac.deliver(mac.document([mac.entry(runAs: Vocabulary.runAsSignedInUser)], from: server))
        let started = mac.path + "/started"
        var configuration = mac.configuration()
        configuration.userCommand = { _, _ in
            mac.signedInUser.withLock { $0 = nil }
            return ["/bin/bash", "-c", "touch \"$1\"; while :; do sleep 0.1; done", "wait", started]
        }
        configuration.shouldStop = { access(started, F_OK) == 0 }
        try await mac.pass(configuration)
        #expect(try mac.results().isEmpty)
        #expect(try mac.history().starts.isEmpty)
        mac.signedInUser.withLock { $0 = try? person() }
        try await mac.pass()
        #expect(try mac.results().map(\.outcome) == [Vocabulary.outcomeExited])
    }

    @Test("only an empty mark of root's own says that a script began")
    func markBelongsToRoot() throws {
        let mac = try ScriptRunnerFixture()
        let pass = try #require(try ScriptRunnerPass.begin(mac.configuration()))
        let runId = "60000000-0000-4000-8000-000000000001"
        _ = try pass.runs.newChild(runId, owner: ScriptRunnerFixture.owner, mode: 0o711)
        let path = ScriptRunnerRunPaths(stateDirectory: mac.stateDirectory, runId: runId).mark
        func reading(owner: ScriptRunnerOwner = ScriptRunnerFixture.owner) -> ScriptRunnerBeginMark.Reading {
            ScriptRunnerBeginMark.read(in: pass.runs, runId: runId, owner: owner)
        }
        #expect(reading() == .notBegun)
        let mark = try #require(ScriptRunnerBeginMark(path: path))
        #expect(reading() == .notBegun)
        #expect(mark.set())
        #expect(reading() == .begun)
        // What cannot be explained counts as a script that may have begun.
        #expect(reading(owner: ScriptRunnerOwner(userID: geteuid() + 1, groupID: getegid())) == .unclear)
        #expect(mark.clear())
        #expect(reading() == .notBegun)
        // A mark that is already there is never taken over.
        #expect(ScriptRunnerBeginMark(path: path) == nil)
    }

    @Test("a user's script starts with no signal blocked or ignored, whatever the job's thread had")
    func secondHalfClearsSignals() throws {
        let mac = try ScriptRunnerFixture()
        // Where SIGTERM is blocked, the first line waits until sleep ends by itself, with status 0.
        let body = """
        sleep 5 & kill $!; wait $!; echo $? > '\(mac.path)/term'
        kill -USR2 $$; echo lives > '\(mac.path)/lives'
        """
        var all = sigset_t()
        sigfillset(&all)
        var before = sigset_t()
        try #require(pthread_sigmask(SIG_SETMASK, &all, &before) == 0)
        let handler = signal(SIGUSR2, SIG_IGN)
        let started = ScriptRunnerUserMode.start(
            ["/bin/bash", "--noprofile", "--norc", "-c", body], environment: ["PATH": "/usr/bin:/bin"], flags: 0
        )
        _ = signal(SIGUSR2, handler)
        #expect(pthread_sigmask(SIG_SETMASK, &before, nil) == 0)

        let child = try #require(started)
        var status: Int32 = 0
        var ended: pid_t = 0
        for _ in 0..<1_000 where ended == 0 {
            ended = waitpid(child, &status, WNOHANG)
            if ended == 0 { usleep(20_000) }
        }
        if ended == 0 {
            _ = kill(child, SIGKILL)
            _ = waitpid(child, &status, 0)
        }
        #expect(ended == child)
        #expect(mac.text("term") == "143\n")
        #expect(mac.text("lives") == nil)
        #expect(status & 0x7f == SIGUSR2)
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
