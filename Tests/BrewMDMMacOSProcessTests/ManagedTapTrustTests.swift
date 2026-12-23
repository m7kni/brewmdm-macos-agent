import BrewMDMPolicy
import BrewMDMProtocol
import CryptoKit
import Darwin
import Foundation
import Synchronization
import Testing

@testable import BrewMDMMacOSProcess

@Suite("managed tap trust")
struct ManagedTapTrustTests {
    static let tools = tap("acme/tools", "https://github.com/acme/homebrew-tools")
    static let vault = tap("acme/vault", "https://git.example.com/Acme/vault.git")
    static let vaultReference = "https://git.example.com/acme/vault.git"

    static func tap(_ identity: String, _ remote: String) -> TapTrustEntryV1 {
        TapTrustEntryV1(identity: identity, remote: remote, sources: ["allowed-policy"])
    }

    @Test("signed taps are trusted by remote, read back, and left alone until something changes")
    func appliesAndSettles() async throws {
        let mac = try TrustMac()
        #expect(await mac.reconcile([Self.tools, Self.vault]) == .verified(["acme/tools", "acme/vault"]))
        #expect(try mac.trusted() == ["acme/tools", Self.vaultReference])
        #expect(mac.brew.calls == ["list", "trust \(Self.tools.remote) \(Self.vault.remote)", "list"])

        #expect(await mac.reconcile([Self.tools, Self.vault]) == .verified(["acme/tools", "acme/vault"]))
        #expect(mac.brew.calls.count == 3, "an unchanged store must not start Homebrew")

        // Someone emptied the store: the changed file is noticed and repaired.
        try mac.write([:])
        #expect(await mac.reconcile([Self.tools, Self.vault]) == .verified(["acme/tools", "acme/vault"]))
        #expect(try mac.trusted() == ["acme/tools", Self.vaultReference])
    }

    @Test("a tap that leaves the policy, or a policy without taps, withdraws only what BrewMDM added")
    func withdrawsOnlyItsOwn() async throws {
        let mac = try TrustMac()
        try mac.write(["trustedtaps": ["other/kept", "acme/tools"]])
        #expect(await mac.reconcile([Self.tools, Self.vault]) == .verified(["acme/tools", "acme/vault"]))
        #expect(await mac.reconcile([Self.tools]) == .verified(["acme/tools"]))
        #expect(try mac.trusted() == ["acme/tools", "other/kept"])

        // acme/tools was there before BrewMDM asked for it, so it stays.
        #expect(await mac.reconcile([]) == .verified([]))
        #expect(try mac.trusted() == ["acme/tools", "other/kept"])
        #expect(try mac.store.load() == nil)
        #expect(mac.brew.calls.filter { $0.hasPrefix("untrust") } == ["untrust \(Self.vault.remote)"])
    }

    @Test("a tap installed from another remote is withheld, and loses trust if it moves later")
    func withholdsAnotherRemote() async throws {
        let mac = try TrustMac()
        try mac.install("acme/tools", remote: "https://github.com/evil/homebrew-tools")
        #expect(await mac.reconcile([Self.tools]) == .verified([]))
        #expect(try mac.trusted().isEmpty)

        try mac.install("acme/tools", remote: "git@github.com:Acme/homebrew-tools.git")
        #expect(await mac.reconcile([Self.tools]) == .verified(["acme/tools"]))

        try mac.install("acme/tools", remote: "https://github.com/evil/homebrew-tools")
        #expect(mac.launchReferences([Self.tools]).isEmpty)
        #expect(await mac.reconcile([Self.tools]) == .verified([]))
        #expect(try mac.trusted().isEmpty)
    }

    // Homebrew reads acme/homebrew-vault and acme/vault as one tap, and keeps it
    // in this folder for either name. The policy signs only the short name.
    @Test("a signed short name covers the tap Homebrew installed under either name")
    func findsTapUnderEitherName() async throws {
        let mac = try TrustMac()
        let git = mac.taps + "/acme/homebrew-vault/.git"
        try FileManager.default.createDirectory(atPath: git, withIntermediateDirectories: true)
        func setRemote(_ remote: String) throws {
            try Data("[remote \"origin\"]\n\turl = \(remote)\n".utf8).write(to: URL(filePath: git + "/config"))
        }

        try setRemote("https://git.example.com/other/vault.git")
        #expect(await mac.reconcile([Self.vault]) == .verified([]))

        try setRemote(Self.vault.remote)
        #expect(await mac.reconcile([Self.vault]) == .verified(["acme/vault"]))
        #expect(mac.launchReferences([Self.vault]) == [Self.vaultReference])
    }

