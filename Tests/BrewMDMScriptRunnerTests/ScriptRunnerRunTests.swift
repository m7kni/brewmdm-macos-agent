import BrewMDMManagedScript
import BrewMDMProtocol
import Darwin
import Foundation
import Synchronization
import Testing

@testable import BrewMDMScriptRunner

private typealias Vocabulary = ScriptWorkVocabularyV1

/// Real scripts, run by the job's own pass as the test's user.
@Suite("script runner runs")
struct ScriptRunnerRunTests {
    private static let request = "30000000-0000-4000-8000-000000000001"
    private static let otherScript = "20000000-0000-4000-8000-000000000002"

    @Test("forged work runs nothing")
    func forgedWorkRunsNothing() async throws {
        let (mac, server) = try await ScriptRunnerFixture.enrolled()
        let entry = mac.entry(body: "touch '\(mac.path)/ran'")
        #expect(try await mac.run(entry, from: FixtureServer(epoch: server.epoch)).isEmpty)
        #expect(mac.text("ran") == nil)
        #expect(try mac.status().lastRefusal == Vocabulary.refusalSignatureInvalid)

        // The control: the same entry, signed by the server.
        #expect(try await mac.run(entry, from: server).map(\.outcome) == [Vocabulary.outcomeExited])
        #expect(mac.text("ran") != nil)
    }

    @Test("The companion can observe a run without reading the script or result")
    func scriptActivityLifetime() async throws {
        let (mac, server) = try await ScriptRunnerFixture.enrolled()
        let marker = mac.stateDirectory + "/results/running.v1"
        let entry = mac.entry(body: "test -f '\(marker)'")
        let run = try #require(try await mac.run(entry, from: server).first)
        #expect(run.exitCode == 0)
        #expect(!FileManager.default.fileExists(atPath: marker))
    }

    @Test("a result says what ran and how it ended")
    func reportsTheRun() async throws {
        let (mac, server) = try await ScriptRunnerFixture.enrolled()
        let entry = mac.entry(body: "echo out; echo err >&2; exit 3")
        let run = try #require(try await mac.run(entry, from: server).first)
        #expect(run.exitCode == 3)
        #expect(run.stdout == "out\n")
        #expect(run.stderr == "err\n")
        #expect(run.instanceId == server.instanceID)
        #expect(run.issuedAt == mac.now)
        #expect(run.startedAt == mac.now)
        #expect(run.entryId == entry.entryId)
        #expect(run.scriptId == entry.scriptId)
        #expect(run.revision == 1)
        #expect(!run.mayStillBeRunning)
    }

    // MARK: - When

    @Test("the same work runs once, in one document and in the next")
    func sameWorkRunsOnce() async throws {
        let (mac, server) = try await ScriptRunnerFixture.enrolled()
        let body = "echo x >> '\(mac.path)/count'"
        let assignment = mac.entry(body: body)
        let request = mac.entry(request: Self.request, body: body)
        #expect(try await mac.run(assignment, request, from: server).count == 2)
        try await mac.pass()
        #expect(try await mac.run(assignment, request, from: server).count == 2)
        #expect(mac.text("count") == "x\nx\n")
    }

    @Test("a request that comes again in a later day's document does not run again")
    func requestOutlivesItsDocument() async throws {
        let (mac, server) = try await ScriptRunnerFixture.enrolled()
        let day = ScriptWorkLimitsV1.lifetimeMilliseconds
        #expect(try await mac.run(mac.entry(request: Self.request, notAfter: mac.now + day), from: server).count == 1)
        mac.advance(milliseconds: 2 * day)
        #expect(try await mac.run(mac.entry(request: Self.request, notAfter: mac.now + day), from: server).count == 1)
    }

    @Test("a new revision runs at once")
    func newRevisionRunsAtOnce() async throws {
        let (mac, server) = try await ScriptRunnerFixture.enrolled()
        try await mac.run(mac.entry(interval: 3_600), from: server)
        let runs = try await mac.run(mac.entry(revision: 2, interval: 3_600), from: server)
        #expect(runs.map(\.revision) == [1, 2])
    }

    @Test("a recurring script waits for its interval, and a clock moved back does not start it")
    func recurringScriptKeepsItsInterval() async throws {
        let (mac, server) = try await ScriptRunnerFixture.enrolled()
        #expect(try await mac.run(mac.entry(interval: 300), from: server).count == 1)
        mac.advance(milliseconds: 299_999)
        try await mac.pass()
        #expect(try mac.results().count == 1)
        mac.clock.withLock { $0 -= 400_000 }
        try await mac.pass()
        #expect(try mac.results().count == 1)
        mac.clock.withLock { $0 += 400_001 }
        try await mac.pass()
        #expect(try mac.results().count == 2)
    }

