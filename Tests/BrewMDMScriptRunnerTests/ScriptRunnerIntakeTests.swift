import BrewMDMProtocol
import CryptoKit
import Darwin
import Foundation
import Synchronization
import Testing

@testable import BrewMDMScriptRunner

private typealias Vocabulary = ScriptWorkVocabularyV1

@Suite("script runner signed work")
struct ScriptRunnerIntakeTests {
    private func enrolledMac() async throws -> (ScriptRunnerFixture, FixtureServer) {
        let mac = try ScriptRunnerFixture()
        let server = FixtureServer()
        mac.trust(server)
        try await mac.pass()
        mac.advance(milliseconds: 1_000)
        return (mac, server)
    }

    private func intake(_ mac: ScriptRunnerFixture) async throws -> ScriptRunnerIntake {
        let pass = try #require(try ScriptRunnerPass.begin(mac.configuration()))
        return try await ScriptRunnerIntakeReader(configuration: pass.configuration, state: pass.state).read()
    }

    @Test("work that the server did not sign is refused")
    func forgedWorkIsRefused() async throws {
        let (mac, server) = try await enrolledMac()
        try mac.deliver(mac.document([mac.entry()], from: FixtureServer(epoch: server.epoch)))
        let forged = try await intake(mac)
        #expect(forged.payload == nil)
        #expect(forged.lastRefusal == Vocabulary.refusalSignatureInvalid)

        // The control: the same entry, signed by the server.
        try mac.deliver(mac.document([mac.entry()], from: server))
        #expect(try await intake(mac).payload?.entries.count == 1)
    }

    @Test("older work is refused, and the same document is accepted again")
    func olderWorkIsRefused() async throws {
        let (mac, server) = try await enrolledMac()
        let old = try mac.document([mac.entry()], from: server)
        try mac.deliver(old)
        #expect(try await intake(mac).payload != nil)
        #expect(try await intake(mac).payload != nil)
        mac.advance(milliseconds: 1_000)
        try mac.deliver(mac.document(from: server))
        #expect(try await intake(mac).payload != nil)
        try mac.deliver(old)
        let replayed = try await intake(mac)
        #expect(replayed.payload == nil)
        #expect(replayed.lastRefusal == Vocabulary.refusalOlderThanAccepted)
    }

    @Test("other content with the newest issue time is refused")
    func sameTimeWithOtherContentIsRefused() async throws {
        let (mac, server) = try await enrolledMac()
        try mac.deliver(mac.document(from: server))
        #expect(try await intake(mac).payload != nil)
        try mac.deliver(mac.document([mac.entry()], from: server))
        #expect(try await intake(mac).lastRefusal == Vocabulary.refusalOlderThanAccepted)
    }

    @Test("a new history refuses work from before it, whatever the state it lost", arguments: ["gone", "damaged"])
    func newHistoryRefusesOlderWork(state: String) async throws {
        let (mac, server) = try await enrolledMac()
        try mac.deliver(mac.document([mac.entry()], from: server))
        #expect(try await intake(mac).payload != nil)
        mac.advance(milliseconds: 1_000)
        let history = mac.stateDirectory + "/history.v1.json"
        if state == "gone" {
            try FileManager.default.removeItem(atPath: history)
        } else {
            try mac.place(Data("[]".utf8), at: history)
        }
        #expect(try await intake(mac).lastRefusal == Vocabulary.refusalOlderThanAccepted)
        #expect(try mac.history().issuedAtFloor == mac.now)
    }

    @Test("work for another Mac is refused")
    func otherMacsWorkIsRefused() async throws {
        let (mac, server) = try await enrolledMac()
        try mac.deliver(mac.document([mac.entry()], from: server, deviceKey: P256.Signing.PrivateKey()))
        let refused = try await intake(mac)
        #expect(refused.payload == nil)
        #expect(refused.lastRefusal == Vocabulary.refusalWrongDevice)
    }

    @Test("work that is held back ends after its day")
    func withheldWorkExpires() async throws {
        let (mac, server) = try await enrolledMac()
        try mac.deliver(mac.document([mac.entry()], from: server))
        #expect(try await intake(mac).payload != nil)
        mac.advance(milliseconds: ScriptWorkLimitsV1.lifetimeMilliseconds)
        let refused = try await intake(mac)
        #expect(refused.payload == nil)
        #expect(refused.lastRefusal == Vocabulary.refusalExpired)
    }