    @Test("a remote that names a different tap is withheld")
    func withholdsMismatchedIdentity() async throws {
        let mac = try TrustMac()
        let renamed = Self.tap("acme/tools", "https://github.com/other/homebrew-things")
        #expect(await mac.reconcile([renamed]) == .verified([]))
        #expect(mac.brew.calls.isEmpty)
    }

    @Test("a Mac without managed taps takes no lock and starts no process")
    func idleWithoutTaps() async throws {
        let mac = try TrustMac()
        #expect(await mac.reconcile([]) == .verified([]))
        #expect(mac.gate.acquisitions == 0)
        #expect(mac.brew.calls.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: mac.directory).isEmpty)
    }

    @Test("a busy lock defers, and a failed command is reported as unavailable and tried again")
    func defersAndRecovers() async throws {
        let mac = try TrustMac()
        mac.gate.setBusy(true)
        #expect(await mac.reconcile([Self.tools]) == .deferred)
        #expect(mac.brew.calls.isEmpty)
        mac.gate.setBusy(false)

        mac.brew.fail("trust")
        #expect(await mac.reconcile([Self.tools]) == .unavailable)
        #expect(mac.launchReferences([Self.tools]).isEmpty, "a tap that was never applied must not launch")
        mac.brew.fail(nil)
        #expect(await mac.reconcile([Self.tools]) == .verified(["acme/tools"]))

        mac.brew.fail("untrust")
        #expect(await mac.reconcile([]) == .unavailable)
        #expect(try mac.trusted() == ["acme/tools"])
        #expect(mac.launchReferences([Self.tools]).isEmpty)
        mac.brew.fail(nil)
        #expect(await mac.reconcile([]) == .verified([]))
        #expect(try mac.trusted().isEmpty)
    }

    @Test("withdrawal stops rather than remove a package entry somebody else added")
    func keepsForeignPackageEntries() async throws {
        let mac = try TrustMac()
        #expect(await mac.reconcile([Self.tools]) == .verified(["acme/tools"]))
        try mac.write(["trustedtaps": ["acme/tools"], "trustedformulae": ["acme/tools/wrench"]])
        #expect(await mac.reconcile([]) == .unavailable)
        #expect(!mac.brew.calls.contains { $0.hasPrefix("untrust") })
    }

    @Test("a command may trust only taps that are applied and still in the accepted policy")
    func launchFollowsPolicy() async throws {
        let mac = try TrustMac()
        _ = await mac.reconcile([Self.tools, Self.vault])
        #expect(mac.launchReferences([Self.tools, Self.vault]) == ["acme/tools", Self.vaultReference])
        #expect(mac.launchReferences([Self.vault]) == [Self.vaultReference])
        #expect(mac.launchReferences([]).isEmpty)
        #expect(mac.launchReferences(nil).isEmpty)
        #expect(mac.launchReferences([Self.tap("acme/vault", "https://git.example.com/acme/other.git")]).isEmpty)
    }

    // Until a refresh succeeds, the accepted policy is still that of the earlier enrolment.
    @Test("a new enrolment does not trust the taps of the earlier one", arguments: ["instance", "device"])
    func newEnrolmentWithdrawsEarlierTaps(_ changed: String) async throws {
        let mac = try TrustMac()
        _ = await mac.reconcile([Self.tools])
        let earlier = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", new = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
        let policyStore = try InMemoryPolicyTrustStore(initialState: pinnedState(instance: earlier, device: earlier))

        try await mac.store.withdrawEarlierEnrolment(
            policyStore: policyStore, authority: enrolment(instance: earlier, device: earlier)
        )
        #expect(mac.launchReferences([Self.tools]) == ["acme/tools"])

        try await mac.store.withdrawEarlierEnrolment(policyStore: policyStore, authority: enrolment(
            instance: changed == "instance" ? new : earlier, device: changed == "device" ? new : earlier
        ))
        #expect(mac.launchReferences([Self.tools]).isEmpty)

        // The record of what BrewMDM added stays, so the next policy keeps or removes it.
        #expect(try mac.store.load()?.added.map(\.reference) == ["acme/tools"])
        #expect(await mac.reconcile([Self.tools]) == .verified(["acme/tools"]))
        #expect(mac.launchReferences([Self.tools]) == ["acme/tools"])
    }

