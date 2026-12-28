import BrewMDMBuild
import BrewMDMDeviceIdentity
import BrewMDMEndpointUpdate
import BrewMDMMacOSProcess
import BrewMDMProtocol
import CryptoKit
import Foundation
import Synchronization
import Testing
import zlib
@testable import BrewMDMDaemon
@testable import BrewMDMEnrollmentTransport
@testable import BrewMDMReportingTransport

/// `Tests/Fixtures/agent-requests.v1.json` lists every request that the agent sends. The server
/// keeps a copy and sends each one to its own routes, so a request that differs from the list is one
/// that nobody has tried on the server. Change the list here first, then copy it to the server.
@Suite("Agent request list", .serialized)
struct AgentRequestListTests {
    @Test("the agent builds exactly the listed requests")
    func requestsMatchTheList() async throws {
        let sender = try AgentRequestSender()
        let entries = try AgentRequestEntry.current()
        // The script runner fetches this one from a process of its own.
        #expect(Set(entries.map(\.name)) == Set(AgentRequestSender.senders.keys).union(["policy-root"]))
        for entry in entries {
            guard let send = AgentRequestSender.senders[entry.name] else { continue }
            for status in entry.success {
                AgentRequestStub.expect(status: status)
                do {
                    try await send(sender, entry)
                } catch where status != 204 {
                    // The stub's answer is empty, so a client that reads one refuses it.
                } catch {
                    Issue.record("\(entry.name): the agent refused the listed success \(status): \(error)")
                }
                let sent = AgentRequestStub.sent()
                #expect(sent.count == 1, "\(entry.name)")
                guard let request = sent.first else { continue }
                try entry.check(request)
            }
        }
    }

    /// The transport test above hands over the listed bytes, so it cannot see a change in what makes them.
    @Test("the agent makes the listed bodies itself")
    func clientsMakeTheListedBodies() async throws {
        let sender = try AgentRequestSender()
        let entries = try AgentRequestEntry.current().filter { $0.body != nil }
        let unnamed = Set(AgentRequestSender.bodySenders.keys).subtracting(entries.map(\.name))
        #expect(unnamed.isEmpty, "not in the list: \(unnamed)")
        for entry in entries {
            guard let send = AgentRequestSender.bodySenders[entry.name] else {
                #expect(entry.bodyNote != nil, "\(entry.name): no client makes this body, and the list does not say why")
                continue
            }
            AgentRequestStub.expect(status: try #require(entry.success.first))
            var failure: (any Error)?
            // Most clients refuse the stub's empty answer, after the request that counts.
            do { try await send(sender, entry) } catch { failure = error }
            guard let request = try entry.find(in: AgentRequestStub.sent()) else {
                Issue.record("\(entry.name): the client sent no such request, \(String(describing: failure))")
                continue
            }
            try entry.check(request)
        }
    }

    @Test("a change to a signature's other members is not normalised away")
    func signatureMembersAreCompared() throws {
        let other = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(repeating: 1, count: 64))
        var names: Set<String> = []
        for entry in try AgentRequestEntry.current() where entry.body != nil {
            let listed = try entry.listedBody()
            guard var signature = listed["signature"] as? [String: Any] else { continue }
            names.insert(entry.name)
            signature["value"] = other
            func matches(_ signature: [String: Any]) -> Bool {
                var sent = listed
                sent["signature"] = signature
                return entry.normalised(sent, as: listed) as NSDictionary == listed as NSDictionary
            }
            #expect(matches(signature), "\(entry.name)")
            for member in signature.keys {
                var dropped = signature
                let value = dropped.removeValue(forKey: member)
                #expect(!matches(dropped), "\(entry.name) without \(member)")
                dropped["renamed"] = value
                #expect(!matches(dropped), "\(entry.name) with \(member) renamed")
            }
        }
        #expect(names == ["log-batch", "version-lock-receipt"])
    }