    @Test("an unsafe work file is not read", arguments: ["link", "linked parent", "hard link", "pipe", "directory", "owner", "size"])
    func unsafeWorkFileIsRefused(kind: String) async throws {
        let (mac, server) = try await enrolledMac()
        let real = mac.path + "/real.json"
        try mac.place(mac.document([mac.entry()], from: server), at: real)
        var configuration = mac.configuration()
        switch kind {
        case "link":
            #expect(symlink(real, mac.workFile) == 0)
        case "linked parent":
            #expect(symlink(mac.path, mac.path + "/parent") == 0)
            configuration.workFile = mac.path + "/parent/real.json"
        case "hard link":
            #expect(link(real, mac.workFile) == 0)
        case "pipe":
            #expect(mkfifo(mac.workFile, 0o600) == 0)
        case "directory":
            #expect(mkdir(mac.workFile, 0o700) == 0)
        case "owner":
            configuration.workFile = real
            configuration.serviceAccount = ScriptRunnerOwner(userID: geteuid() + 1, groupID: getegid())
        default:
            try mac.deliver(Data(repeating: 0x20, count: Int(ScriptWorkLimitsV1.envelopeBytes) + 1))
        }
        let status = try await mac.pass(configuration)
        #expect(status.lastRefusal == Vocabulary.refusalFileUnsafe)
        #expect(try mac.history().payloadDigest == nil)

        // The control: the same bytes in a plain file.
        configuration = mac.configuration()
        configuration.workFile = mac.path + "/plain.json"
        try mac.place(Data(contentsOf: URL(fileURLWithPath: real)), at: configuration.workFile)
        #expect(try await mac.pass(configuration).lastRefusal == nil)
    }

    @Test("a file that is swapped after it was read changes nothing")
    func swapAfterReadChangesNothing() async throws {
        let (mac, server) = try await enrolledMac()
        try mac.deliver(mac.document([mac.entry()], from: server))
        let accepted = try await intake(mac)
        try mac.deliver(Data("swapped".utf8))
        #expect(accepted.payload?.entries.count == 1)
        #expect(try mac.history().issuedAtFloor == mac.now)
        #expect(try await intake(mac).lastRefusal == Vocabulary.refusalMalformed)
    }

    @Test("without the helper's answer no work is accepted")
    func missingDeviceKeyStopsWork() async throws {
        let (mac, server) = try await enrolledMac()
        try mac.deliver(mac.document([mac.entry()], from: server))
        mac.deviceKeyIsAvailable.withLock { $0 = false }
        #expect(try await intake(mac).payload == nil)
        #expect(try await mac.pass().trustState == Vocabulary.trustStateIdentityUnavailable)
    }

    @Test("a clock behind the newest work is reported and nothing is due")
    func clockBehindIsReported() async throws {
        let (mac, server) = try await enrolledMac()
        try mac.deliver(mac.document([mac.entry()], from: server))
        try await mac.pass()
        mac.clock.withLock { $0 -= ScriptWorkLimitsV1.futureSkewMilliseconds + 1 }
        let status = try await mac.pass()
        #expect(status.waiting == [
            ScriptWorkWaitingV1(entryId: mac.entry().entryId, reason: Vocabulary.waitingReasonClockBehind),
        ])
        #expect(status.lastRefusal == nil)
    }

    @Test("the runner's own files are closed to other accounts")
    func stateFilesAreClosed() async throws {
        let (mac, server) = try await enrolledMac()
        try mac.deliver(mac.document(from: server))
        try await mac.pass()
        func mode(_ name: String) throws -> Int {
            let attributes = try FileManager.default.attributesOfItem(atPath: mac.stateDirectory + name)
            return try #require(attributes[.posixPermissions] as? NSNumber).intValue
        }
        #expect(try mode("") == 0o711)
        #expect(try mode("/trust.v1.json") == 0o600)
        #expect(try mode("/history.v1.json") == 0o600)
        #expect(try mode("/results") == 0o750)
        #expect(try mode("/results/status.v1.json") == 0o640)
    }

    @Test("a state directory that others can write is refused")
    func writableStateDirectoryIsRefused() throws {
        let mac = try ScriptRunnerFixture()
        #expect(mkdir(mac.stateDirectory, 0o700) == 0)
        #expect(chmod(mac.stateDirectory, 0o777) == 0)
        #expect(throws: ScriptRunnerFileError.unsafe) { _ = try ScriptRunnerPass.begin(mac.configuration()) }
    }

    @Test("every mode refuses to start without root", arguments: [[], ["reload"], ["reset-trust"], ["as-user"]])
    func modesRefuseWithoutRoot(arguments: [String]) async {
        guard geteuid() != 0 else { return }
        #expect(await ScriptRunnerMain.run(arguments) == EX_NOPERM)
    }
}