    // Nothing is written here: an earlier enrolment's policy and applied taps are both still stored.
    @Test("a launch takes taps only from the policy of the current enrolment", arguments: ["instance", "device"])
    func launchFollowsTheEnrolment(_ changed: String) async throws {
        let mac = try TrustMac()
        _ = await mac.reconcile([Self.tools])
        let earlier = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", new = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
        let policy = try PolicyFile()
        try await policy.store(SignedTapPolicy.state(instance: earlier, device: earlier))
        let current = enrolment(instance: earlier, device: earlier)
        let later = enrolment(instance: changed == "instance" ? new : earlier, device: changed == "device" ? new : earlier)

        #expect(mac.launchReferences(policy, enrolment: current) == ["acme/tools"])
        #expect(mac.launchReferences(policy, enrolment: later).isEmpty)
        #expect(mac.launchReferences(policy, enrolment: nil).isEmpty, "no enrolment is known yet")

        // Neither a full disk nor a policy record that cannot be read changes the answer.
        try #require(chmod(mac.directory, 0o500) == 0)
        #expect(mac.launchReferences(policy, enrolment: later).isEmpty)
        try #require(chmod(mac.directory, 0o700) == 0)
        try #require(chmod(policy.path, 0o644) == 0)
        #expect(mac.launchReferences(policy, enrolment: current).isEmpty)
        #expect(mac.launchReferences(policy, enrolment: later).isEmpty)
        try #require(chmod(policy.path, 0o600) == 0)
        #expect(mac.launchReferences(policy, enrolment: later).isEmpty)

        // The first policy of the new enrolment gives the trust back.
        try await policy.store(SignedTapPolicy.state(
            instance: changed == "instance" ? new : earlier, device: changed == "device" ? new : earlier
        ))
        #expect(mac.launchReferences(policy, enrolment: later) == ["acme/tools"])
    }

    @Test("references follow Homebrew's own naming", arguments: [
        ("https://github.com/Acme/homebrew-Tools", "acme/tools"),
        ("https://github.com/acme/homebrew-tools.git", "acme/tools"),
        ("https://github.com/acme/homebrew-tools/", "acme/tools"),
        ("https://github.com/acme/tools", "https://github.com/acme/tools"),
        ("https://gitlab.com/acme/homebrew-tools.git", "https://gitlab.com/acme/homebrew-tools"),
        ("https://git.example.com/acme/tools.git", "https://git.example.com/acme/tools.git"),
    ])
    func references(_ remote: String, _ reference: String) {
        #expect(HomebrewTapReference.reference(forRemote: remote) == reference)
    }

    @Test("a Git configuration that could hide another remote is not believed", arguments: [
        ("[remote \"origin\"]\n\turl = https://a.example/x\n\tfetch = +refs/*", "https://a.example/x"),
        ("[remote \"other\"]\n\turl = https://a.example/x", nil),
        ("[remote \"origin\"]\n\turl = https://a.example/x\n\turl = https://b.example/x", nil),
        ("[remote \"origin\"]\n\turl = https://a.example/x\n[include]\n\tpath = other", nil),
        ("[url \"https://b.example/\"]\n\tinsteadOf = https://a.example/\n[remote \"origin\"]\n\turl = https://a.example/x", nil),
        ("[remote \"origin\"] url = https://a.example/x", nil),
        ("", nil),
    ] as [(String, String?)])
    func originParsing(_ configuration: String, _ expected: String?) {
        #expect(HomebrewInstalledTapRemoteReader.origin(in: configuration) == expected)
    }

