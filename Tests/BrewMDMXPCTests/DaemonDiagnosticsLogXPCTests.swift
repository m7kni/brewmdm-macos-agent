import BrewMDMBuild
import BrewMDMProtocol
import Foundation
import Testing

@testable import BrewMDMXPC

@Suite("daemon status XPC diagnostics log excerpt")
struct DaemonDiagnosticsLogXPCTests {
    private static let limit = BrewMDMDaemonDiagnosticsLogLimits.maximumExcerptUTF8Bytes

    @Test("Known fields cannot carry arbitrary log values")
    func privateLogValues() {
        let raw = """
        event=operation-terminal cause=/Users/example/Documents stage=private.example.invalid disposition=opaqueValue
        event=daemon-started protocol-revision=internal.example.invalid agent-version=/Users/example/app
        event=session-retry-scheduled cause=http-503 stage=session
        event=self-install-request-failed cause=session-unavailable
        """
        #expect(BrewMDMDiagnosticsLogRedaction.redacted(raw) == """
        event=operation-terminal
        event=daemon-started
        event=session-retry-scheduled cause=http-503 stage=session
        event=self-install-request-failed cause=session-unavailable
        """)
    }

    @Test("redaction keeps only the closed log vocabulary")
    func redactionKeepsClosedVocabulary() {
        let raw = """
        2026-08-25 10:00:00.000 Df brewmdmd[1] event=policy-converged secret=token user=alice
        2026-08-25 10:00:01.000 Df brewmdmd[1] event=daemon-started protocol-revision=abc stage=a/b
        2026-08-25 10:00:02.000 Df brewmdmd[1] event=not-a-known-event cause=x
        2026-08-25 10:00:03.000 Df brewmdmd[1] free text without an event
        2026-08-25 10:00:04.000 Df brewmdmd[1] event=operation-started cause=bad%value cause=ok
        """
        #expect(
            BrewMDMDiagnosticsLogRedaction.redacted(raw) == [
                "event=policy-converged",
                "event=daemon-started protocol-revision=abc",
                "event=operation-started",
            ].joined(separator: "\n")
        )
    }

    @Test("an excerpt is refused one byte over the bound and accepted at the bound")
    func excerptByteBound() throws {
        let line = "event=daemon-started"
        let head = Array(repeating: line, count: 3_119).joined(separator: "\n")
        let atBound = head + "\n" + line + " stage=assessment"
        #expect(atBound.utf8.count == Self.limit)
        let excerpt = try BrewMDMDaemonDiagnosticsLogExcerpt(level: .debug, text: atBound)
        #expect(excerpt.text == atBound)

        let overBound = atBound + "a"
        #expect(overBound.utf8.count == Self.limit + 1)
        #expect(throws: BrewMDMDaemonDiagnosticsLogError.oversize) {
            try BrewMDMDaemonDiagnosticsLogExcerpt(level: .debug, text: overBound)
        }
    }

    @Test("an excerpt that redaction would still change is refused")
    func excerptMustBeRedacted() {
        #expect(throws: BrewMDMDaemonDiagnosticsLogError.notRedacted) {
            try BrewMDMDaemonDiagnosticsLogExcerpt(
                level: .info,
                text: "event=daemon-started secret=token"
            )
        }
        #expect(throws: BrewMDMDaemonDiagnosticsLogError.notRedacted) {
            try BrewMDMDaemonDiagnosticsLogExcerpt(level: .info, text: "free text")
        }
    }

    @Test("the request asks for the excerpt only when told to, and refuses any other encoding")
    func requestFlagIsStrict() throws {
        let plain = try roundTrip(BrewMDMDaemonStatusXPCRequest(requestIdentifier: UUID()))
        #expect(plain?.includeDiagnosticsLog == false)

        let identifier = UUID()
        let asking = try roundTrip(
            BrewMDMDaemonStatusXPCRequest(
                requestIdentifier: identifier,
                includeDiagnosticsLog: true
            )
        )
        #expect(asking?.requestIdentifier == identifier)
        #expect(asking?.includeDiagnosticsLog == true)

        #expect(try decodeRawRequest(flag: NSString(string: "true")) == nil)
        #expect(try decodeRawRequest(flag: NSNumber(value: false)) == nil)
        #expect(try decodeRawRequest(flag: NSNumber(value: 7)) == nil)
        #expect(try decodeRawRequest(flag: NSNumber(value: true))?.includeDiagnosticsLog == true)
    }

    @Test("Script activity and the running daemon version survive a status round trip")
    func activityRoundTrip() throws {
        var snapshot = BrewMDMDaemonStatusSnapshot(state: .enrolled)
        snapshot.scriptRunning = true
        snapshot.daemonVersion = "0.3.64-wave.37"
        let wire = BrewMDMDaemonStatusXPCReply(requestIdentifier: UUID(), snapshot: snapshot)
        let decoded = try roundTrip(wire)
        #expect(decoded?.reply.snapshot.scriptRunning == true)
        #expect(decoded?.reply.snapshot.daemonVersion == snapshot.daemonVersion)
    }

    @Test("the reply carries the excerpt with its level through secure coding")
    func replyRoundTripsExcerpt() throws {
        let identifier = UUID()
        let excerpt = try BrewMDMDaemonDiagnosticsLogExcerpt(
            level: .debug,
            text: "event=policy-converged\nevent=daemon-started protocol-revision=abc"
        )
        let decoded = try roundTrip(
            BrewMDMDaemonStatusXPCReply(
                requestIdentifier: identifier,
                snapshot: BrewMDMDaemonStatusSnapshot(state: .enrolled),
                diagnosticsLog: excerpt,
                appliedPolicyRevision: 42
            )
        )
        #expect(decoded?.requestIdentifier == identifier)
        #expect(decoded?.diagnosticsLog == excerpt)
        #expect(decoded?.reply.appliedPolicyRevision == 42)

        let without = try roundTrip(
            BrewMDMDaemonStatusXPCReply(
                requestIdentifier: identifier,
                snapshot: BrewMDMDaemonStatusSnapshot(state: .enrolled)
            )
        )
        #expect(without?.diagnosticsLog == nil)
        #expect(without?.reply.appliedPolicyRevision == nil)
    }

    @Test("a revision is optional and an encoded revision must be canonical unsigned decimal")
    func replyRequiresCanonicalRevision() throws {
        let decodedLegacy = try decodeRawReply(level: "info", text: "event=daemon-started")
        let legacy = try #require(decodedLegacy)
        #expect(legacy.appliedPolicyRevision == nil)
        #expect(legacy.diagnosticsLog?.text == "event=daemon-started")

        let decodedRevisionOnly = try decodeRawReply(level: nil, text: nil, revision: "0")
        let revisionOnly = try #require(decodedRevisionOnly)
        #expect(revisionOnly.appliedPolicyRevision == 0)
        #expect(revisionOnly.diagnosticsLog == nil)

        for malformed in ["", "+7", "07", "-1", "７", "7\nextra", "18446744073709551616"] {
            #expect(try decodeRawReply(level: "info", text: "event=daemon-started", revision: malformed) == nil)
        }
    }

    @Test("a reply with a malformed, oversize or unredacted excerpt is refused whole")
    func replyRefusesBadExcerpt() throws {
        #expect(try decodeRawReply(level: "info", text: "event=daemon-started") != nil)
        #expect(try decodeRawReply(level: "info", text: nil) == nil)
        #expect(try decodeRawReply(level: nil, text: "event=daemon-started") == nil)
        #expect(try decodeRawReply(level: "trace", text: "event=daemon-started") == nil)
        #expect(try decodeRawReply(level: "info", text: "event=daemon-started secret=token") == nil)
        let oversize = String(repeating: "event=daemon-started\n", count: 4_000)
        #expect(oversize.utf8.count > Self.limit)
        #expect(try decodeRawReply(level: "info", text: oversize) == nil)
        #expect(try decodeRawReply(levelObject: NSNumber(value: 1), text: "event=daemon-started") == nil)
    }

    @Test("the status poll never reads logs and a log request reaches the provider once")
    func serviceReadsLogsOnlyWhenAsked() async throws {
        let excerpt = try BrewMDMDaemonDiagnosticsLogExcerpt(
            level: .info,
            text: "event=daemon-started"
        )
        let provider = CountingDiagnosticsLogProvider(excerpt)
        let service = BrewMDMDaemonStatusService(
            provider: FixedStatusProvider(),
            diagnosticsLog: provider
        )

        let poll = await statusReply(from: service, request: .init(requestIdentifier: UUID()))
        #expect(poll.diagnosticsLog == nil)
        #expect(provider.calls == 0)

        let identifier = UUID()
        let asked = await statusReply(
            from: service,
            request: .init(requestIdentifier: identifier, includeDiagnosticsLog: true)
        )
        #expect(asked.requestIdentifier == identifier)
        #expect(asked.diagnosticsLog == excerpt)
        #expect(provider.calls == 1)
    }

    @Test("plain status does not read the revision and diagnostics can return it without logs")
    func serviceReadsRevisionOnlyForDiagnostics() async {
        let revision = RevisionSourceFixture()
        let service = BrewMDMDaemonStatusService(
            provider: FixedStatusProvider(),
            diagnosticsPolicyRevision: { revision.read() },
            readPolicyState: { .notAssigned }
        )

        let poll = await statusReply(from: service, request: .init(requestIdentifier: UUID()))
        #expect(poll.appliedPolicyRevision == nil)
        #expect(poll.policyState == nil)
        #expect(revision.calls == 0)

        let diagnostics = await statusReply(
            from: service,
            request: .init(requestIdentifier: UUID(), includeDiagnosticsLog: true)
        )
        #expect(diagnostics.appliedPolicyRevision == 42)
        #expect(diagnostics.policyState == .notAssigned)
        #expect(diagnostics.diagnosticsLog == nil)
        #expect(revision.calls == 1)
    }

    @Test("a daemon without a log provider still answers the status request")
    func serviceWithoutProviderOmitsExcerpt() async {
        let service = BrewMDMDaemonStatusService(provider: FixedStatusProvider())
        let reply = await statusReply(
            from: service,
            request: .init(requestIdentifier: UUID(), includeDiagnosticsLog: true)
        )
        #expect(reply.snapshot.state == .enrolled)
        #expect(reply.diagnosticsLog == nil)
    }

    @Test("the client side refuses a reply that is for another request or has no excerpt")
    func validatorFailsClosed() throws {
        let identifier = UUID()
        let snapshot = BrewMDMDaemonStatusSnapshot(state: .enrolled)
        let excerpt = try BrewMDMDaemonDiagnosticsLogExcerpt(level: .error, text: "")
        let good = BrewMDMDaemonStatusReply(
            requestIdentifier: identifier,
            snapshot: snapshot,
            diagnosticsLog: excerpt
        )
        #expect(try BrewMDMDaemonDiagnosticsLogReplyValidator.validate(good, for: identifier) == excerpt)
        #expect(throws: BrewMDMDaemonStatusClientError.replyMismatch) {
            try BrewMDMDaemonDiagnosticsLogReplyValidator.validate(good, for: UUID())
        }
        #expect(throws: BrewMDMDaemonStatusClientError.invalidReply) {
            try BrewMDMDaemonDiagnosticsLogReplyValidator.validate(
                BrewMDMDaemonStatusReply(requestIdentifier: identifier, snapshot: snapshot),
                for: identifier
            )
        }
    }

    @Test("the production status client can be asked for the excerpt")
    func productionClientConformsToLogRequesting() throws {
        let client: any BrewMDMDaemonStatusRequesting = BrewMDMDaemonStatusClient(
            machServiceName: try BrewMDMDaemonStatusMachServiceName("uk.brewmdm.test.daemon.status"),
            daemonIdentity: try BrewMDMCodeSigningIdentity(
                teamIdentifier: "ABCDE12345",
                bundleIdentifier: "uk.brewmdm.test"
            )
        )
        #expect(client is any BrewMDMDaemonDiagnosticsLogRequesting)
    }
}

private func roundTrip<T: NSObject & NSSecureCoding>(_ value: T) throws -> T? {
    let data = try NSKeyedArchiver.archivedData(withRootObject: value, requiringSecureCoding: true)
    return try NSKeyedUnarchiver.unarchivedObject(ofClass: T.self, from: data)
}

private func decodeRawRequest(flag: NSObject) throws -> BrewMDMDaemonStatusXPCRequest? {
    let archiver = NSKeyedArchiver(requiringSecureCoding: true)
    archiver.encode(UUID() as NSUUID, forKey: "requestIdentifier")
    archiver.encode(flag, forKey: "includeDiagnosticsLog")
    archiver.finishEncoding()
    let unarchiver = try NSKeyedUnarchiver(forReadingFrom: archiver.encodedData)
    defer { unarchiver.finishDecoding() }
    return BrewMDMDaemonStatusXPCRequest(coder: unarchiver)
}

private func decodeRawReply(
    level: String?,
    text: String?,
    revision: String? = nil
) throws -> BrewMDMDaemonStatusXPCReply? {
    try decodeRawReply(level.map { NSString(string: $0) }, text: text, revision: revision)
}

private func decodeRawReply(
    levelObject: NSObject,
    text: String?
) throws -> BrewMDMDaemonStatusXPCReply? {
    try decodeRawReply(levelObject, text: text)
}

private func decodeRawReply(
    _ level: NSObject?,
    text: String?,
    revision: String? = nil
) throws -> BrewMDMDaemonStatusXPCReply? {
    let archiver = NSKeyedArchiver(requiringSecureCoding: true)
    archiver.encode(UUID() as NSUUID, forKey: "requestIdentifier")
    archiver.encode(BrewMDMAgentBuild.variant.rawValue as NSString, forKey: "buildVariant")
    archiver.encode(BrewMDMDaemonStatusState.enrolled.rawValue as NSString, forKey: "state")
    archiver.encode(BrewMDMDaemonComplianceState.notEvaluated.rawValue as NSString, forKey: "compliance")
    archiver.encode(0, forKey: "operationHistory.count")
    archiver.encode(0, forKey: "installedVersions.count")
    archiver.encode(
        BrewMDMDaemonEndpointLogStreamState.disabled.rawValue as NSString,
        forKey: "endpointLogStream.state"
    )
    archiver.encode(
        EndpointLogDeliveryHealthStateV1.healthy.rawValue as NSString,
        forKey: "endpointLogStream.deliveryHealth"
    )
    archiver.encode("0" as NSString, forKey: "endpointLogStream.lastAcknowledgedSequence")
    if let level { archiver.encode(level, forKey: "diagnosticsLog.level") }
    if let text { archiver.encode(text as NSString, forKey: "diagnosticsLog.text") }
    if let revision { archiver.encode(revision as NSString, forKey: "diagnostics.appliedPolicyRevision") }
    archiver.finishEncoding()
    let unarchiver = try NSKeyedUnarchiver(forReadingFrom: archiver.encodedData)
    defer { unarchiver.finishDecoding() }
    return BrewMDMDaemonStatusXPCReply(coder: unarchiver)
}

private struct FixedStatusProvider: BrewMDMDaemonStatusProviding {
    func daemonStatus() -> BrewMDMDaemonStatusSnapshot {
        BrewMDMDaemonStatusSnapshot(state: .enrolled)
    }
}

private final class CountingDiagnosticsLogProvider: BrewMDMDaemonDiagnosticsLogProviding,
    @unchecked Sendable
{
    private let lock = NSLock()
    private var count = 0
    private let excerpt: BrewMDMDaemonDiagnosticsLogExcerpt

    init(_ excerpt: BrewMDMDaemonDiagnosticsLogExcerpt) {
        self.excerpt = excerpt
    }

    var calls: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func diagnosticsLog() -> BrewMDMDaemonDiagnosticsLogExcerpt? {
        lock.lock()
        count += 1
        lock.unlock()
        return excerpt
    }
}

private final class RevisionSourceFixture: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var calls: Int { lock.withLock { count } }

    func read() -> UInt64 {
        lock.withLock { count += 1 }
        return 42
    }
}

private struct StatusReplyValue: Sendable {
    let requestIdentifier: UUID
    let snapshot: BrewMDMDaemonStatusSnapshot
    let diagnosticsLog: BrewMDMDaemonDiagnosticsLogExcerpt?
    let appliedPolicyRevision: UInt64?
    let policyState: BrewMDMDaemonPolicyState?
}

private func statusReply(
    from service: BrewMDMDaemonStatusService,
    request: BrewMDMDaemonStatusXPCRequest
) async -> StatusReplyValue {
    await withCheckedContinuation { continuation in
        service.status(request) { reply in
            continuation.resume(returning: StatusReplyValue(
                requestIdentifier: reply.requestIdentifier,
                snapshot: reply.snapshot,
                diagnosticsLog: reply.diagnosticsLog,
                appliedPolicyRevision: reply.appliedPolicyRevision,
                policyState: reply.policyState
            ))
        }
    }
}
