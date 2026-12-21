import BrewMDMProtocol
import Foundation
import Testing

@testable import BrewMDMXPC

/// macos-agent #440: a signed-in user's mutating `brew` command reaches the
/// daemon only as a closed, validated request from the signed CLI.
@Suite("managed local Homebrew forwarding contract")
struct LocalHomebrewForwardingTests {
    @Test("requests carry only the closed action set and canonical targets")
    func requestValidation() throws {
        #expect(BrewMDMLocalHomebrewRequest(action: .update)?.target == nil)
        #expect(BrewMDMLocalHomebrewRequest(action: .upgradeAll)?.target == nil)
        let upgrade = try #require(BrewMDMLocalHomebrewRequest(action: .upgrade, operand: "fixture-tool"))
        #expect(upgrade.target == HomebrewPackageReferenceV1(kind: .formula, identity: "homebrew/core/fixture-tool"))
        #expect(upgrade.displayName == "fixture-tool")
        let tapped = try #require(BrewMDMLocalHomebrewRequest(action: .install, operand: "fixture-org/tools/fixture-tool"))
        #expect(tapped.target?.identity == "fixture-org/tools/fixture-tool")
        let cask = try #require(BrewMDMLocalHomebrewRequest(action: .uninstall, operand: "fixture-app", cask: true))
        #expect(cask.target == HomebrewPackageReferenceV1(kind: .cask, identity: "homebrew/cask/fixture-app"))

        let formula = HomebrewPackageReferenceV1(kind: .formula, identity: "homebrew/core/fixture-tool")
        // Cask install stays fail-closed; cask upgrade stays a remote operation.
        #expect(BrewMDMLocalHomebrewRequest(action: .install, operand: "fixture-app", cask: true) == nil)
        #expect(BrewMDMLocalHomebrewRequest(action: .upgrade, operand: "fixture-app", cask: true) == nil)
        #expect(BrewMDMLocalHomebrewRequest(action: .update, target: formula) == nil)
        #expect(BrewMDMLocalHomebrewRequest(action: .upgradeAll, target: formula) == nil)
        #expect(BrewMDMLocalHomebrewRequest(action: .install) == nil)
        for operand in ["", "Fixture-Tool", "fixture tool", "--force", "/tmp/local.rb", "a/b", "fixture-tool\n"] {
            #expect(BrewMDMLocalHomebrewRequest(action: .install, operand: operand) == nil)
        }
        let oversized = String(repeating: "a", count: Int(CommandLimitsV1.packageIdentityUtf8Bytes))
        #expect(BrewMDMLocalHomebrewRequest(action: .install, operand: oversized) == nil)
    }