    @Test("trust commands have fixed arguments and use only BrewMDM's configuration home")
    func fixedArguments() async throws {
        #expect(try HomebrewProcessSpecification(tapTrust: true, remotes: [Self.tools.remote]).arguments
            == ["trust", "--tap", Self.tools.remote])
        #expect(try HomebrewProcessSpecification(tapTrust: false, remotes: [Self.vault.remote]).arguments
            == ["untrust", "--tap", Self.vault.remote])
        for refused in [[], ["--formula"], ["acme/tools"], ["http://git.example.com/a"], ["https://git.example.com:8443/a"]] {
            #expect(throws: HomebrewMutationProcessError.invalidTarget) {
                try HomebrewProcessSpecification(tapTrust: true, remotes: refused)
            }
        }

        let parent = try privateDirectory()
        defer { try? FileManager.default.removeItem(atPath: parent) }
        let executor = TrustRecordingExecutor(
            stdout: Data(#"{"taps":["acme/tools"],"formulae":[],"casks":[],"commands":[]}"#.utf8)
        )
        let commands = MacOSHomebrewTapTrustCommands(
            configurationHome: "/private/var/db/brewmdm/homebrew-trust",
            runner: MacOSHomebrewProcessRunner(
                executor: executor, makePackageExecutionHome: { try HomebrewPackageExecutionHome(parentPath: parent) }
            )
        )
        #expect(try await commands.listing().taps == ["acme/tools"])
        try await commands.trust(remotes: [Self.tools.remote])
        #expect(await executor.arguments == [["trust", "--json=v1"], ["trust", "--tap", Self.tools.remote]])
        for environment in await executor.environments {
            #expect(environment["XDG_CONFIG_HOME"] == "/private/var/db/brewmdm/homebrew-trust")
            #expect(environment["HOMEBREW_USER_CONFIG_HOME"] == "/private/var/db/brewmdm/homebrew-trust")
            #expect(environment["HOME"]?.hasPrefix(parent + "/") == true)
        }
    }

    @Test("a package home starts with exactly the managed taps, refuses a changed store and cleans up")
    func seededHome() throws {
        let parent = try privateDirectory()
        defer { try? FileManager.default.removeItem(atPath: parent) }
        var home: HomebrewPackageExecutionHome? = try HomebrewPackageExecutionHome(
            parentPath: parent, trustedTaps: ["acme/tools"]
        )
        let store = try #require(home).path + "/homebrew/trust.json"
        #expect(try JSONDecoder().decode([String: [String]].self, from: Data(contentsOf: URL(filePath: store)))
            == ["trustedtaps": ["acme/tools"]])
        try home?.validateImmediatelyBeforeSpawn()
        try home?.validateImmediatelyBeforeSpawn()

        let handle = try FileHandle(forWritingTo: URL(filePath: store))
        try handle.write(contentsOf: Data(#"{"trustedtaps":["evil/tools"]}"#.utf8))
        try handle.close()
        #expect(throws: MacOSHomebrewProcessError.launchFailed) { try home?.validateImmediatelyBeforeSpawn() }

        #expect(FileManager.default.createFile(atPath: store + ".lock", contents: nil))
        home = nil
        #expect(try FileManager.default.contentsOfDirectory(atPath: parent).isEmpty)
    }
}

private func pinnedState(instance: String, device: String) throws -> VerifiedPolicyState {
    let root = EffectivePolicyProtocolV2.encodeCanonicalBase64URL(P256.Signing.PrivateKey().publicKey.x963Representation)
    return try VerifiedPolicyStateCodec.makeTrustOnly(pinnedTrust: PolicyPinnedTrustV2(
        instanceId: instance, deviceId: device, policyKeyEpoch: 1, policyRootPublicKey: root,
        policyRootFingerprint: EffectivePolicyProtocolV2.keyFingerprint(root)
    ))
}

private func enrolment(instance: String, device: String) -> PolicyBootstrapAuthority {
    PolicyBootstrapAuthority(
        instanceId: instance, deviceId: device, activeDeviceKeyFingerprint: "synthetic", deviceAuthorityVersion: 1,
        canonicalOrigin: "https://control.brewmdm.example", expectedPolicyKeyEpoch: 1
    )
}

private func privateDirectory() throws -> String {
    let path = "/private/tmp/brewmdm-tap-trust-\(UUID().uuidString)"
    try FileManager.default.createDirectory(
        atPath: path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
    )
    return path
}

/// The production policy store in a folder of the test account.
private final class PolicyFile: Sendable {
    private let directory: String
    let trustStore: DarwinAtomicPolicyTrustStore
    var path: String { directory + "/policy-trust-state.v2" }

    init() throws {
        directory = try privateDirectory()
        guard chown(directory, geteuid(), getegid()) == 0 else { throw CocoaError(.fileWriteNoPermission) }
        trustStore = DarwinAtomicPolicyTrustStore(
            testDirectory: directory, expectedOwnerID: geteuid(), expectedGroupID: getegid()
        )
    }

    deinit { try? FileManager.default.removeItem(atPath: directory) }

    func store(_ state: VerifiedPolicyState) async throws {
        try await trustStore.transaction { _ in .replace(state, ()) }
    }
}

