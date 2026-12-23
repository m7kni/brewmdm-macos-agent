import BrewMDMProtocol
import Darwin
import Foundation
import Synchronization
import Testing

@testable import BrewMDMScriptRunner

private typealias Vocabulary = ScriptWorkVocabularyV1

@Suite("script runner trust")
struct ScriptRunnerTrustTests {
    @Test("the server's key comes once over TLS from the administrator's address")
    func firstTrustIsFetchedOnce() async throws {
        let mac = try ScriptRunnerFixture()
        let server = FixtureServer()
        mac.trust(server)
        #expect(try await mac.pass().trustState == Vocabulary.trustStateReady)
        #expect(try await mac.pass().trustState == Vocabulary.trustStateReady)
        #expect(mac.requests.withLock { $0 } == [server.address])
    }

    @Test("an answer that names another address makes no record")
    func answerForAnotherAddressIsRefused() async throws {
        let mac = try ScriptRunnerFixture()
        mac.managedAddress.withLock { $0 = "https://mdm.example.test" }
        mac.served.withLock { $0 = FixtureServer(address: "https://other.example.test").root }
        #expect(try await mac.pass().trustState == Vocabulary.trustStateServerNotTrusted)
        #expect(!FileManager.default.fileExists(atPath: mac.record("trust.v1.json")))
    }

    @Test("with no address there is no trust, and a record outlives its address")
    func missingAddress() async throws {
        let mac = try ScriptRunnerFixture()
        #expect(try await mac.pass().trustState == Vocabulary.trustStateServerAddressMissing)
        mac.trust(FixtureServer())
        #expect(try await mac.pass().trustState == Vocabulary.trustStateReady)
        mac.managedAddress.withLock { $0 = nil }
        #expect(try await mac.pass().trustState == Vocabulary.trustStateReady)
    }

    @Test("another address makes a new record and a new history")
    func changedAddressStartsAgain() async throws {
        let mac = try ScriptRunnerFixture()
        let first = FixtureServer()
        mac.trust(first)
        try mac.deliver(mac.document(from: first, issuedAt: mac.now + 60_000))
        try await mac.pass()
        #expect(try mac.history().issuedAtFloor == mac.now + 60_000)

        // The same instance, so only the changed address can be the reason for the new history.
        let second = FixtureServer(address: "https://new.example.test")
        mac.trust(second)
        mac.advance(milliseconds: 1_000)
        try await mac.pass()
        #expect(try mac.history().issuedAtFloor == mac.now)
        try mac.deliver(mac.document(from: first, issuedAt: mac.now + 1_000))
        let status = try await mac.pass()
        #expect(status.trustState == Vocabulary.trustStateServerNotTrusted)
        #expect(status.lastRefusal == Vocabulary.refusalSignatureInvalid)
    }

    @Test("the same address with another key is refused and never pinned again")
    func sameAddressWithAnotherKeyIsRefused() async throws {
        let mac = try ScriptRunnerFixture()
        let server = FixtureServer()
        mac.trust(server)
        try await mac.pass()
        let other = FixtureServer(epoch: server.epoch)
        mac.trust(other)
        try mac.deliver(mac.document(from: other, issuedAt: mac.now + 1_000))
        let status = try await mac.pass()
        #expect(status.trustState == Vocabulary.trustStateServerNotTrusted)
        #expect(status.lastRefusal == Vocabulary.refusalSignatureInvalid)
        #expect(mac.requests.withLock { $0.count } == 1)
    }

    @Test("a pin is the first trust and asks no server")
    func pinIsFirstTrustWithoutNetwork() async throws {
        for place in ["profile", "file"] {
            let mac = try ScriptRunnerFixture()
            let server = FixtureServer()
            if place == "profile" {
                mac.managedPin.withLock { $0 = ScriptRunnerPin.classify(server.pin, forced: true) }
            } else {
                try mac.place(JSONSerialization.data(withJSONObject: server.pin), at: mac.path + "/policy-trust.v1.json")
            }
            try mac.deliver(mac.document(from: server, issuedAt: mac.now + 1_000))
            let status = try await mac.pass()
            #expect(status.trustState == Vocabulary.trustStateReady)
            #expect(status.lastRefusal == nil)
            #expect(status.pinned == (place == "profile"))
            #expect(try mac.history().issuedAtFloor == mac.now + 1_000)
            #expect(mac.requests.withLock { $0.isEmpty })
        }
    }

