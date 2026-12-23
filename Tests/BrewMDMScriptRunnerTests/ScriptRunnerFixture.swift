import BrewMDMProtocol
import CryptoKit
import Darwin
import Foundation
import Synchronization

@testable import BrewMDMScriptRunner

struct FixtureServer: Sendable {
    let instanceID: String
    let address: String
    let epoch: UInt64
    let key: P256.Signing.PrivateKey

    init(
        instanceID: String = "10000000-0000-4000-8000-000000000001",
        address: String = "https://mdm.example.test",
        epoch: UInt64 = 1,
        key: P256.Signing.PrivateKey = P256.Signing.PrivateKey()
    ) {
        self.instanceID = instanceID
        self.address = address
        self.epoch = epoch
        self.key = key
    }

    var root: PolicyRootV1 {
        PolicyRootV1(
            instanceId: instanceID, origin: address, signingKeyEpoch: epoch,
            publicKey: DeviceAuthenticationProtocolV1.encodeCanonicalBase64URL(key.publicKey.x963Representation)
        )
    }

    /// The five values of a pin, as a profile or the recovery file holds them.
    var pin: [String: Any] {
        [
            "schemaVersion": 1, "instanceId": instanceID, "origin": address,
            "keyEpoch": epoch, "publicKey": root.publicKey,
        ]
    }

    func rotated() -> FixtureServer {
        FixtureServer(instanceID: instanceID, address: address, epoch: epoch + 1)
    }
}

enum FixtureError: Error { case noServer, noTemporaryDirectory }

/// One Mac in a temporary directory. It uses the runner's own files, checks and signatures. Only
/// the owners, the clock, the network answer and the device key are supplied.
final class ScriptRunnerFixture: Sendable {
    static let start: UInt64 = 1_798_000_000_000
    static let owner = ScriptRunnerOwner(userID: geteuid(), groupID: getegid())

    let path: String
    let deviceKey = P256.Signing.PrivateKey()
    let clock = Mutex(ScriptRunnerFixture.start)
    let served = Mutex<PolicyRootV1?>(nil)
    let requests = Mutex<[String]>([])
    let managedPin = Mutex(ScriptRunnerPinReading.absent)
    let managedAddress = Mutex<String?>(nil)
    let deviceKeyIsAvailable = Mutex(true)
    let bootSession = Mutex("this start")
    let signedInUser = Mutex<ScriptRunnerUser?>(nil)
    /// What the second half leaves in its mark. Empty: the script began. Nil: there is no mark.
    let userScriptMark = Mutex<String?>("")

    init() throws {
        // The runner refuses a path with a symbolic link in it, and the temporary directory has one.
        guard let temporary = Darwin.realpath(NSTemporaryDirectory(), nil) else {
            throw FixtureError.noTemporaryDirectory
        }
        defer { free(temporary) }
        path = String(cString: temporary) + "/script-runner-" + UUID().uuidString.lowercased()
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
    }

    deinit {
        try? FileManager.default.removeItem(atPath: path)
    }

    var workFile: String { path + "/script-work.v1.json" }
    var stateDirectory: String { path + "/state" }

    /// Where the job keeps a record of its own.
    func record(_ name: String) -> String { stateDirectory + "/records/" + name }

    func configuration() -> ScriptRunnerConfiguration {
        ScriptRunnerConfiguration(
            stateDirectory: stateDirectory,
            workFile: workFile,
            pinFile: path + "/policy-trust.v1.json",
            enrollmentFile: path + "/enrollment.v1.json",
            root: Self.owner,
            serviceAccount: Self.owner,
            runnerVersion: "1.2.3-test",
            managedPin: { [self] in managedPin.withLock { $0 } },
            managedAddress: { [self] in managedAddress.withLock { $0 } },
            fetchPolicyRoot: { [self] address in
                requests.withLock { $0.append(address) }
                guard let root = served.withLock({ $0 }) else { throw FixtureError.noServer }
                return try ScriptRunnerState.encode(root)
            },
            devicePublicKey: { [self] in
                guard deviceKeyIsAvailable.withLock({ $0 }) else { throw FixtureError.noServer }
                return deviceKey.publicKey.x963Representation
            },
            nowMilliseconds: { [self] in clock.withLock { $0 } },
            shellStartupFile: path + "/zshenv",
            pythonSites: { [path = self.path] in [path + "/site-packages"] },
            signedInUser: { [self] in signedInUser.withLock { $0 } },
            // Only root can join a session and change user, so this records what it was given. It ends
            // with a status that the second half uses as well.
            userCommand: { [self] userID, runId in
                let record = """
                cd "$1" || exit 1
                cat > start && chmod 600 start && ps -o command= -p $$ > command
                cd "state/runs/$3" && stat -f '%N %Lp %g' . tmp script start > "$1/files"
                ls -le script > "$1/access"
                [ "$4" = none ] || printf '%s' "$4" > begun
                echo said; exit 71
                """
                let mark = userScriptMark.withLock { $0 } ?? "none"
                return ["/bin/bash", "-c", record, "record", path, String(userID), runId, mark]
            },
            bootSession: bootSession.withLock { $0 },
            shouldStop: { false }
        )
    }

    /// Enrols the Mac with a server, the way an administrator's address and TLS do.
    func trust(_ server: FixtureServer) {
        managedAddress.withLock { $0 = server.address }
        served.withLock { $0 = server.root }
    }

    func advance(milliseconds: UInt64) {
        clock.withLock { $0 += milliseconds }
    }