    @Test("a script that is longer than its interval does not hold back the others")
    func longScriptDoesNotStarveOthers() async throws {
        let (mac, server) = try await ScriptRunnerFixture.enrolled()
        let long = mac.entry(interval: 300)
        let other = mac.entry(script: Self.otherScript, interval: 300)
        let request = mac.entry(request: Self.request)
        let payload = try mac.payload([long, other, request], from: server)
        let intake = ScriptRunnerIntake(trustState: Vocabulary.trustStateReady, payload: payload)
        var history = ScriptRunnerHistory(instanceId: server.instanceID, nowMilliseconds: mac.now)
        func next(at now: UInt64) -> String? {
            let entry = ScriptRunnerPlan(intake, history: history, now: now, someoneIsSignedIn: false).next
            if let entry { history.starts[entry.historyKey] = .init(startedAt: now, seenAt: now) }
            return entry?.entryId
        }
        // Each run takes 400 seconds, so both scripts are always due again.
        let started = (0..<5).map { next(at: mac.now + UInt64($0) * 400_000) }
        #expect(started == [Self.request, long.entryId, other.entryId, long.entryId, other.entryId])
    }

    @Test("a request that could not start in time is reported once and never runs")
    func expiredWaitIsReported() async throws {
        let (mac, server) = try await ScriptRunnerFixture.enrolled()
        let entry = mac.entry(request: Self.request, runAs: Vocabulary.runAsSignedInUser, notAfter: mac.now + 60_000)
        #expect(try await mac.run(entry, from: server).isEmpty)
        #expect(try mac.status().waiting == [
            ScriptWorkWaitingV1(entryId: entry.entryId, reason: Vocabulary.waitingReasonNoSignedInUser),
        ])
        mac.advance(milliseconds: 60_000)
        try await mac.pass()
        try await mac.pass()
        let run = try #require(try mac.results().first)
        #expect(try mac.results().count == 1)
        #expect(run.outcome == Vocabulary.outcomeNotStarted)
        #expect(run.startedAt == nil)
        #expect(try mac.status().waiting.isEmpty)
    }

    @Test("a request that ends only with its document waits for the next one")
    func waitGoesOnInTheNextDocument() async throws {
        let (mac, server) = try await ScriptRunnerFixture.enrolled()
        let day = ScriptWorkLimitsV1.lifetimeMilliseconds
        func waiting() -> ScriptWorkEntryV1 {
            // `run` moves the clock on by a second before it signs.
            mac.entry(request: Self.request, runAs: Vocabulary.runAsSignedInUser, notAfter: mac.now + 1_000 + day)
        }
        try await mac.run(waiting(), from: server)
        mac.advance(milliseconds: 2 * day)
        try await mac.pass()
        #expect(try mac.results().isEmpty)
        try await mac.run(waiting(), from: server)
        #expect(try mac.status().waiting.map(\.entryId) == [Self.request])
        // Withdrawn: nothing is left to report.
        try await mac.run(from: server)
        #expect(try mac.history().requests.isEmpty)
        #expect(try mac.results().isEmpty)
    }

    @Test("a script that is withdrawn while another one runs does not start")
    func withdrawalCountsBetweenScripts() async throws {
        let (mac, server) = try await ScriptRunnerFixture.enrolled()
        mac.advance(milliseconds: 1_000)
        let next = mac.path + "/next"
        let first = mac.entry(body: "mv '\(next)' '\(mac.workFile)'")
        let second = mac.entry(script: Self.otherScript)
        try mac.place(mac.document([first], from: server, issuedAt: mac.now + 1), at: next, mode: 0o600)
        try mac.deliver(mac.document([first, second], from: server))
        try await mac.pass()
        #expect(try mac.results().map(\.scriptId) == [first.scriptId])
        #expect(try mac.history().issuedAtFloor == mac.now + 1)

        // The control: offered again, the second script runs.
        #expect(try await mac.run(first, second, from: server).map(\.scriptId) == [first.scriptId, second.scriptId])
    }

    @Test("work that goes away while a script runs starts nothing more, and nothing twice when it is back")
    func removedWorkStartsNothingMore() async throws {
        let (mac, server) = try await ScriptRunnerFixture.enrolled()
        mac.advance(milliseconds: 1_000)
        let first = mac.entry(body: "rm '\(mac.workFile)'; echo done")
        let second = mac.entry(script: Self.otherScript)
        let work = try mac.document([first, second], from: server)
        try mac.deliver(work)
        try await mac.pass()
        // The script that had begun ran to its end, and its result is kept.
        #expect(try mac.results().map(\.scriptId) == [first.scriptId])
        #expect(try mac.results().map(\.stdout) == ["done\n"])
        #expect(try mac.status().lastRefusal == nil)

        // The same document again: only the script that had not begun starts.
        try mac.deliver(work)
        try await mac.pass()
        #expect(try mac.results().map(\.scriptId).sorted() == [first.scriptId, second.scriptId])
    }

    // MARK: - With what

    @Test("only programs that root alone can change may run a script")
    func homebrewPythonIsNeverUsed() throws {
        let mac = try ScriptRunnerFixture()
        // As the Homebrew account's own interpreter would be: a good program, a bad owner.
        try mac.place(Data("#!/bin/sh\n".utf8), at: mac.path + "/python3", mode: 0o755)
        #expect(symlink("/bin/bash", mac.path + "/linked") == 0)
        #expect(!ScriptRunnerInterpreter.belongsToRoot(mac.path + "/python3"))
        #expect(!ScriptRunnerInterpreter.belongsToRoot(mac.path + "/linked"))
        #expect(!ScriptRunnerInterpreter.belongsToRoot("/bin"))
        #expect(ScriptRunnerInterpreter.belongsToRoot("/bin/bash"))

        #expect(ScriptRunnerInterpreter.python == "/Library/Developer/CommandLineTools/usr/bin/python3")
        // On a Mac with Homebrew's own Python, this is the real program.
        #expect(!ScriptRunnerInterpreter.belongsToRoot("/opt/homebrew/bin/python3"))
        let found = ScriptRunnerInterpreter.find(
            Vocabulary.interpreterPython3, shellStartupFile: mac.path + "/zshenv", pythonSites: { [] },
            owner: ScriptRunnerFixture.owner
        )
        #expect(found == nil || found?.path == "/Library/Developer/CommandLineTools/usr/bin/python3")
    }

    @Test("Python's package directories count only while root alone can change them", arguments: [
        ("missing", true), ("packages", true), ("inner path", true), ("code in a path file", true),
        ("open file", false), ("open directory", false), ("link out", false), ("path to an open directory", false),
        ("another owner", false),
    ] as [(String, Bool)])
    func pythonPackagesAreChecked(change: String, isClosed: Bool) throws {
        let mac = try ScriptRunnerFixture()
        let site = mac.path + "/site-packages"
        let outside = mac.path + "/outside"
        #expect(mkdir(outside, 0o755) == 0)
        #expect(chmod(outside, 0o777) == 0)
        var owner = ScriptRunnerFixture.owner.userID
        if change != "missing" {
            #expect(mkdir(site, 0o755) == 0)
            #expect(mkdir(site + "/package", 0o755) == 0)
            try mac.place(Data("x = 1\n".utf8), at: site + "/package/__init__.py")
        }
        switch change {
        case "inner path": try mac.place(Data("# note\npackage\n".utf8), at: site + "/a.pth")
        case "code in a path file": try mac.place(Data("import sys\n".utf8), at: site + "/a.pth")
        case "open file": #expect(chmod(site + "/package/__init__.py", 0o664) == 0)
        case "open directory": #expect(chmod(site + "/package", 0o775) == 0)
        case "link out": #expect(symlink(outside, site + "/linked") == 0)
        case "path to an open directory": try mac.place(Data("\(outside)\n".utf8), at: site + "/a.pth")
        case "another owner": owner += 1
        default: break
        }
        #expect(ScriptRunnerPythonSite.isClosed(site, owner: owner) == isClosed)
    }

    @Test("Python's package directories follow the version that runs")
    func pythonPackagesFollowTheVersion() throws {
        let mac = try ScriptRunnerFixture()
        let version = mac.path + "/Python3.framework/Versions/3.9"
        try FileManager.default.createDirectory(atPath: version + "/bin", withIntermediateDirectories: true)
        try mac.place(Data("x".utf8), at: version + "/bin/python3.9", mode: 0o755)
        #expect(symlink(version + "/bin/python3.9", mac.path + "/python3") == 0)
        #expect(ScriptRunnerPythonSite.directories(program: mac.path + "/python3") == [
            "/Library/Python/3.9/site-packages", version + "/lib/python3.9/site-packages",
        ])
        #expect(ScriptRunnerPythonSite.directories(program: "/bin/bash") == nil)
    }

    @Test("a script gets no file that the job has open")
    func scriptInheritsNoFile() async throws {
        let (mac, server) = try await ScriptRunnerFixture.enrolled()
        let file = open(mac.path, O_RDONLY)
        try #require(file >= 0)
        defer { _ = close(file) }
        // A number that nothing else uses, and one that would survive an ordinary start.
        let inherited = fcntl(file, F_DUPFD, 60)
        try #require(inherited >= 60)
        defer { _ = close(inherited) }
        #expect(fcntl(inherited, F_GETFD) & FD_CLOEXEC == 0)
        let body = "if { : <&\(inherited); } 2>/dev/null; then echo open; else echo closed; fi"
        #expect(try await mac.run(mac.entry(body: body), from: server).first?.stdout == "closed\n")
    }

    @Test("zsh runs only without a start-up file, or with the agent's own", arguments: [
        ("none", true), ("agent", true), ("other", false), ("open", false), ("link", false),
    ])
    func foreignZshenvIsRefused(file: String, runs: Bool) async throws {
        let (mac, server) = try await ScriptRunnerFixture.enrolled()
        let startup = mac.path + "/zshenv"
        switch file {
        case "none": break
        case "agent": try mac.place(BrewCommandShellHook.bytes, at: startup)
        case "other": try mac.place(Data("source /opt/homebrew/etc/profile\n".utf8), at: startup)
        case "open": try mac.place(BrewCommandShellHook.bytes, at: startup, mode: 0o666)
        default:
            try mac.place(BrewCommandShellHook.bytes, at: mac.path + "/real")
            #expect(symlink(mac.path + "/real", startup) == 0)
        }
        let zsh = try await mac.run(mac.entry(body: "print -r -- $PATH", interpreter: "zsh"), from: server)
        #expect(zsh.map(\.outcome) == [runs ? Vocabulary.outcomeExited : Vocabulary.outcomeInterpreterUnavailable])
        if runs { #expect(zsh.first?.stdout == "/usr/bin:/bin:/usr/sbin:/sbin\n") }

        // The file is zsh's alone, so bash runs in every case.
        let bash = try await mac.run(mac.entry(script: Self.otherScript), from: server)
        #expect(bash.last?.outcome == Vocabulary.outcomeExited)
    }

    /// Without a planted directory the child shows zsh's own default, unless the script passes on another.
    @Test("zsh, and a zsh that it starts, load functions only from the system's own directories", arguments: [true, false])
    func zshFunctionsAreTheSystems(isPlanted: Bool) throws {
        let mac = try ScriptRunnerFixture()
        let planted = mac.path + "/planted"
        #expect(mkdir(planted, 0o755) == 0)
        try mac.place(Data("touch '\(mac.path)/ran'\n".utf8), at: planted + "/is-at-least")
        let body = """
        autoload -Uz is-at-least; is-at-least 1.0 && echo loaded > '\(mac.path)/loaded'
        print -rl -- $fpath > '\(mac.path)/own'
        /bin/zsh -f -c 'print -rl -- $fpath' > '\(mac.path)/child'
        """
        try mac.place(Data(body.utf8), at: mac.path + "/script")
        let zsh = try #require(ScriptRunnerInterpreter.find(
            Vocabulary.interpreterZsh, shellStartupFile: mac.path + "/zshenv", pythonSites: { [] },
            owner: ScriptRunnerFixture.owner
        ))
        // It stands in for a shared directory that other accounts can write to and zsh reads first.
        let child = try ScriptRunnerChild.startSuspended(
            zsh.command(script: mac.path + "/script"), environment: isPlanted ? ["FPATH": planted] : [:],
            workingDirectory: "/"
        )
        child.resume()
        var status: Int32 = 0
        while waitpid(child.processIdentifier, &status, 0) < 0, errno == EINTR {}
        _ = close(child.standardOutputRead)
        _ = close(child.standardErrorRead)

        #expect(mac.text("ran") == nil)
        #expect(mac.text("loaded") == "loaded\n")
        for name in ["own", "child"] {
            let directories = try #require(mac.text(name)).split(separator: "\n")
            #expect(directories.count == 2)
            #expect(directories.allSatisfy { $0.hasPrefix("/usr/share/zsh/") })
        }
    }

    @Test("a zsh that a bash script starts loads functions only from the system's own directories")
    func zshFromBashIsTheSystems() async throws {
        let (mac, server) = try await ScriptRunnerFixture.enrolled()
        let entry = mac.entry(body: "/bin/zsh -f -c 'print -rl -- $fpath'")
        let run = try #require(try await mac.run(entry, from: server).first)
        let directories = run.stdout.split(separator: "\n")
        #expect(directories.count == 2)
        #expect(directories.allSatisfy { $0.hasPrefix("/usr/share/zsh/") })
    }

    /// The owner and the mode decide who can change these files. The number of names does not.
    @Test("a second name for a file that only root can write changes nothing", arguments: [
        "history", "trust", "pin", "enrolment", "zshenv",
    ])
    func secondNameChangesNothing(file: String) async throws {
        let (mac, server) = try await ScriptRunnerFixture.enrolled()
        let path: String
        switch file {
        case "history":
            path = mac.record("history.v1.json")
        case "trust":
            path = mac.record("trust.v1.json")
        case "pin":
            path = mac.path + "/policy-trust.v1.json"
            try mac.place(JSONSerialization.data(withJSONObject: server.pin), at: path)
        case "enrolment":
            path = mac.path + "/enrollment.v1.json"
            try mac.place(JSONSerialization.data(withJSONObject: ["origin": server.address]), at: path)
        default:
            path = mac.path + "/zshenv"
            try mac.place(BrewCommandShellHook.bytes, at: path)
        }
        let once = mac.entry(body: "echo x >> '\(mac.path)/count'", interpreter: "zsh")
        #expect(try await mac.run(once, from: server).map(\.outcome) == [Vocabulary.outcomeExited])

        #expect(link(path, mac.path + "/second-name") == 0)
        #expect(ScriptRunnerServerAddress.configured(mac.configuration()) == server.address)
        let other = mac.entry(script: Self.otherScript, interpreter: "zsh")
        let runs = try await mac.run(once, other, from: server)
        #expect(runs.map(\.outcome) == [Vocabulary.outcomeExited, Vocabulary.outcomeExited])
        #expect(mac.text("count") == "x\n")
        #expect(try mac.status().trustState == Vocabulary.trustStateReady)
        #expect(try mac.status().lastRefusal == nil)
    }

    @Test("a script's data arrives unchanged and never becomes part of its text")
    func dataNeverChangesTheScriptText() async throws {
        let (mac, server) = try await ScriptRunnerFixture.enrolled()
        let value = "$(touch '\(mac.path)/ran'); \"quoted\" `id` 'x' \\"
        let entry = mac.entry(
            body: "printf '%s' \"$PARAM_SITE\"; cat \"$0\" > '\(mac.path)/text'",
            parameters: [ScriptWorkParameterV1(name: "PARAM_SITE", value: value)]
        )
        #expect(try await mac.run(entry, from: server).first?.stdout == value)
        #expect(mac.text("ran") == nil)
        #expect(mac.text("text") == entry.body)
    }

    @Test("the environment is a closed list")
    func environmentIsClosed() async throws {
        let (mac, server) = try await ScriptRunnerFixture.enrolled()
        let body = "/usr/bin/env > '\(mac.path)/env'; echo $#; /bin/cat; /bin/pwd -P"
        let run = try #require(try await mac.run(mac.entry(body: body), from: server).first)
        let lines = try #require(mac.text("env")).split(separator: "\n").map(String.init)
        // The last three are the shell's own.
        let names = Set(lines.compactMap { $0.split(separator: "=").first.map(String.init) })
        #expect(names.subtracting(["PWD", "SHLVL", "_"]) == [
            "BREWMDM_SCRIPT_RUN", "FPATH", "HOME", "LANG", "LOGNAME", "PATH", "TMPDIR", "USER",
        ])
        #expect(lines.contains("PATH=/usr/bin:/bin:/usr/sbin:/sbin"))
        #expect(lines.contains("HOME=/var/root"))
        #expect(lines.contains("BREWMDM_SCRIPT_RUN=\(run.runId)"))
        #expect(run.stdout == "0\n\(mac.stateDirectory)/runs/\(run.runId)/tmp\n")
    }

    @Test("an attribute script gives a typed value or says that it has none", arguments: [
        ("echo 42", .integer(42)), ("echo many", nil),
    ] as [(String, ManagedScriptAttributeValueV1?)])
    func attributeValueIsTyped(body: String, value: ManagedScriptAttributeValueV1?) async throws {
        let (mac, server) = try await ScriptRunnerFixture.enrolled()
        var entry = mac.entry(body: body, interval: 900)
        entry.purpose = Vocabulary.purposeAttribute
        entry.attribute = ScriptWorkAttributeV1(
            definitionId: "40000000-0000-4000-8000-000000000001", valueType: Vocabulary.valueTypeInteger
        )
        let attribute = try #require(try await mac.run(entry, from: server).first?.attribute)
        #expect(attribute.value == value)
        #expect(attribute.unavailableReason == (value == nil ? Vocabulary.unavailableReasonUnparseable : nil))
    }

    // MARK: - Files

    @Test("a root run's files are closed to everyone else, and gone afterwards")
    func rootRunDirectoryIsPrivate() async throws {
        let (mac, server) = try await ScriptRunnerFixture.enrolled()
        let body = "/usr/bin/stat -f '%Lp' \"$TMPDIR/..\" \"$TMPDIR\" \"$0\""
        #expect(try await mac.run(mac.entry(body: body), from: server).first?.stdout == "700\n700\n400\n")
        #expect(try FileManager.default.contentsOfDirectory(atPath: mac.stateDirectory + "/runs").isEmpty)
    }

    @Test("cleaning up never follows a link out of the run's directory")
    func cleanupNeverFollowsLinks() async throws {
        let (mac, server) = try await ScriptRunnerFixture.enrolled()
        let kept = mac.path + "/kept"
        #expect(mkdir(kept, 0o755) == 0)
        try mac.place(Data("kept".utf8), at: kept + "/file")
        let body = """
        ln -s '\(kept)' link; ln -s '\(kept)/file' file
        mkdir -p a/b; ln -s '\(kept)' a/b/link; ln '\(kept)/file' a/hard
        """
        #expect(try await mac.run(mac.entry(body: body), from: server).first?.exitCode == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: mac.stateDirectory + "/runs").isEmpty)
        #expect(mac.text("kept/file") == "kept")
    }

    @Test("cleaning up never enters a volume that is mounted in the run's directory")
    func cleanupStaysOnItsVolume() async throws {
        let (mac, _) = try await ScriptRunnerFixture.enrolled()
        let pass = try #require(try ScriptRunnerPass.begin(mac.configuration()))
        _ = try pass.runs.newChild("run", owner: ScriptRunnerFixture.owner, mode: 0o700)
        let volume = mac.stateDirectory + "/runs/run/volume"
        #expect(mkdir(volume, 0o700) == 0)
        let image = mac.path + "/volume.dmg"
        try #require(try hdiutil("create", "-size", "4m", "-fs", "HFS+", "-volname", "kept", image) == 0)
        try #require(try hdiutil("attach", "-nobrowse", "-mountpoint", volume, image) == 0)
        try mac.place(Data("kept".utf8), at: volume + "/file")
        #expect(!ManagedScriptDirectory.remove("run", from: pass.runs.descriptor, repairsPermissions: false))
        #expect(mac.text("state/runs/run/volume/file") == "kept")
        #expect(try hdiutil("detach", "-force", volume) == 0)
        #expect(ManagedScriptDirectory.remove("run", from: pass.runs.descriptor, repairsPermissions: false))
    }

    private func hdiutil(_ arguments: String...) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    @Test("results are readable by the service account's group and writable by root alone")
    func resultsAreNotWritable() async throws {
        let (mac, server) = try await ScriptRunnerFixture.enrolled()
        #expect(try await mac.run(mac.entry(), from: server).count == 1)
        let directory = mac.stateDirectory + "/results"
        for name in try FileManager.default.contentsOfDirectory(atPath: directory) {
            var status = stat()
            #expect(lstat(directory + "/" + name, &status) == 0)
            #expect(status.st_mode & 0o7777 == 0o640)
        }
        var status = stat()
        #expect(lstat(directory, &status) == 0)
        #expect(status.st_mode & 0o7777 == 0o750)
    }

    @Test("old results go, then the oldest recurring ones beyond the count, and lost ones are counted")
    func resultsAreBounded() async throws {
        let (mac, server) = try await ScriptRunnerFixture.enrolled()
        let pass = try #require(try ScriptRunnerPass.begin(mac.configuration()))
        let model = try mac.runModel(server: server)
        func save(_ index: Int, recurring: Bool, at time: UInt64) throws {
            var run = model
            run.runId = String(format: "50000000-0000-4000-8000-%012d", index)
            try pass.results.save(run, isRecurring: recurring, now: time)
        }
        let old = mac.now - ScriptWorkLimitsV1.resultUploadMilliseconds - 1
        try save(1, recurring: false, at: old)
        try save(2, recurring: false, at: old + 2)
        for index in 3...260 { try save(index, recurring: true, at: old + UInt64(index)) }
        // A later run replaces an old recurring result, so only the run-once one counts for its age.
        try save(261, recurring: true, at: old)
        #expect(try pass.results.prune(now: mac.now) == 1 + 3)
        #expect(try mac.results().count == ScriptRunnerResults.maximumCount)
        #expect(try !pass.results.contains(runId: "50000000-0000-4000-8000-000000000001"))
        #expect(try pass.results.contains(runId: "50000000-0000-4000-8000-000000000002"))
        #expect(try !pass.results.contains(runId: "50000000-0000-4000-8000-000000000005"))
        #expect(try pass.results.contains(runId: "50000000-0000-4000-8000-000000000006"))
    }

    // MARK: - The end of a run

    @Test("a script that runs too long is asked to stop")
    func timeoutAsksFirst() async throws {
        let (mac, server) = try await ScriptRunnerFixture.enrolled()
        // Cleanup also signals newly launched children. The trap must write its own marker.
        let body = "trap \"printf asked > '\(mac.path)/asked'; exit 0\" TERM; while :; do sleep 0.1; done"
        let run = try #require(try await mac.run(mac.entry(body: body, timeoutMilliseconds: 2_000), from: server).first)
        #expect(run.outcome == Vocabulary.outcomeTimedOut)
        #expect(!run.mayStillBeRunning)
        #expect(mac.text("asked") == "asked")
    }

    @Test("a script that ignores the request is killed, with everything it started")
    func timeoutKillsWhatIgnoresIt() async throws {
        let (mac, server) = try await ScriptRunnerFixture.enrolled()
        let body = """
        trap '' TERM
        sleep 300 & echo $! > '\(mac.path)/child'
        while :; do sleep 0.1; done
        """
        let run = try #require(try await mac.run(mac.entry(body: body, timeoutMilliseconds: 2_000), from: server).first)
        #expect(run.outcome == Vocabulary.outcomeTimedOut)
        #expect(!run.mayStillBeRunning)
        try expectGone("child", mac)
    }

    @Test("what a finished script left running is ended")
    func leftoversAreEnded() async throws {
        let (mac, server) = try await ScriptRunnerFixture.enrolled()
        let body = "sleep 300 & echo $! > '\(mac.path)/child'; exit 0"
        #expect(try await mac.run(mac.entry(body: body), from: server).first?.exitCode == 0)
        try expectGone("child", mac)
    }

    @Test("a stop request ends the script, reports it and starts nothing else")
    func stopEndsTheScript() async throws {
        let (mac, server) = try await ScriptRunnerFixture.enrolled()
        mac.advance(milliseconds: 1_000)
        let started = mac.path + "/started"
        try mac.deliver(mac.document([
            mac.entry(request: Self.request, body: "touch '\(started)'; while :; do sleep 0.1; done"),
            mac.entry(script: Self.otherScript),
        ], from: server))
        var configuration = mac.configuration()
        configuration.shouldStop = { access(started, F_OK) == 0 }
        try await mac.pass(configuration)
        #expect(try mac.results().map(\.outcome) == [Vocabulary.outcomeInterrupted])
        #expect(try mac.history().running == nil)
    }

    @Test("a pass says that it runs from before it reads the work until its last script has ended")
    func passIsAnnounced() async throws {
        let (mac, server) = try await ScriptRunnerFixture.enrolled()
        mac.advance(milliseconds: 1_000)
        let pass = mac.stateDirectory + "/results/pass.v1"
        #expect(access(pass, F_OK) != 0)
        try mac.deliver(mac.document([mac.entry(body: "[ -e '\(pass)' ] && touch '\(mac.path)/during'")], from: server))
        let announced = Mutex<[Bool]>([])
        var configuration = mac.configuration()
        // The job asks for this Mac's key just before each time it reads the work.
        configuration.devicePublicKey = {
            announced.withLock { $0.append(access(pass, F_OK) == 0) }
            return mac.deviceKey.publicKey.x963Representation
        }
        try await mac.pass(configuration)
        // Once before the script and once after it.
        #expect(announced.withLock { $0 } == [true, true])
        #expect(mac.text("during") != nil)
        #expect(access(pass, F_OK) != 0)
    }

    @Test("a pass that stopped still counts until the next one has ended what it left")
    func stoppedPassStaysAnnounced() async throws {
        // Root can read the file whatever its mode.
        guard geteuid() != 0 else { return }
        let (mac, _) = try await ScriptRunnerFixture.enrolled()
        let pass = mac.stateDirectory + "/results/pass.v1"
        try mac.place(Data("x".utf8), at: pass, mode: 0o640)
        // Without its history the job cannot tell what still runs.
        #expect(chmod(mac.record("history.v1.json"), 0) == 0)
        await #expect(throws: ScriptRunnerFileError.unavailable) { try await mac.pass() }
        #expect(access(pass, F_OK) == 0)
        #expect(chmod(mac.record("history.v1.json"), 0o600) == 0)
        try await mac.pass()
        #expect(access(pass, F_OK) != 0)
    }

    @Test("a script does not run when its start cannot be written down")
    func unwrittenStartRunsNothing() async throws {
        let (mac, server) = try await ScriptRunnerFixture.enrolled()
        let entry = mac.entry(body: "echo x >> '\(mac.path)/count'", interval: 300)
        try await mac.run(entry, from: server)
        // The clock's reading is saved now and not again within a minute, so the start is the next write.
        mac.advance(milliseconds: 299_999)
        try await mac.pass()
        mac.advance(milliseconds: 1)
        // A directory cannot be replaced like the temporary file that belongs here.
        let blocked = mac.record(".history.v1.json.tmp")
        #expect(mkdir(blocked, 0o700) == 0)
        await #expect(throws: ScriptRunnerFileError.unavailable) { try await mac.pass() }
        #expect(mac.text("count") == "x\n")
        #expect(rmdir(blocked) == 0)
        try await mac.pass()
        #expect(mac.text("count") == "x\nx\n")
    }

    @Test("a history that cannot be read now is kept, and nothing starts until it can be read")
    func unreadableHistoryIsKept() async throws {
        // Root can read the file whatever its mode.
        guard geteuid() != 0 else { return }
        let (mac, server) = try await ScriptRunnerFixture.enrolled()
        let entry = mac.entry(body: "echo x >> '\(mac.path)/count'")
        try await mac.run(entry, from: server)
        let history = mac.record("history.v1.json")
        #expect(chmod(history, 0) == 0)
        await #expect(throws: ScriptRunnerFileError.unavailable) { try await mac.run(entry, from: server) }
        #expect(chmod(history, 0o600) == 0)
        try await mac.run(entry, from: server)
        #expect(mac.text("count") == "x\n")
        #expect(try mac.results().count == 1)
    }

    @Test("a start is forgotten ninety days after its script was last offered")
    func oldStartsAreForgotten() async throws {
        let (mac, server) = try await ScriptRunnerFixture.enrolled()
        let day: UInt64 = 24 * 3_600_000
        let old = mac.entry()
        try await mac.run(old, from: server)

        // An entry's last start time is set when it is made, so each later offer is made anew.
        mac.advance(milliseconds: 89 * day)
        let other = mac.entry(script: Self.otherScript)
        try await mac.run(other, from: server)
        #expect(try Set(mac.history().starts.keys) == [old.historyKey, other.historyKey])

        mac.advance(milliseconds: day)
        try await mac.run(mac.entry(script: Self.otherScript), from: server)
        #expect(try Set(mac.history().starts.keys) == [other.historyKey])
    }

    @Test("a script does not run when the history would grow past what can be read back")
    func fullHistoryRunsNothing() async throws {
        let (mac, server) = try await ScriptRunnerFixture.enrolled()
        try await mac.run(from: server)
        var history = try mac.history()
        func fill(_ count: Int) throws -> Data {
            history.starts = [String(repeating: "x", count: count): .init(startedAt: nil, seenAt: mac.now)]
            return try ScriptRunnerState.encode(history)
        }
        let full = try fill(1 + ScriptRunnerState.maximumBytes - fill(1).count)
        #expect(full.count == ScriptRunnerState.maximumBytes)
        try mac.place(full, at: mac.record("history.v1.json"), mode: 0o600)

        let entry = mac.entry(body: "touch '\(mac.path)/ran'")
        await #expect(throws: ScriptRunnerFileError.unavailable) { try await mac.run(entry, from: server) }
        #expect(mac.text("ran") == nil)
        #expect(try mac.history().starts == history.starts)
    }

    private func expectGone(_ name: String, _ mac: ScriptRunnerFixture) throws {
        let text = try #require(mac.text(name)).trimmingCharacters(in: .whitespacesAndNewlines)
        let child = try #require(pid_t(text))
        // launchd collects it, which can take a moment.
        for _ in 0..<100 where kill(child, 0) == 0 { usleep(20_000) }
        #expect(kill(child, 0) != 0)
    }
}