    @Test("the XPC request round-trips through secure coding and rejects invalid shapes")
    func secureCoding() throws {
        let request = try #require(BrewMDMLocalHomebrewRequest(action: .uninstall, operand: "fixture-app", cask: true))
        let encoded = BrewMDMDaemonLocalHomebrewXPCRequest(requestIdentifier: UUID(), request: request)
        let data = try NSKeyedArchiver.archivedData(withRootObject: encoded, requiringSecureCoding: true)
        let decoded = try #require(try NSKeyedUnarchiver.unarchivedObject(
            ofClass: BrewMDMDaemonLocalHomebrewXPCRequest.self,
            from: data
        ))
        #expect(decoded.requestIdentifier == encoded.requestIdentifier)
        #expect(decoded.request == request)

        // A peer that writes the wire keys directly cannot smuggle a shape the
        // request initialiser refuses: decoding re-validates.
        for (action, kind, identity) in [
            ("install", "cask", "homebrew/cask/fixture-app"),
            ("upgrade", "cask", "homebrew/cask/fixture-app"),
            ("update", "formula", "homebrew/core/fixture-tool"),
            ("install", "formula", "Fixture Tool"),
            ("reinstall", "formula", "homebrew/core/fixture-tool"),
        ] {
            let archiver = NSKeyedArchiver(requiringSecureCoding: true)
            archiver.setClassName(
                NSStringFromClass(BrewMDMDaemonLocalHomebrewXPCRequest.self),
                for: ForgedLocalHomebrewRequest.self
            )
            archiver.encode(
                ForgedLocalHomebrewRequest(action: action, kind: kind, identity: identity),
                forKey: NSKeyedArchiveRootObjectKey
            )
            archiver.finishEncoding()
            let decodedForgery = try? NSKeyedUnarchiver.unarchivedObject(
                ofClass: BrewMDMDaemonLocalHomebrewXPCRequest.self,
                from: archiver.encodedData
            )
            #expect(decodedForgery == nil)
        }
    }

    @Test("only a permitted CLI peer reaches the runner, and the reply carries its outcome")
    func serviceAuthorization() async throws {
        let request = try #require(BrewMDMLocalHomebrewRequest(action: .upgrade, operand: "fixture-tool"))
        let encoded = BrewMDMDaemonLocalHomebrewXPCRequest(requestIdentifier: UUID(), request: request)
        let runner = RecordingLocalHomebrewRunner(outcome: .refusedByPolicy)

        let denied = Self.service(runner: runner, permitted: false)
        let deniedReply = await Self.reply(from: denied, request: encoded)
        #expect(deniedReply.requestIdentifier == encoded.requestIdentifier)
        #expect(deniedReply.outcome == .notPermitted)
        #expect(await runner.requests().isEmpty)

        let permitted = Self.service(runner: runner, permitted: true)
        let permittedReply = await Self.reply(from: permitted, request: encoded)
        #expect(permittedReply.requestIdentifier == encoded.requestIdentifier)
        #expect(permittedReply.outcome == .refusedByPolicy)
        #expect(await runner.requests() == [request])

        // The companion's catalogue authority grants nothing here.
        let companionOnly = BrewMDMDaemonStatusService(
            provider: LocalHomebrewStatusProvider(),
            selfInstallSubmitter: LocalHomebrewUnusedSelfInstallSubmitter(),
            peer: Self.peer,
            permitsSelfInstall: true
        )
        #expect(await Self.reply(from: companionOnly, request: encoded).outcome == .notPermitted)
        #expect(await runner.requests() == [request])
    }

    @Test("only a permitted CLI peer can have a read answered")
    func readAuthorization() async throws {
        let read = try #require(BrewMDMLocalHomebrewRead(verb: .outdated, operands: []))
        let answer = BrewMDMLocalHomebrewReadResult.answered(output: Data("fixture-tool\n".utf8), exitStatus: 0)
        for permitted in [false, true] {
            let service = BrewMDMDaemonStatusService(
                provider: LocalHomebrewStatusProvider(),
                selfInstallSubmitter: LocalHomebrewUnusedSelfInstallSubmitter(),
                catalogueSubmitter: LocalHomebrewUnusedCatalogueSubmitter(),
                peer: Self.peer,
                permitsSelfInstall: true,
                localHomebrewReader: FixedLocalHomebrewReader(result: answer),
                permitsLocalHomebrew: permitted
            )
            let result = await withCheckedContinuation { continuation in
                service.localHomebrewRead(.init(requestIdentifier: UUID(), request: read)) { reply in
                    continuation.resume(returning: reply.result)
                }
            }
            #expect(result == (permitted ? answer : .refused(.notPermitted)))
        }
    }

    @Test("a reply for another request is refused")
    func replyCorrelation() throws {
        let reply = BrewMDMDaemonLocalHomebrewXPCReply(requestIdentifier: UUID(), outcome: .succeeded)
        #expect(throws: BrewMDMDaemonStatusClientError.replyMismatch) {
            try BrewMDMDaemonLocalHomebrewReplyValidator.outcome(reply, for: UUID())
        }
        #expect(try BrewMDMDaemonLocalHomebrewReplyValidator.outcome(reply, for: reply.requestIdentifier) == .succeeded)
    }

    @Test("the claimant is a matching ordinary local account, never root or the service")
    func claimantRules() {
        func claim(uid: UInt32 = 502, session: Int32 = 100_123, cli: Bool = true,
                   returnedUID: UInt32 = 502, name: String = "fixture-user") -> ManagedLocalHomebrewClaimant? {
            let peer = BrewMDMTrustedPeerIdentity(
                effectiveUserIdentifier: uid, effectiveGroupIdentifier: 20,
                processIdentifier: 123, auditSessionIdentifier: session
            )
            return ManagedLocalHomebrewClaimant.resolve(peer: peer, cliAuthorized: cli, serviceUID: 503) {
                #expect($0 == uid)
                return ManagedLocalHomebrewClaimant.Account(uid: returnedUID, shortName: name)
            }
        }
        #expect(claim()?.shortName == "fixture-user")
        #expect(claim(cli: false) == nil)
        #expect(claim(uid: 0, returnedUID: 0) == nil)
        #expect(claim(uid: 499, returnedUID: 499)?.uid == 499)
        #expect(claim(uid: 503, returnedUID: 503) == nil)
        #expect(claim(session: 0)?.auditSessionID == 0)
        #expect(claim(session: -1) == nil)
        #expect(claim(returnedUID: 504) == nil)
        #expect(claim(name: "brewmdm") == nil)
        #expect(claim(name: "not a short name") == nil)
    }

    private static let peer = BrewMDMTrustedPeerIdentity(
        effectiveUserIdentifier: 502,
        effectiveGroupIdentifier: 20,
        processIdentifier: 123,
        auditSessionIdentifier: 77
    )

    private static func service(
        runner: RecordingLocalHomebrewRunner,
        permitted: Bool
    ) -> BrewMDMDaemonStatusService {
        BrewMDMDaemonStatusService(
            provider: LocalHomebrewStatusProvider(),
            selfInstallSubmitter: LocalHomebrewUnusedSelfInstallSubmitter(),
            catalogueSubmitter: LocalHomebrewUnusedCatalogueSubmitter(),
            peer: peer,
            permitsSelfInstall: true,
            localHomebrewRunner: runner,
            permitsLocalHomebrew: permitted
        )
    }

    private static func reply(
        from service: BrewMDMDaemonStatusService,
        request: BrewMDMDaemonLocalHomebrewXPCRequest
    ) async -> LocalHomebrewReplyValue {
        await withCheckedContinuation { continuation in
            service.localHomebrew(request) { reply in
                continuation.resume(returning: LocalHomebrewReplyValue(
                    requestIdentifier: reply.requestIdentifier,
                    outcome: reply.outcome
                ))
            }
        }
    }
}