    @Test("every agent path in the source is in the list")
    func listCoversTheSource() throws {
        let listed = Set(try AgentRequestEntry.current().map(\.path))
        let source = try AgentRequestSource()
        #expect(!source.paths.isEmpty && !source.operationSuffixes.isEmpty)
        for path in source.paths where !listed.contains(where: { AgentRequestEntry.matches($0, path) }) {
            Issue.record("\(path) is not in the list")
        }
        for path in listed where !source.paths.contains(where: { AgentRequestEntry.matches($0, path) }) {
            Issue.record("\(path) is in the list, and no source names it")
        }
        for suffix in source.operationSuffixes {
            #expect(listed.contains("/agent/v1/operations/{operationId}/\(suffix)"))
        }
    }
}

struct AgentRequestEntry: Decodable {
    let name: String
    let agents: [String]
    let method: String
    let path: String
    let query: String?
    let auth: String
    let idempotencyKey: Bool?
    let contentType: String?
    let contentEncoding: String?
    let definitionReader: String?
    let body: String?
    /// Why no client on this Mac makes the body, or which part of it the test makes itself.
    let bodyNote: String?
    let lastRelease: String?
    let success: [Int]

    var data: Data { Data((body ?? "").utf8) }

    static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// What this version of the agent sends.
    static func current() throws -> [Self] {
        struct List: Decodable { let requests: [AgentRequestEntry] }
        let data = try Data(contentsOf: root.appendingPathComponent("Tests/Fixtures/agent-requests.v1.json"))
        return try JSONDecoder().decode(List.self, from: data).requests
            .filter { $0.agents.contains("macos") && $0.lastRelease == nil }
    }

    /// `{parameter}` in the list and `\(value)` in the source each stand for one part of a path.
    static func matches(_ one: String, _ other: String) -> Bool {
        let one = one.split(separator: "/"), other = other.split(separator: "/")
        func open(_ part: Substring) -> Bool { part.hasPrefix("{") || part.hasPrefix("\\(") }
        return one.count == other.count && zip(one, other).allSatisfy { $0 == $1 || open($0) || open($1) }
    }

    func member(_ key: String) throws -> String {
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return try #require(object?[key] as? String)
    }

    func parameter(_ key: String) throws -> String {
        var components = URLComponents()
        components.query = query
        return try #require(components.queryItems?.first { $0.name == key }?.value)
    }

    /// One path can take several kinds of message, and the message names its kind.
    func find(in sent: [AgentRequestStub.Request]) throws -> AgentRequestStub.Request? {
        func kind(_ body: Data) -> String? {
            let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
            return (object?["messageType"] ?? object?["schemaId"]) as? String
        }
        let sent = sent.filter { $0.method == method && Self.matches(path, $0.path) }
        return sent.last { kind($0.body) == kind(data) } ?? sent.last
    }

    func check(_ request: AgentRequestStub.Request) throws {
        #expect(request.method == method, "\(name)")
        #expect(Self.matches(path, request.path), "\(name) went to \(request.path)")
        #expect(request.query == query, "\(name)")
        #expect(request.headers["content-type"] == contentType, "\(name)")
        #expect(request.headers["content-encoding"] == contentEncoding, "\(name)")
        #expect(request.headers["brewmdm-definition-reader"] == definitionReader, "\(name)")
        #expect((request.headers["idempotency-key"] != nil) == (idempotencyKey ?? false), "\(name)")
        let authorization = request.headers["authorization"]
        switch auth {
        case "claim":
            #expect(authorization?.hasPrefix("BrewMDM-Claim ") == true, "\(name)")
            #expect(request.headers["brewmdm-claim-id"] != nil, "\(name)")
        case "session":
            #expect(authorization?.hasPrefix("Bearer ") == true, "\(name)")
        default:
            #expect(authorization == nil, "\(name)")
        }
        guard body != nil else {
            #expect(request.body.isEmpty, "\(name)")
            return
        }
        // The order of the members does not matter.
        let bytes = request.body.starts(with: [0x1F, 0x8B]) ? try Self.gunzip(request.body) : request.body
        let sent = try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let signature = (sent["signature"] as? [String: Any])?["value"] ?? sent["signature"]
        if let signature = signature as? String {
            _ = try DeviceAuthenticationProtocolV2.decodeCanonicalBase64URL(signature, expectedByteCount: 64)
        }
        let listed = try listedBody()
        #expect(normalised(sent, as: listed) as NSDictionary == listed as NSDictionary, "\(name)")
    }