    @Test("the profile that the server sends is read as it is")
    func serverProfileIsAPin() throws {
        let server = FixtureServer(epoch: 3)
        // The names and types of the settings in the server's trust profile.
        let profile = """
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0"><dict><key>PolicyTrust</key><dict>
        <key>instanceId</key><string>\(server.instanceID)</string>
        <key>keyEpoch</key><integer>3</integer>
        <key>origin</key><string>\(server.address)</string>
        <key>publicKey</key><string>\(server.root.publicKey)</string>
        <key>schemaVersion</key><integer>1</integer>
        </dict></dict></plist>
        """
        let settings = try #require(
            try PropertyListSerialization.propertyList(from: Data(profile.utf8), format: nil) as? [String: Any]
        )
        #expect(ScriptRunnerPin.classify(settings["PolicyTrust"], forced: true) == .pin(server.root))
    }

    @Test("a pin for another server than the configured one holds work")
    func pinForAnotherServerHoldsWork() async throws {
        let mac = try ScriptRunnerFixture()
        let other = FixtureServer(address: "https://other.example.test")
        mac.trust(FixtureServer())
        try await mac.pass()
        mac.managedPin.withLock { $0 = .pin(other.root) }
        try mac.deliver(mac.document(from: other, issuedAt: mac.now + 1_000))
        let status = try await mac.pass()
        #expect(status.trustState == Vocabulary.trustStateServerNotTrusted)
        #expect(status.lastRefusal == Vocabulary.refusalWrongServer)
        #expect(status.pinned == nil)
        #expect(try mac.history().payloadDigest == nil)

        // The control: the address and the pin name the same server.
        mac.managedAddress.withLock { $0 = other.address }
        #expect(try await mac.pass().trustState == Vocabulary.trustStateReady)
        #expect(try mac.history().payloadDigest != nil)
    }

    @Test("the status names the trusted key and says whether a profile set it")
    func statusNamesTheKey() async throws {
        let mac = try ScriptRunnerFixture()
        let server = FixtureServer(epoch: 4)
        func expectKey(pinned: Bool?) async throws {
            let status = try await mac.pass()
            let fingerprint = try EffectivePolicyProtocolV2.keyFingerprint(server.root.publicKey)
            #expect(status.pinned == pinned)
            #expect(status.keyEpoch == (pinned == nil ? nil : 4))
            #expect(status.keyFingerprint == (pinned == nil ? nil : fingerprint))
        }
        try await expectKey(pinned: nil)
        mac.trust(server)
        try await expectKey(pinned: false)
        mac.managedPin.withLock { $0 = .pin(server.root) }
        try await expectKey(pinned: true)
        mac.managedPin.withLock { $0 = .malformed }
        try await expectKey(pinned: nil)
    }

    @Test("a changed pin counts at once, and work under the old key is refused")
    func pinChangeRefusesOldWork() async throws {
        let mac = try ScriptRunnerFixture()
        let old = FixtureServer()
        let new = old.rotated()
        mac.managedPin.withLock { $0 = .pin(old.root) }
        try mac.deliver(mac.document(from: old, issuedAt: mac.now + 1_000))
        #expect(try await mac.pass().lastRefusal == nil)

        mac.managedPin.withLock { $0 = .pin(new.root) }
        try mac.deliver(mac.document(from: old, issuedAt: mac.now + 2_000))
        let status = try await mac.pass()
        #expect(status.trustState == Vocabulary.trustStateServerNotTrusted)
        #expect(status.lastRefusal == Vocabulary.refusalSignatureInvalid)
        #expect(try mac.history().issuedAtFloor == mac.now + 1_000)

        try mac.deliver(mac.document(from: new, issuedAt: mac.now + 2_000))
        #expect(try await mac.pass().trustState == Vocabulary.trustStateReady)
    }

    @Test("the history survives a key change for the same instance, and not one for another")
    func historySurvivesKeyChange() async throws {
        let mac = try ScriptRunnerFixture()
        let old = FixtureServer()
        mac.managedPin.withLock { $0 = .pin(old.root) }
        try mac.deliver(mac.document(from: old, issuedAt: mac.now + 60_000))
        try await mac.pass()
        mac.managedPin.withLock { $0 = .pin(old.rotated().root) }
        try await mac.pass()
        #expect(try mac.history().issuedAtFloor == mac.now + 60_000)

        mac.managedPin.withLock { $0 = .pin(FixtureServer(instanceID: "10000000-0000-4000-8000-000000000002").root) }
        try await mac.pass()
        #expect(try mac.history().issuedAtFloor == mac.now)
    }

    @Test("a runner with no work follows a pin")
    func runnerWithNoWorkMoves() async throws {
        let mac = try ScriptRunnerFixture()
        let old = FixtureServer()
        let new = old.rotated()
        mac.managedPin.withLock { $0 = .pin(old.root) }
        try await mac.pass()
        mac.managedPin.withLock { $0 = .pin(new.root) }
        try await mac.pass()
        let record = try JSONDecoder().decode(
            ScriptRunnerTrustRecord.self,
            from: Data(contentsOf: URL(fileURLWithPath: mac.record("trust.v1.json")))
        )
        #expect(record.root == new.root)
    }

    @Test("a runner that was off while the old key was retired still moves by pin")
    func runnerMovesAfterOldKeyRetired() async throws {
        let mac = try ScriptRunnerFixture()
        let first = FixtureServer()
        mac.trust(first)
        try await mac.pass()
        let third = first.rotated().rotated()
        mac.served.withLock { $0 = nil }
        mac.managedPin.withLock { $0 = .pin(third.root) }
        try mac.deliver(mac.document(from: third, issuedAt: mac.now + 1_000))
        let status = try await mac.pass()
        #expect(status.trustState == Vocabulary.trustStateReady)
        #expect(status.lastRefusal == nil)
    }

    @Test("TLS alone never changes the key, and the runner keeps its key when a pin goes")
    func changeNeedsMoreThanTLS() async throws {
        let mac = try ScriptRunnerFixture()
        let server = FixtureServer()
        mac.trust(server)
        mac.managedPin.withLock { $0 = .pin(server.root) }
        try await mac.pass()
        mac.managedPin.withLock { $0 = .absent }
        mac.trust(server.rotated())
        try mac.deliver(mac.document(from: server, issuedAt: mac.now + 1_000))
        #expect(try await mac.pass().trustState == Vocabulary.trustStateReady)
        #expect(mac.requests.withLock { $0.isEmpty })
    }

    @Test("a pin that cannot be used blocks work and does not fall back", arguments: [
        "missing entry", "extra entry", "key", "address", "epoch as text", "epoch as boolean", "not a dictionary",
    ])
    func badPinDoesNotFallBack(fault: String) async throws {
        let mac = try ScriptRunnerFixture()
        let server = FixtureServer()
        mac.trust(server)
        try await mac.pass()
        var pin = server.pin
        switch fault {
        case "missing entry": pin["origin"] = nil
        case "extra entry": pin["note"] = "x"
        case "key": pin["publicKey"] = "AAAA"
        case "address": pin["origin"] = "http://mdm.example.test"
        case "epoch as text": pin["keyEpoch"] = "1"
        case "epoch as boolean": pin["keyEpoch"] = true
        default: break
        }
        let value: Any = fault == "not a dictionary" ? "pin" : pin
        mac.managedPin.withLock { $0 = ScriptRunnerPin.classify(value, forced: true) }
        try mac.deliver(mac.document(from: server, issuedAt: mac.now + 1_000))
        let status = try await mac.pass()
        #expect(status.trustState == Vocabulary.trustStateServerNotTrusted)
        #expect(status.lastRefusal == Vocabulary.refusalMalformed)
        #expect(try mac.history().issuedAtFloor == ScriptRunnerFixture.start)
    }

    @Test("a preference that is not forced is no pin")
    func ordinaryPreferenceIsIgnored() {
        #expect(ScriptRunnerPin.classify(FixtureServer().pin, forced: false) == .absent)
    }

    @Test("a profile wins over the recovery file")
    func profileWinsOverFile() async throws {
        let mac = try ScriptRunnerFixture()
        let server = FixtureServer()
        let other = FixtureServer(epoch: 2)
        mac.managedPin.withLock { $0 = .pin(server.root) }
        try mac.place(JSONSerialization.data(withJSONObject: other.pin), at: mac.path + "/policy-trust.v1.json")
        try mac.deliver(mac.document(from: server, issuedAt: mac.now + 1_000))
        #expect(try await mac.pass().trustState == Vocabulary.trustStateReady)
    }

    @Test("a recovery file that others could have written is refused", arguments: [0o666, 0o664, 0o600])
    func unsafePinFileIsRefused(mode: Int) async throws {
        let mac = try ScriptRunnerFixture()
        try mac.place(
            JSONSerialization.data(withJSONObject: FixtureServer().pin), at: mac.path + "/policy-trust.v1.json", mode: mode
        )
        #expect(try await mac.pass().lastRefusal == Vocabulary.refusalMalformed)
    }

    @Test("a recovery file owned by another account is refused")
    func pinFileOfAnotherOwnerIsRefused() throws {
        let mac = try ScriptRunnerFixture()
        let path = mac.path + "/policy-trust.v1.json"
        try mac.place(JSONSerialization.data(withJSONObject: FixtureServer().pin), at: path)
        let stranger = ScriptRunnerOwner(userID: geteuid() + 1, groupID: getegid())
        #expect(ScriptRunnerPin.file(path: path, owner: stranger) == .malformed)
        #expect(ScriptRunnerPin.file(path: path, owner: ScriptRunnerFixture.owner) != .malformed)
    }

    @Test("without a pin a planned key change holds scripts, and TLS does not bring the new key")
    func unpinnedKeyChangeHoldsWork() async throws {
        let mac = try ScriptRunnerFixture()
        let old = FixtureServer()
        let new = old.rotated()
        mac.trust(old)
        try await mac.pass()
        mac.trust(new)
        let entry = mac.entry(body: "touch '\(mac.path)/ran'")
        try mac.deliver(mac.document([entry], from: new, issuedAt: mac.now + 1_000))
        let status = try await mac.pass()
        #expect(status.trustState == Vocabulary.trustStateServerNotTrusted)
        #expect(status.lastRefusal == Vocabulary.refusalSignatureInvalid)
        #expect(status.keyEpoch == old.epoch)
        #expect(mac.text("ran") == nil)
        #expect(mac.requests.withLock { $0 } == [old.address])

        // Until then the Mac still trusts the old key, also after the server has retired it.
        try mac.deliver(mac.document(from: old, issuedAt: mac.now + 1_000))
        #expect(try await mac.pass().trustState == Vocabulary.trustStateReady)

        // A pin is one of the two ways on. The other is to forget the server.
        try mac.deliver(mac.document([entry], from: new, issuedAt: mac.now + 2_000))
        mac.managedPin.withLock { $0 = .pin(new.root) }
        #expect(try await mac.pass().trustState == Vocabulary.trustStateReady)
        #expect(mac.text("ran") != nil)
    }

    @Test("the key request follows no redirect")
    func redirectIsRefused() async throws {
        func fetch() async throws -> Data {
            try await ScriptRunnerPolicyRootClient.fetch(
                address: "https://mdm.example.test", protocolClasses: [PolicyRootStub.self]
            )
        }
        // The control: a direct answer arrives.
        #expect(try await fetch() == Data("key".utf8))
        PolicyRootStub.redirects.withLock { $0 = true }
        await #expect(throws: (any Error).self) { try await fetch() }
        #expect(PolicyRootStub.hosts.withLock { $0 } == ["mdm.example.test", "mdm.example.test"])
    }

    @Test("forgetting the server starts a new history and keeps results")
    func resetTrustStartsANewHistory() async throws {
        let mac = try ScriptRunnerFixture()
        let old = FixtureServer()
        mac.trust(old)
        let work = try mac.document(from: old, issuedAt: mac.now + 1_000)
        try mac.deliver(work)
        try await mac.pass()
        let result = mac.stateDirectory + "/results/kept.json"
        try mac.place(Data("{}".utf8), at: result)

        #expect(try ScriptRunnerPass.begin(mac.configuration())?.resetTrust() == .historyRemoved)
        #expect(FileManager.default.fileExists(atPath: result))
        let rebuilt = FixtureServer(epoch: old.epoch)
        mac.trust(rebuilt)
        mac.advance(milliseconds: 5_000)
        let status = try await mac.pass()
        #expect(status.trustState == Vocabulary.trustStateServerNotTrusted)
        #expect(status.lastRefusal == Vocabulary.refusalSignatureInvalid)
        #expect(try mac.history().issuedAtFloor == mac.now)
        try mac.deliver(mac.document(from: rebuilt, issuedAt: mac.now + 1_000))
        #expect(try await mac.pass().trustState == Vocabulary.trustStateReady)
    }

    @Test("forgetting the server works when the history cannot be read now")
    func resetTrustWithoutTheHistory() async throws {
        // Root can read the file whatever its mode.
        guard geteuid() != 0 else { return }
        let (mac, _) = try await ScriptRunnerFixture.enrolled()
        #expect(chmod(mac.record("history.v1.json"), 0) == 0)
        let pass = try #require(try ScriptRunnerPass.begin(mac.configuration()))
        let report = try pass.resetTrust()
        #expect(report == .unusableHistoryRemoved)
        #expect(report.message.contains("could not be used"))
        for name in ["history.v1.json", "trust.v1.json"] {
            #expect(!FileManager.default.fileExists(atPath: mac.record(name)))
        }
    }

    @Test("a record from a newer version stops work", arguments: ["trust.v1.json", "history.v1.json"])
    func unknownStateVersionIsRefused(name: String) async throws {
        let mac = try ScriptRunnerFixture()
        let server = FixtureServer()
        mac.trust(server)
        try await mac.pass()
        let path = mac.record(name)
        try mac.place(Data("{\"schemaVersion\":2}".utf8), at: path)
        try mac.deliver(mac.document(from: server, issuedAt: mac.now + 1_000))
        #expect(try await mac.pass().lastRefusal == Vocabulary.refusalStateVersionUnknown)
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data("{\"schemaVersion\":2}".utf8))
    }

    @Test("a damaged trust record is not replaced from the network")
    func damagedTrustRecordIsRefused() async throws {
        let mac = try ScriptRunnerFixture()
        mac.trust(FixtureServer())
        try await mac.pass()
        try mac.place(Data("{".utf8), at: mac.record("trust.v1.json"))
        #expect(try await mac.pass().trustState == Vocabulary.trustStateServerNotTrusted)
        #expect(mac.requests.withLock { $0.count } == 1)
    }
}

/// Stands in for the server. It can send the first host on to another one, which would answer.
private final class PolicyRootStub: URLProtocol {
    static let redirects = Mutex(false)
    static let hosts = Mutex<[String]>([])

    override static func canInit(with _: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let host = url.host() else { return }
        Self.hosts.withLock { $0.append(host) }
        let isRedirect = host == "mdm.example.test" && Self.redirects.withLock { $0 }
        guard let other = URL(string: "https://other.example.test/agent/v1/policy/root"),
              let response = HTTPURLResponse(
                  url: url, statusCode: isRedirect ? 302 : 200, httpVersion: "HTTP/1.1",
                  headerFields: isRedirect ? ["Location": other.absoluteString] : nil
              )
        else { return }
        if isRedirect {
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: other), redirectResponse: response)
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("key".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