private struct LocalHomebrewReplyValue: Sendable {
    let requestIdentifier: UUID
    let outcome: BrewMDMLocalHomebrewOutcome
}

// A stable Objective-C name: an NSCoding class needs one, and the archive
// maps it to the request class's name anyway.
@objc(BrewMDMLocalHomebrewForgedRequestFixture)
private final class ForgedLocalHomebrewRequest: NSObject, NSSecureCoding {
    static let supportsSecureCoding = true
    let action: String
    let kind: String
    let identity: String

    init(action: String, kind: String, identity: String) {
        self.action = action
        self.kind = kind
        self.identity = identity
    }

    required init?(coder: NSCoder) {
        return nil
    }

    func encode(with coder: NSCoder) {
        coder.encode(UUID() as NSUUID, forKey: "requestIdentifier")
        coder.encode(action as NSString, forKey: "action")
        coder.encode(kind as NSString, forKey: "packageKind")
        coder.encode(identity as NSString, forKey: "packageIdentity")
    }
}

private actor RecordingLocalHomebrewRunner: BrewMDMDaemonLocalHomebrewRunning {
    private let outcome: BrewMDMLocalHomebrewOutcome
    private var recorded: [BrewMDMLocalHomebrewRequest] = []

    init(outcome: BrewMDMLocalHomebrewOutcome) {
        self.outcome = outcome
    }

    func run(_ request: BrewMDMLocalHomebrewRequest) async -> BrewMDMLocalHomebrewOutcome {
        recorded.append(request)
        return outcome
    }

    func requests() -> [BrewMDMLocalHomebrewRequest] { recorded }
}

private struct FixedLocalHomebrewReader: BrewMDMDaemonLocalHomebrewReading {
    let result: BrewMDMLocalHomebrewReadResult

    func read(_: BrewMDMLocalHomebrewRead) async -> BrewMDMLocalHomebrewReadResult { result }
}

private struct LocalHomebrewStatusProvider: BrewMDMDaemonStatusProviding {
    func daemonStatus() -> BrewMDMDaemonStatusSnapshot {
        BrewMDMDaemonStatusSnapshot(state: .enrolled)
    }
}

private struct LocalHomebrewUnusedSelfInstallSubmitter: BrewMDMDaemonSelfInstallSubmitting {
    func submitSelfInstall(
        _: BrewMDMDaemonSelfInstallSubmission
    ) async -> BrewMDMDaemonSelfInstallResult {
        .unavailable
    }
}

private struct LocalHomebrewUnusedCatalogueSubmitter: BrewMDMDaemonCatalogueSubmitting {
    func catalogue(for _: BrewMDMLocalMacOSUser) async -> BrewMDMDaemonCataloguePayloadResult {
        .denied
    }

    func submitCatalogueRequest(
        _: BrewMDMDaemonCatalogueRequestSubmission
    ) async -> BrewMDMDaemonCataloguePayloadResult {
        .denied
    }
}