    func listedBody() throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    /// `sent`, with the listed text in the few places that differ on each run or in each build.
    func normalised(_ sent: [String: Any], as listed: [String: Any]) -> [String: Any] {
        var places: [(path: [String], only: String?)] = [
            // No two signatures are equal. The other members of a signature are compared.
            (["signature"], nil), (["signature", "value"], nil),
            // Each build names its own kind, and the tests run in both.
            (["endpointUpdateVariant"], BrewMDMAgentBuild.variant.endpointUpdateVariant.rawValue),
        ]
        // The log stream names each batch itself. Nothing else in the batch depends on the name.
        if name == "log-batch" { places.append((["batchId"], nil)) }
        // The list shows the production build. A test build also sends its own product name, and
        // digests of bodies that name its kind.
        if BrewMDMAgentBuild.variant != .production, name == "claim-proof" {
            places.append((["bodyDigest"], nil))
        }
        if BrewMDMAgentBuild.variant != .production, name == "log-batch" {
            places.append((["uncompressedPayloadSha256"], nil))
            places.append((
                ["resourceLogs", "0", "resource", "attributes", "1", "value", "stringValue"],
                BrewMDMAgentBuild.variant.productIdentifierPrefix))
        }
        let result = places.reduce(sent as Any) { Self.take($1.path[...], only: $1.only, $0, from: listed) }
        return result as? [String: Any] ?? sent
    }

    /// Takes one listed string, only where both sides have a string in the same place, so a member
    /// that is added, dropped, renamed or changes its type still differs.
    private static func take(_ path: ArraySlice<String>, only: String?, _ sent: Any, from listed: Any) -> Any {
        guard let key = path.first else {
            guard let text = sent as? String, listed is String, only == nil || text == only else { return sent }
            return listed
        }
        let rest = path.dropFirst()
        if var object = sent as? [String: Any], let other = listed as? [String: Any],
           let one = object[key], let two = other[key] {
            object[key] = take(rest, only: only, one, from: two)
            return object
        }
        if var array = sent as? [Any], let other = listed as? [Any], let index = Int(key),
           array.indices.contains(index), other.indices.contains(index) {
            array[index] = take(rest, only: only, array[index], from: other[index])
            return array
        }
        return sent
    }

    private static func gunzip(_ data: Data) throws -> Data {
        var stream = z_stream()
        try #require(inflateInit2_(&stream, MAX_WBITS + 16, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK)
        defer { inflateEnd(&stream) }
        // Far more than one batch of a few records needs.
        var output = Data(count: 1 << 20)
        var input = data
        let status = input.withUnsafeMutableBytes { source in
            output.withUnsafeMutableBytes { destination in
                stream.next_in = source.bindMemory(to: Bytef.self).baseAddress
                stream.avail_in = uInt(source.count)
                stream.next_out = destination.bindMemory(to: Bytef.self).baseAddress
                stream.avail_out = uInt(destination.count)
                return inflate(&stream, Z_FINISH)
            }
        }
        try #require(status == Z_STREAM_END)
        return output.prefix(Int(stream.total_out))
    }
}

/// The paths written in the agent's source.
private struct AgentRequestSource {
    var paths: Set<String> = []
    var operationSuffixes: Set<String> = []

    init() throws {
        let sources = AgentRequestEntry.root.appendingPathComponent("Sources")
        let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        for case let file as URL in files where file.pathExtension == "swift" {
            let parts = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\"")
            for (index, part) in parts.enumerated() {
                if part.hasPrefix("/agent/v1/") || part.hasPrefix("/api/v1/agent/") {
                    paths.insert(part)
                } else if index > 0, parts[index - 1].hasSuffix("routeSuffix: ") {
                    operationSuffixes.insert(part)
                }
            }
        }
    }
}

/// Sends each listed request through the function that the agent uses for it.
struct AgentRequestSender: Sendable {
    typealias Send = @Sendable (AgentRequestSender, AgentRequestEntry) async throws -> Void

    static let origin = "https://agent.invalid"
    static let identifier = "11111111-1111-4111-8111-111111111111"