    var now: UInt64 { clock.withLock { $0 } }

    @discardableResult
    func pass(_ configuration: ScriptRunnerConfiguration? = nil) async throws -> ScriptWorkStatusV1 {
        let pass = try ScriptRunnerPass.begin(configuration ?? self.configuration())
        try await pass?.run()
        return try status()
    }

    func status() throws -> ScriptWorkStatusV1 {
        try ScriptWorkProtocolV1.decodeStatus(Data(contentsOf: URL(fileURLWithPath: stateDirectory + "/results/status.v1.json")))
    }

    func history() throws -> ScriptRunnerHistory {
        try JSONDecoder().decode(
            ScriptRunnerHistory.self, from: Data(contentsOf: URL(fileURLWithPath: record("history.v1.json")))
        )
    }

    /// Every finished result, oldest first.
    func results() throws -> [ScriptWorkRunV1] {
        let directory = stateDirectory + "/results"
        return try FileManager.default.contentsOfDirectory(atPath: directory)
            .filter { $0.hasSuffix(".json") && $0 != "status.v1.json" && !$0.hasPrefix(".") }.sorted()
            .map { try ScriptWorkProtocolV1.decodeRun(Data(contentsOf: URL(fileURLWithPath: directory + "/" + $0))) }
    }

    /// Delivers these entries in a new signed document, starts the job and returns every result.
    @discardableResult
    func run(_ entries: ScriptWorkEntryV1..., from server: FixtureServer) async throws -> [ScriptWorkRunV1] {
        advance(milliseconds: 1_000)
        try deliver(document(entries, from: server))
        try await pass()
        return try results()
    }

    /// A Mac that trusts the server and has started its job once.
    static func enrolled() async throws -> (ScriptRunnerFixture, FixtureServer) {
        let mac = try ScriptRunnerFixture()
        let server = FixtureServer()
        mac.trust(server)
        try await mac.pass()
        return (mac, server)
    }

    /// What scripts wrote to a file in this Mac's directory.
    func text(_ name: String) -> String? {
        try? String(contentsOfFile: path + "/" + name, encoding: .utf8)
    }

    // MARK: - Signed work

    func document(
        _ entries: [ScriptWorkEntryV1] = [], from server: FixtureServer, issuedAt: UInt64? = nil,
        deviceKey: P256.Signing.PrivateKey? = nil
    ) throws -> Data {
        let payload = try ScriptRunnerState.encode(
            self.payload(entries, from: server, issuedAt: issuedAt, deviceKey: deviceKey)
        )
        let signature = try server.key.signature(for: ScriptWorkProtocolV1.signedBytes(payload: payload))
        return try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1,
            "payload": DeviceAuthenticationProtocolV1.encodeCanonicalBase64URL(payload),
            // CryptoKit gives the high form of S about half the time, and the protocol takes only the low one.
            "signature": try DeviceAuthenticationProtocolV1.normalizeP1363Signature(
                DeviceAuthenticationProtocolV1.encodeCanonicalBase64URL(signature.rawRepresentation)
            ),
        ])
    }

    func payload(
        _ entries: [ScriptWorkEntryV1], from server: FixtureServer, issuedAt: UInt64? = nil,
        deviceKey: P256.Signing.PrivateKey? = nil
    ) throws -> ScriptWorkPayloadV1 {
        let issued = issuedAt ?? now
        return ScriptWorkPayloadV1(
            instanceId: server.instanceID, signingKeyEpoch: server.epoch,
            deviceKeySha256: try ScriptWorkProtocolV1.deviceKeySHA256(
                publicKey: DeviceAuthenticationProtocolV1.encodeCanonicalBase64URL(
                    (deviceKey ?? self.deviceKey).publicKey.x963Representation
                )
            ),
            issuedAt: issued, expiresAt: issued + ScriptWorkLimitsV1.lifetimeMilliseconds, entries: entries
        )
    }

    func deliver(_ document: Data) throws {
        try place(document, at: workFile, mode: 0o600)
    }

    func place(_ data: Data, at path: String, mode: Int = 0o644) throws {
        try data.write(to: URL(fileURLWithPath: path), options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
        _ = chown(path, Self.owner.userID, Self.owner.groupID)
    }

    /// An assignment by default. A one-off run names its own request.
    func entry(
        script: String = "20000000-0000-4000-8000-000000000001", request: String? = nil, revision: UInt64 = 1,
        body: String = "exit 0", interpreter: String = "bash", interval: UInt64? = nil,
        parameters: [ScriptWorkParameterV1] = [], runAs: String = ScriptWorkVocabularyV1.runAsRoot,
        notAfter: UInt64? = nil, timeoutMilliseconds: UInt64 = 20_000, outputBytes: UInt64 = 4_096
    ) -> ScriptWorkEntryV1 {
        ScriptWorkEntryV1(
            entryId: request ?? script, scriptId: script, revision: revision,
            purpose: ScriptWorkVocabularyV1.purposeLibrary,
            trigger: request == nil ? ScriptWorkVocabularyV1.triggerAssignment : ScriptWorkVocabularyV1.triggerRunNow,
            runAs: runAs, interpreter: interpreter, body: body, parameters: parameters,
            schedule: ScriptWorkScheduleV1(kind: interval == nil ? "once" : "recurring", intervalSeconds: interval),
            notAfter: notAfter ?? now + 3_600_000,
            timeoutMilliseconds: timeoutMilliseconds, outputBytesPerStream: outputBytes
        )
    }
}