@Suite("script runner reload")
struct ScriptRunnerReloadTests {
    /// A launchd stand-in that keeps the job for a few answers after it was told to stop it.
    private final class Launchd: Sendable {
        struct State { var loaded: Bool; var lingering = 0; var calls: [String] = [] }
        let state: Mutex<State>
        let bootstrapWorks: Bool

        init(loaded: Bool, bootstrapWorks: Bool = true) {
            state = Mutex(State(loaded: loaded))
            self.bootstrapWorks = bootstrapWorks
        }

        func answer(_ arguments: [String]) -> Int32 {
            state.withLock { state in
                if state.calls.last != arguments[0] { state.calls.append(arguments[0]) }
                switch arguments[0] {
                case "print":
                    if state.lingering > 0 {
                        state.lingering -= 1
                        if state.lingering == 0 { state.loaded = false }
                    }
                    return state.loaded ? 0 : 113
                case "bootout":
                    state.lingering = 3
                    return 0
                default:
                    guard bootstrapWorks, !state.loaded else { return 5 }
                    state.loaded = true
                    return 0
                }
            }
        }
    }

    private func reload(_ launchd: Launchd, limitNanoseconds: UInt64 = 10_000_000_000) -> ScriptRunnerReload {
        ScriptRunnerReload(
            label: "test.scripts", propertyListPath: "/nonexistent/test.scripts.plist",
            launchctl: { arguments, _ in launchd.answer(arguments) }, limitNanoseconds: limitNanoseconds
        )
    }

    @Test("an idle job is stopped, let go and started again")
    func reloadsAnIdleJob() throws {
        let mac = try ScriptRunnerFixture()
        let launchd = Launchd(loaded: true)
        let directory = try ScriptRunnerPass.stateDirectory(mac.configuration())
        #expect(reload(launchd).run(in: directory) == EXIT_SUCCESS)
        #expect(launchd.state.withLock { $0.calls } == ["print", "bootout", "print", "bootstrap"])
        #expect(launchd.state.withLock { $0.loaded })
    }

    @Test("a job that is not there yet is started")
    func startsAMissingJob() throws {
        let mac = try ScriptRunnerFixture()
        let launchd = Launchd(loaded: false)
        let directory = try ScriptRunnerPass.stateDirectory(mac.configuration())
        #expect(reload(launchd).run(in: directory) == EXIT_SUCCESS)
        #expect(launchd.state.withLock { $0.calls } == ["print", "bootstrap"])
    }

    @Test("a busy job is left alone")
    func leavesABusyJobAlone() throws {
        let mac = try ScriptRunnerFixture()
        let launchd = Launchd(loaded: true)
        let running = try #require(try ScriptRunnerPass.begin(mac.configuration()))
        let directory = try ScriptRunnerPass.stateDirectory(mac.configuration())
        #expect(withExtendedLifetime(running) { reload(launchd).run(in: directory) } == EX_TEMPFAIL)
        #expect(launchd.state.withLock { $0.calls.isEmpty })
    }

    @Test("a job that will not start again is a failure, not a wait without end")
    func givesUpAtItsLimit() throws {
        let mac = try ScriptRunnerFixture()
        let launchd = Launchd(loaded: true, bootstrapWorks: false)
        let directory = try ScriptRunnerPass.stateDirectory(mac.configuration())
        #expect(reload(launchd, limitNanoseconds: 1_000_000_000).run(in: directory) == EX_SOFTWARE)
    }
}