    let agent: URLSessionAgentHTTPTransport
    let enrolment: URLSessionEnrollmentHTTPTransport
    let updates: BrewMDMDaemonEndpointUpdateTransport
    let session: DeviceSessionCredential
    let claim: DeviceClaimSecret

    var sessions: any DeviceSessionAcquiring { AgentRequestSessions(credential: session) }
    var delivery: EndpointUpdateDeliveryClient { EndpointUpdateDeliveryClient(transport: updates) }

    init() throws {
        let origin = try #require(URL(string: Self.origin))
        session = try DeviceSessionCredential(bytes: Data(0...31))
        claim = try DeviceClaimSecret(bytes: Data(0...31))
        agent = try URLSessionAgentHTTPTransport(
            baseOrigin: origin,
            protocolClasses: [AgentRequestStub.self],
            webSocketConnectionFactory: { request, _, _ in
                AgentRequestStub.record(request)
                return AgentRequestWebSocket()
            }
        )
        enrolment = try URLSessionEnrollmentHTTPTransport(baseOrigin: origin, protocolClasses: [AgentRequestStub.self])
        updates = try BrewMDMDaemonEndpointUpdateTransport(
            baseOrigin: origin,
            credential: session,
            configureSession: { $0.protocolClasses = [AgentRequestStub.self] }
        )
    }

    static let senders = [enrolmentSenders, reportSenders, consoleSenders, workSenders, updateSenders]
        .reduce(into: [String: Send]()) { all, some in all.merge(some) { first, _ in first } }

    /// The clients that make a body, for the entries that have one.
    static let bodySenders = [
        AgentRequestEnrolment.senders, AgentRequestReports.senders, AgentRequestConsole.senders, AgentRequestWork.senders,
        // These two transports make the whole request, body included.
        updateSenders.filter { $0.key.hasPrefix("brew-configuration-") || $0.key.hasPrefix("agent-update-") }
            .filter { !["agent-update-resolve", "agent-update-package"].contains($0.key) },
        enrolmentSenders.filter { $0.key == "reader-selection" },
    ].reduce(into: [String: Send]()) { all, some in all.merge(some) { first, _ in first } }