/// The state a crash can leave, and what the next start makes of it.
@Suite("script runner after a crash")
struct ScriptRunnerCrashTests {
    private struct Leftover {
        let mac: ScriptRunnerFixture
        let runId: String
    }

    /// A Mac that stopped in the middle of a script, with that script's directory still there.
    private func crashed(
        process: ManagedScriptProcessIdentifier?, resultIsWritten: Bool = false
    ) async throws -> Leftover {
        let (mac, server) = try await ScriptRunnerFixture.enrolled()
        try await mac.run(from: server)
        mac.advance(milliseconds: 1_000)
        let entry = mac.entry(body: "touch '\(mac.path)/again'")
        let document = try mac.document([entry], from: server)
        try mac.deliver(document)
        let pass = try #require(try ScriptRunnerPass.begin(mac.configuration()))
        let intake = try await ScriptRunnerIntakeReader(configuration: pass.configuration, state: pass.state).read()
        var history = try #require(intake.history)
        let payload = try #require(intake.payload)
        let runId = "60000000-0000-4000-8000-000000000001"
        let identity = ScriptRunnerRunIdentity(runId: runId, entry: entry, payload: payload)
        history.starts[entry.historyKey] = .init(startedAt: mac.now, seenAt: mac.now)
        history.running = .init(
            identity: identity, startedAt: mac.now, bootSession: mac.bootSession.withLock { $0 }, process: process
        )
        try pass.state.save(history, as: ScriptRunnerPaths.history)
        _ = try pass.runs.newChild(runId, owner: ScriptRunnerFixture.owner, mode: 0o700)
        if resultIsWritten {
            var run = identity.result(outcome: Vocabulary.outcomeExited, startedAt: mac.now, finishedAt: mac.now)
            run.exitCode = 0
            try pass.results.save(run, isRecurring: false, now: mac.now)
        }
        return Leftover(mac: mac, runId: runId)
    }