/// A policy that trusts acme/tools, signed with a key made for the test.
private enum SignedTapPolicy {
    static func state(instance: String, device: String) throws -> VerifiedPolicyState {
        let key = P256.Signing.PrivateKey()
        let root = encoded(key.publicKey.x963Representation)
        var policy = try JSONDecoder().decode(EffectivePolicyEnvelopeV12.self, from: Data("""
        {"schemaId":"urn:brewmdm:protocol:effective-policy:v12","protocolVersion":12,
         "instanceId":"\(instance)","deviceId":"\(device)",
         "baselineRevision":11,"effectiveRevision":14,"signingKeyEpoch":1,"issuedAt":1785753600,
         "canonicalPayloadSha256":"","canonicalPayloadLength":0,"signatures":[],
         "payload":{"schemaRevision":"brewmdm.effective-policy/v12",
           "formulae":{"admission":"open","allowed":[],"required":[],"prohibited":[]},
           "casks":{"admission":"open","allowed":[],"required":[],"prohibited":[]},
           "versionLockProjection":"none","tapTrust":[
             {"identity":"acme/tools","remote":"https://github.com/acme/homebrew-tools","sources":["allowed-policy"]}]}}
        """.utf8))
        let payload = try EffectivePolicyProtocolV12.canonicalPayload(policy.payload)
        policy.canonicalPayloadLength = UInt64(payload.count)
        policy.canonicalPayloadSha256 = encoded(Data(SHA256.hash(data: payload)))
        let input = try EffectivePolicyProtocolV12.signingInput(policy, capabilities: CombinedPolicyV12.readerSet)
        policy.signatures = [EffectivePolicySignatureV2(
            epoch: 1, signature: try DeviceAuthenticationProtocolV1.normalizeP1363Signature(
                encoded(key.signature(for: input).rawRepresentation)
            )
        )]
        let bytes = try EffectivePolicyProtocolV12.encode(policy, capabilities: CombinedPolicyV12.readerSet)
        return try VerifiedPolicyStateCodec.makeLastKnownGood(
            pinnedTrust: PolicyPinnedTrustV2(
                instanceId: instance, deviceId: device, policyKeyEpoch: 1, policyRootPublicKey: root,
                policyRootFingerprint: EffectivePolicyProtocolV2.keyFingerprint(root)
            ),
            candidate: TolerantEffectivePolicyEnvelope.decode(bytes)
        )
    }

    private static func encoded(_ data: Data) -> String { EffectivePolicyProtocolV2.encodeCanonicalBase64URL(data) }
}

/// A Mac's state on disk: BrewMDM's record, Homebrew's store and installed taps.
private final class TrustMac: Sendable {
    let directory: String
    let taps: String
    let store: ManagedTapTrustStore
    let brew: FakeTrustCommands
    let gate = TrustGate()

    init() throws {
        directory = try privateDirectory()
        taps = try privateDirectory()
        store = ManagedTapTrustStore(directory: directory)
        brew = FakeTrustCommands(file: directory + "/homebrew-trust/homebrew/trust.json")
    }

    deinit {
        try? FileManager.default.removeItem(atPath: directory)
        try? FileManager.default.removeItem(atPath: taps)
    }

    private var eligibility: ManagedTapEligibility {
        ManagedTapEligibility(installedRemote: { [taps] in
            HomebrewInstalledTapRemoteReader(tapsDirectory: taps).remote(ofTap: $0)
        })
    }

    func reconcile(_ entries: [TapTrustEntryV1]) async -> ManagedTapTrustOutcome {
        await ManagedTapTrustReconciler(store: store, commands: brew, eligibility: eligibility, gate: gate)
            .reconcile(entries)
    }

    func launchReferences(_ accepted: [TapTrustEntryV1]?) -> [String] {
        ManagedTapTrustLaunchReader(store: store, eligibility: eligibility, acceptedTaps: { accepted }).references()
    }

    func launchReferences(_ policy: PolicyFile, enrolment: PolicyBootstrapAuthority?) -> [String] {
        ManagedTapTrustLaunchReader(store: store, eligibility: eligibility, acceptedTaps: {
            try ManagedTapTrustLaunchReader.acceptedTaps(in: policy.trustStore.currentRecord(), enrolment: enrolment)
        }).references()
    }