    /// The digest that has `byte` in every place.
    static func digest(_ byte: UInt8) -> String {
        DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(repeating: byte, count: 32))
    }

    static func digest(of data: Data) -> String {
        DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(SHA256.hash(data: data)))
    }

    static func withDirectory(_ body: (URL) async throws -> Void) async throws {
        let directory = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appending(path: "brewmdm-agent-requests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        // macOS gives a new directory its parent's group, and `/private/tmp` belongs to another.
        // The log outbox takes only a directory of this process's own group.
        try #require(chown(directory.path, geteuid(), getegid()) == 0)
        try await body(directory)
    }

    private static let enrolmentSenders: [String: Send] = [
        "claim-interactive": { _ = try await $0.enrolment.createClaim(body: $1.data) },
        "claim-preauthorised": { _ = try await $0.enrolment.createClaim(body: $1.data) },
        "reader-selection": { sender, _ in
            _ = try await sender.enrolment.readerSelection(claimID: identifier, claimSecret: sender.claim)
        },
        "claim-challenge": {
            _ = try await $0.enrolment.claimChallenge(body: $1.data, claimID: identifier, claimSecret: $0.claim)
        },
        "claim-challenge-v1": {
            _ = try await $0.enrolment.claimChallenge(body: $1.data, claimID: identifier, claimSecret: $0.claim)
        },
        "claim-proof": {
            _ = try await $0.enrolment.provePreapproval(body: $1.data, claimID: identifier, claimSecret: $0.claim)
        },
        "claim-complete": {
            _ = try await $0.enrolment.completeEnrollment(
                body: $1.data, claimID: identifier, claimSecret: $0.claim, idempotencyKey: identifier)
        },
        "claim-complete-v1": {
            _ = try await $0.enrolment.completeEnrollment(
                body: $1.data, claimID: identifier, claimSecret: $0.claim, idempotencyKey: identifier)
        },
        "session-challenge": { _ = try await $0.agent.challenge(body: $1.data) },
        "session": { _ = try await $0.agent.session(body: $1.data, idempotencyKey: identifier) },
    ]

    private static let reportSenders: [String: Send] = [
        "homebrew-inventory": { _ = try await $0.agent.inventory(body: $1.data, credential: $0.session) },
        "device-facts": { _ = try await $0.agent.deviceFacts(body: $1.data, credential: $0.session) },
        "dependency-edges": { _ = try await $0.agent.dependencyEdges(body: $1.data, credential: $0.session) },
        "custom-attribute-definitions": { sender, _ in
            _ = try await sender.agent.customAttributeDefinitions(credential: sender.session)
        },
        "custom-attribute-values": { _ = try await $0.agent.customAttributeValues(body: $1.data, credential: $0.session) },
        "runtime-surface-status": { _ = try await $0.agent.runtimeSurfaceStatus(body: $1.data, credential: $0.session) },
        "tap-trust-report": { _ = try await $0.agent.tapTrustApplicationReport(body: $1.data, credential: $0.session) },
        "app-reporting-scope": {
            _ = try await $0.agent.appReportingScope(after: $1.parameter("after"), credential: $0.session)
        },
        "pending-app-receipt": {
            _ = try await $0.agent.pendingAppObservationReceipt(body: $1.data, credential: $0.session)
        },
        "patcher-progress-receipt": {
            _ = try await $0.agent.patcherProgressObservationReceipt(body: $1.data, credential: $0.session)
        },
        "patcher-progress-v1": {
            _ = try await $0.agent.patcherProgressObservationReceipt(body: $1.data, credential: $0.session)
        },
        "definition-file-scope": {
            _ = try await $0.agent.definitionFileScope(after: $1.parameter("after"), credential: $0.session)
        },
        "definition-file-receipt": { _ = try await $0.agent.definitionFileReceipt(body: $1.data, credential: $0.session) },
        "log-stream-configuration": { sender, _ in
            _ = try await sender.agent.endpointLogStreamConfiguration(credential: sender.session)
        },
        "log-batch": { _ = try await $0.agent.endpointLogBatch(body: $1.data, credential: $0.session) },
        "containment-report": { _ = try await $0.agent.containment(body: $1.data, credential: $0.session) },
        "command-analytics": { _ = try await $0.agent.commandAnalytics(body: $1.data, credential: $0.session) },
        "command-analytics-user-origin": {
            _ = try await $0.agent.userOriginCommandAnalytics(body: $1.data, credential: $0.session)
        },
        "command-analytics-user-origin-status": {
            _ = try await $0.agent.userOriginCommandAnalyticsStatus(body: $1.data, credential: $0.session)
        },
        "upgrade-safety-status": { _ = try await $0.agent.reportUpgradeSafetyStatus($1.data, credential: $0.session) },
        "candidate-licence-evidence": {
            try await $0.agent.reportInstallCandidateLicenceEvidence($1.data, credential: $0.session)
        },
    ]

    private static let consoleSenders: [String: Send] = [
        "setup-progress": { sender, _ in _ = try await sender.agent.setupProgress(credential: sender.session) },
        "policy-trust-bootstrap": { sender, _ in
            _ = try await sender.agent.policyTrustBootstrap(credential: sender.session)
        },
        "policy-effective": { sender, _ in _ = try await sender.agent.effectivePolicy(credential: sender.session) },
        "policy-acknowledgement": {
            _ = try await $0.agent.policyApplicationAcknowledgement(
                body: $1.data, deliveryID: nil, credential: $0.session)
        },
        "version-lock-receipt": {
            _ = try await $0.agent.versionLockApplicationReceipt(body: $1.data, credential: $0.session)
        },
        "catalogue-query": { _ = try await $0.agent.catalogue(body: $1.data, credential: $0.session) },
        "catalogue-request": {
            _ = try await $0.agent.catalogueRequest(
                body: $1.data, idempotencyKey: identifier, credential: $0.session)
        },
        "catalogue-self-install": {
            _ = try await $0.agent.catalogueSelfInstall(
                body: $1.data, idempotencyKey: identifier, credential: $0.session)
        },
        "managed-items-query": { _ = try await $0.agent.managedCatalogueQuery(body: $1.data, credential: $0.session) },
        "managed-items-query-store-apps": {
            _ = try await $0.agent.managedCatalogueQuery(body: $1.data, credential: $0.session)
        },
        "managed-items-query-packages": {
            _ = try await $0.agent.managedCatalogueQuery(body: $1.data, credential: $0.session)
        },
        "managed-items-request": {
            _ = try await $0.agent.managedCatalogueRequest(
                body: $1.data, idempotencyKey: identifier, credential: $0.session)
        },
        "managed-items-store-request": {
            _ = try await $0.agent.managedCatalogueRequest(
                body: $1.data, idempotencyKey: identifier, credential: $0.session)
        },
        "pending-native-updates": { sender, _ in
            _ = try await sender.agent.pendingNativeUpdates(credential: sender.session)
        },
        "notices-query": { _ = try await $0.agent.companionNotices(body: $1.data, credential: $0.session) },
        "notices-receipt": { _ = try await $0.agent.companionNoticeReceipt(body: $1.data, credential: $0.session) },
    ]

    private static let workSenders: [String: Send] = [
        "script-readiness": {
            _ = try await $0.agent.sendScriptReadiness(
                body: $1.data, bodyLimit: 4096, origin: origin, credential: $0.session)
        },
        "script-result": {
            try await $0.agent.submitScriptResult(
                $1.data, origin: origin, runID: $1.member("runId"), bodyLimit: 65_536, credential: $0.session)
        },
        "script-work": { sender, _ in _ = try await sender.agent.scriptWork(after: 0, credential: sender.session) },
        "script-run": { _ = try await $0.agent.scriptRun($1.data, credential: $0.session) },
        "script-runner-status": { _ = try await $0.agent.scriptRunnerStatus($1.data, credential: $0.session) },
        "operation-poll": { sender, _ in
            _ = try await sender.agent.longPollOperationOffer(credential: sender.session)
        },
        "operation-stream": { sender, _ in
            _ = try await sender.agent.webSocketOperationOffer(credential: sender.session)
        },
        "operation-acknowledgement": { _ = try await $0.agent.acknowledgeOperation(body: $1.data, credential: $0.session) },
        "operation-start": { _ = try await $0.agent.startOperation(body: $1.data, credential: $0.session) },
        "operation-output-chunk": {
            _ = try await $0.agent.sendOperationOutputChunk(body: $1.data, credential: $0.session)
        },
        "operation-result": { _ = try await $0.agent.sendOperationResult(body: $1.data, credential: $0.session) },
        "operation-failure": { _ = try await $0.agent.sendOperationFailure(body: $1.data, credential: $0.session) },
        "command-offer": { sender, _ in _ = try await sender.agent.commandOffer(credential: sender.session) },
        "command-result": { _ = try await $0.agent.sendCommandResult(body: $1.data, credential: $0.session) },
        "command-output-chunk": { _ = try await $0.agent.sendCommandOutputChunk(body: $1.data, credential: $0.session) },
        "command-failure": { _ = try await $0.agent.sendCommandFailure(body: $1.data, credential: $0.session) },
        "endpoint-secret-delivery": {
            _ = try await $0.agent.endpointSecretDelivery(
                operationID: $1.parameter("operationId"),
                deliveryAttemptID: $1.parameter("deliveryAttemptId"),
                offerDigest: $1.parameter("offerDigest"),
                credential: $0.session
            )
        },
        "endpoint-secret-receipt": { _ = try await $0.agent.endpointSecretReceipt($1.data, credential: $0.session) },
        "mirror-assignment": { sender, _ in _ = try await sender.agent.mirrorAssignment(credential: sender.session) },
        "mirror-assignment-report": {
            try await $0.agent.mirrorAssignmentEvent($1.data, receipt: false, credential: $0.session)
        },
        "mirror-assignment-receipt": {
            try await $0.agent.mirrorAssignmentEvent($1.data, receipt: true, credential: $0.session)
        },
        "mirror-artefact-offer": { _ = try await $0.agent.mirrorArtefactOffer($1.data, credential: $0.session) },
        "mirror-artefact-admission": { _ = try await $0.agent.mirrorArtefactAdmission($1.data, credential: $0.session) },
    ]

    private static let updateSenders: [String: Send] = [
        "diagnostics-configuration": { sender, _ in _ = try await sender.updates.diagnosticsConfiguration() },
        "brew-configuration": { sender, _ in _ = try await sender.updates.brewConfiguration() },
        "brew-configuration-acknowledgement": {
            try await $0.updates.acknowledgeBrewConfiguration(revision: 0, digest: $1.member("digest"))
        },
        "brew-configuration-report": {
            try await $0.updates.reportEffectiveBrewConfiguration(HomebrewConfigurationCodec.decode($1.data))
        },
        "agent-update-resolve": { sender, _ in _ = try await sender.delivery.resolve() },
        "agent-update-package": { sender, _ in
            // The downloader builds this path. The source check covers it.
            _ = try await sender.updates.get(path: "/agent/v1/endpoint-update/packages/\(identifier)")
        },
        "agent-update-stage": { try await $0.delivery.reportStaged(manifestID: $1.member("manifestId")) },
        "agent-update-refusal": {
            try await $0.delivery.reportRefusal(
                manifestID: $1.member("manifestId"), stage: .admission, cause: .signatureMismatch)
        },
        "agent-update-outcome": {
            try await $0.delivery.reportTerminalOutcome(
                manifestID: $1.member("manifestId"), outcome: .applied, failure: nil)
        },
    ]
}