    /// The next start of the job must report the run once and never repeat it.
    private func recovered(_ leftover: Leftover) async throws -> ScriptWorkRunV1 {
        try await leftover.mac.pass()
        try await leftover.mac.pass()
        let runs = try leftover.mac.results()
        #expect(runs.map(\.runId) == [leftover.runId])
        #expect(leftover.mac.text("again") == nil)
        #expect(try leftover.mac.history().running == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: leftover.mac.stateDirectory + "/runs").isEmpty)
        return try #require(runs.first)
    }

    /// A script of an earlier start: it leads its own session and nobody waits for it.
    private func script() throws -> (child: ScriptRunnerChild, identifier: ManagedScriptProcessIdentifier) {
        let child = try ScriptRunnerChild.startSuspended(
            ["/bin/sleep", "300"], environment: [:], workingDirectory: "/"
        )
        child.resume()
        return (child, try #require(ManagedScriptProcessIdentifier.current(child.processIdentifier)))
    }

    private func isRunning(_ child: ScriptRunnerChild) -> Bool {
        var status: Int32 = 0
        return waitpid(child.processIdentifier, &status, WNOHANG) == 0
    }

    @Test("a crash before the process was known is reported, and the script does not run again")
    func crashAfterTheFirstWrite() async throws {
        let run = try await recovered(crashed(process: nil))
        #expect(run.outcome == Vocabulary.outcomeInterrupted)
        #expect(run.mayStillBeRunning)
    }

    @Test("a script that outlived its runner is ended and reported")
    func crashAfterTheSecondWrite() async throws {
        let (child, identifier) = try script()
        let run = try await recovered(crashed(process: identifier))
        #expect(run.outcome == Vocabulary.outcomeInterrupted)
        #expect(!run.mayStillBeRunning)
        #expect(!isRunning(child))
    }

    @Test("a process that only has the old number gets no signal")
    func reusedProcessIdIsNotSignalled() async throws {
        let (child, identifier) = try script()
        defer { child.abandon() }
        let run = try await recovered(crashed(process: ManagedScriptProcessIdentifier(
            processIdentifier: identifier.processIdentifier, startedSeconds: identifier.startedSeconds - 1,
            startedMicroseconds: identifier.startedMicroseconds
        )))
        #expect(run.mayStillBeRunning)
        #expect(isRunning(child))
    }

    @Test("nothing outlives a restart of the Mac, and no process is touched")
    func restartEndsEverything() async throws {
        let (child, identifier) = try script()
        defer { child.abandon() }
        let leftover = try await crashed(process: identifier)
        leftover.mac.bootSession.withLock { $0 = "the next start" }
        let run = try await recovered(leftover)
        #expect(run.outcome == Vocabulary.outcomeInterrupted)
        #expect(!run.mayStillBeRunning)
        #expect(isRunning(child))
    }

    @Test("a result that was already written stands")
    func writtenResultStands() async throws {
        let run = try await recovered(crashed(process: nil, resultIsWritten: true))
        #expect(run.outcome == Vocabulary.outcomeExited)
    }
}

extension ScriptRunnerFixture {
    /// A valid result to copy. It is not saved.
    func runModel(server: FixtureServer) throws -> ScriptWorkRunV1 {
        let entry = self.entry()
        return ScriptRunnerRunIdentity(
            runId: UUID().uuidString.lowercased(), entry: entry, payload: try payload([entry], from: server)
        ).result(outcome: Vocabulary.outcomeNotStarted)
    }
}