    func install(_ identity: String, remote: String) throws {
        let parts = identity.split(separator: "/")
        let git = "\(taps)/\(parts[0])/homebrew-\(parts[1])/.git"
        try FileManager.default.createDirectory(atPath: git, withIntermediateDirectories: true)
        try Data("[core]\n\tbare = false\n[remote \"origin\"]\n\turl = \(remote)\n".utf8)
            .write(to: URL(filePath: git + "/config"))
    }

    func write(_ contents: [String: [String]]) throws { try brew.write(contents) }
    func trusted() throws -> [String] { try brew.read()["trustedtaps"] ?? [] }
}

/// Homebrew's documented store behaviour, on a real file. The reference for each
/// remote is written out here, so a wrong one in the agent is not repeated.
private final class FakeTrustCommands: HomebrewTapTrustCommanding {
    private static let references = [
        ManagedTapTrustTests.tools.remote: "acme/tools",
        ManagedTapTrustTests.vault.remote: ManagedTapTrustTests.vaultReference,
    ]
    private let file: String
    private let state = Mutex<(calls: [String], failing: String?)>(([], nil))

    init(file: String) { self.file = file }

    var calls: [String] { state.withLock { $0.calls } }
    func fail(_ command: String?) { state.withLock { $0.failing = command } }

    func read() throws -> [String: [String]] {
        guard let data = FileManager.default.contents(atPath: file) else { return [:] }
        return try JSONDecoder().decode([String: [String]].self, from: data)
    }

    func write(_ contents: [String: [String]]) throws {
        let kept = contents.filter { !$0.value.isEmpty }
        guard !kept.isEmpty else {
            try? FileManager.default.removeItem(atPath: file)
            return
        }
        let parent = URL(filePath: file).deletingLastPathComponent()
        for directory in [parent.deletingLastPathComponent(), parent] {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
        }
        try JSONEncoder().encode(kept.mapValues { $0.sorted() }).write(to: URL(filePath: file))
        guard chmod(file, 0o600) == 0 else { throw MacOSHomebrewProcessError.launchFailed }
    }

    private func call(_ command: String, _ remotes: [String] = []) throws {
        try state.withLock { state in
            state.calls.append(([command] + remotes).joined(separator: " "))
            if state.failing == command { throw MacOSHomebrewProcessError.launchFailed }
        }
    }

    func listing() async throws -> HomebrewTrustListing {
        try call("list")
        let store = try read()
        return HomebrewTrustListing(
            taps: store["trustedtaps"] ?? [], formulae: store["trustedformulae"] ?? [],
            casks: store["trustedcasks"] ?? [], commands: store["trustedcommands"] ?? []
        )
    }

    func trust(remotes: [String]) async throws {
        try call("trust", remotes)
        var store = try read()
        let added = try remotes.map { try #require(Self.references[$0]) }
        store["trustedtaps"] = Array(Set((store["trustedtaps"] ?? []) + added))
        try write(store)
    }

    func untrust(remotes: [String]) async throws {
        try call("untrust", remotes)
        var store = try read()
        for reference in try remotes.map({ try #require(Self.references[$0]) }) {
            store["trustedtaps"]?.removeAll { $0 == reference }
            for key in ["trustedformulae", "trustedcasks", "trustedcommands"] {
                store[key]?.removeAll { $0.hasPrefix(reference + "/") }
            }
        }
        try write(store)
    }
}

private final class TrustGate: HomebrewContainmentInvocationGating {
    private final class Lease: HomebrewContainmentInvocationLease {
        func release() {}
    }

    private let state = Mutex<(busy: Bool, acquisitions: Int)>((false, 0))
    var acquisitions: Int { state.withLock { $0.acquisitions } }
    func setBusy(_ busy: Bool) { state.withLock { $0.busy = busy } }

    func acquire() throws -> any HomebrewContainmentInvocationLease {
        try state.withLock { state in
            if state.busy { throw HomebrewContainmentCoordinatorError.operationInProgress }
            state.acquisitions += 1
        }
        return Lease()
    }
}

private actor TrustRecordingExecutor: HomebrewProcessExecuting {
    private let stdout: Data
    private(set) var arguments: [[String]] = []
    private(set) var environments: [[String: String]] = []

    init(stdout: Data) { self.stdout = stdout }

    func execute(specification: HomebrewProcessSpecification, environment: [String: String]) async throws -> Data {
        arguments.append(specification.arguments)
        environments.append(environment)
        return stdout
    }
}