private struct AgentRequestSessions: DeviceSessionAcquiring {
    let credential: DeviceSessionCredential
    func acquireSession() async throws -> DeviceSessionCredential { credential }
}

private struct AgentRequestWebSocket: AgentWebSocketConnection {
    func receive() async throws -> URLSessionWebSocketTask.Message { throw AgentWebSocketConnectionError.invalidResponse }
    func close(with _: URLSessionWebSocketTask.CloseCode, cancelPendingTasks _: Bool) {}
}

/// Records each request. The answer is empty unless the test gave one for the path.
final class AgentRequestStub: URLProtocol {
    struct Request: Sendable {
        let method: String
        let path: String
        let query: String?
        let headers: [String: String]
        let body: Data
    }

    /// The members of a 200 answer, or nil for a 204.
    typealias Answer = @Sendable (Request) throws -> [String: Any]?

    private struct State {
        var status = 200
        var sent: [Request] = []
        var answers: [String: (status: Int, make: Answer)] = [:]
    }

    private static let state = Mutex(State())

    static func expect(status: Int) { state.withLock { $0 = State(status: status) } }
    static func sent() -> [Request] { state.withLock { $0.sent } }

    static func answer(_ path: String, status: Int = 200, _ make: @escaping Answer) {
        state.withLock { $0.answers[path] = (status, make) }
    }

    static func answer(_ path: String, with json: String) {
        answer(path) { _ in try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] }
    }

    @discardableResult
    static func record(_ request: URLRequest) -> Request {
        var headers: [String: String] = [:]
        for (name, value) in request.allHTTPHeaderFields ?? [:] { headers[name.lowercased()] = value }
        let record = Request(
            method: request.httpMethod ?? "",
            path: request.url?.path(percentEncoded: true) ?? "",
            query: request.url?.query(percentEncoded: true),
            headers: headers,
            body: body(of: request)
        )
        state.withLock { $0.sent.append(record) }
        return record
    }

    /// URLSession hands a body to a URLProtocol as a stream.
    private static func body(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var body = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 {
            body.append(contentsOf: buffer.prefix(count))
        }
        return body
    }

    override static func canInit(with _: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let sent = Self.record(request)
        let answer: (status: Int, make: Answer)?
        var status: Int
        (status, answer) = Self.state.withLock { ($0.status, $0.answers[sent.path]) }
        var headers = ["Cache-Control": "no-store"]
        var body = Data()
        do {
            if let answer {
                let object = try answer.make(sent)
                status = object == nil ? 204 : answer.status
                if let object {
                    body = try JSONSerialization.data(withJSONObject: object, options: .withoutEscapingSlashes)
                    headers["Content-Type"] = "application/json"
                }
            }
        } catch {
            status = 500
        }
        guard let url = request.url, let response = HTTPURLResponse(
            url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers
        ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !body.isEmpty { client?.urlProtocol(self, didLoad: body) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
