import BrewMDMBuild
import BrewMDMDeviceIdentity
import BrewMDMProtocol
import BrewMDMReportingTransport
import BrewMDMXPC
import CryptoKit
import Darwin
import Foundation
import Testing
import XCTest

@testable import BrewMDMDaemon
@testable import BrewMDMEnrollmentTransport

private let instanceID = "123e4567-e89b-42d3-a456-426614174000"
private let deviceID = "123e4567-e89b-42d3-a456-426614174002"
private let keyID = "123e4567-e89b-42d3-a456-426614174003"

@Suite("preauthorised lifecycle process recovery")
struct EnrollmentLifecycleProcessTests {
    @Test("real restarts replay exact requests and publish one binding", arguments: [
        "prepare-before-dispatch", "prepare-after-dispatch", "claim-before-dispatch",
        "claim-after-dispatch", "claim-received",
        "proof-before-dispatch", "proof-after-dispatch", "challenge-before-dispatch",
        "challenge-after-dispatch", "completion-before-dispatch", "completion-after-dispatch",
        "approved", "challenge-received", "enrolled", "before-binding", "after-binding",
    ])
    func replayAndBinding(_ point: String) throws {
        let fixture = try LifecycleFiles()
        #expect(try fixture.run(point: point, mode: "success") == 91)
        if ["enrolled", "before-binding", "after-binding"].contains(point) {
            let record = try #require(try fixture.journal.read())
            let payload = try #require(JSONSerialization.jsonObject(with: record.canonicalPayload) as? [String: Any])
            let encoded = try #require(payload["responseBody"] as? String)
            let response = try #require(Data(base64Encoded: encoded))
            let value = try #require(JSONSerialization.jsonObject(with: response) as? [String: Any])
            #expect(value["credentialState"] as? String == "not-reissued")
            #expect(value["session"] == nil)
        }
        #expect(try fixture.run(point: "resume", mode: "success") == 0)
        let binding = try fixture.store.read(verifyingWith: LifecycleSigningKey().publicBytes)
        #expect(binding.deviceID == deviceID)
        #expect(binding.approvalProvenance == .organisationalAuthorisation)
        #expect(!fixture.exists("enrolment-transition.v1"))
        #expect(!fixture.exists("pre-authorisation.v1"))
        #expect(fixture.exists("helper-custody"))
        #expect(!fixture.exists("interactive"))
        let alreadySigned = ["completion-before-dispatch", "completion-after-dispatch",
            "enrolled", "before-binding", "after-binding"].contains(point)
        #expect(try fixture.read("completion.key") == Data(
            (alreadySigned ? "lifecycle-operation-0001" : "resumed-operation-0001").utf8))
        if ["enrolled", "before-binding", "after-binding"].contains(point) {
            #expect(try fixture.read("completion.count") == Data("1".utf8))
        } else if point == "completion-after-dispatch" {
            #expect(try fixture.read("completion.count") == Data("2".utf8))
        }
    }

    @Test("zero-use restart releases helper only after durable cleanup", arguments: [
        "terminal-durable", "before-capability-removal", "after-capability-removal",
        "before-journal-removal", "after-journal-removal", "before-helper-release",
        "after-helper-release",
    ])
    func terminalCleanup(_ point: String) throws {
        let fixture = try LifecycleFiles()
        #expect(try fixture.run(point: point, mode: "terminal") == 91)
        #expect(try fixture.run(point: "resume", mode: "terminal") == 0)
        #expect(fixture.exists("interactive"))
        #expect(fixture.exists("released"))
        #expect(!fixture.exists("helper-custody"))
        #expect(!fixture.exists("enrolment-transition.v1"))
        #expect(!fixture.exists("pre-authorisation.v1"))
    }

    @Test("consumed restart retains custody without interactive fallback")
    func consumedStaysBlocked() throws {
        let fixture = try LifecycleFiles()
        #expect(try fixture.run(point: "consumed-durable", mode: "consumed") == 91)
        #expect(try fixture.run(point: "resume", mode: "consumed") == 0)
        #expect(fixture.exists("helper-custody"))
        #expect(fixture.exists("pre-authorisation.v1"))
        #expect(!fixture.exists("interactive"))
        #expect(!fixture.exists("released"))
    }
}

/// Synthetic server/helper boundary doubles. Actual daemon journal, capability
/// removal, transport replay, binding signatures and publication run here; these
/// tests do not claim XPC peer authentication or a live server transaction.
private final class LifecycleFiles: @unchecked Sendable {
    let directory: URL
    let owned: Bool
    init(directory: URL? = nil) throws {
        owned = directory == nil
        self.directory = directory ?? URL(filePath: "/private/tmp")
            .appending(path: "brewmdm-lifecycle-\(UUID().uuidString)")
        if owned {
            try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: false)
            guard chown(self.directory.path, geteuid(), getegid()) == 0,
                chmod(self.directory.path, 0o700) == 0 else { throw CocoaError(.fileWriteUnknown) }
            try write("pre-authorisation.v1", Data(DeviceAuthenticationProtocolV2
                .encodeCanonicalBase64URL(Data(repeating: 7, count: 32)).utf8))
            try write("helper-custody", Data("synthetic-coordinate".utf8))
        }
    }
    deinit { if owned { try? FileManager.default.removeItem(at: directory) } }
    func url(_ name: String) -> URL { directory.appending(path: name) }
    func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: url(name).path) }
    func read(_ name: String) throws -> Data { try Data(contentsOf: url(name)) }
    func write(_ name: String, _ data: Data) throws {
        try data.write(to: url(name))
        guard chmod(url(name).path, 0o600) == 0 else { throw CocoaError(.fileWriteUnknown) }
        let descriptor = open(url(name).path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { _ = close(descriptor) }
        guard fsync(descriptor) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
    var journal: DarwinBrewMDMPreauthorisedTransitionJournal {
        DarwinBrewMDMPreauthorisedTransitionJournal(
            testPath: url("enrolment-transition.v1").path,
            parentOwner: geteuid(), parentGroup: getegid(), parentMode: 0o700,
            fileOwner: geteuid(), fileGroup: getegid()
        )
    }
    var consumer: DarwinBrewMDMPreauthorisationConsumer {
        DarwinBrewMDMPreauthorisationConsumer(
            testPath: url("pre-authorisation.v1").path,
            parentOwner: geteuid(), parentGroup: getegid(), parentMode: 0o700,
            fileOwner: geteuid(), fileGroup: getegid()
        )
    }
    var store: DarwinBrewMDMEnrollmentBindingStore {
        DarwinBrewMDMEnrollmentBindingStore(
            testDirectory: directory.path, expectedOwnerID: geteuid(), expectedGroupID: getegid()
        )
    }
    func run(point: String, mode: String) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/xcrun")
        process.currentDirectoryURL = URL(filePath: "/")
        process.arguments = ["xctest", "-XCTest",
            "BrewMDMDaemonTests.EnrollmentLifecycleChildTests/testLifecycle",
            Bundle(for: EnrollmentLifecycleChildTests.self).bundlePath]
        var environment = ProcessInfo.processInfo.environment
        environment["BREWMDM_LIFECYCLE_DIRECTORY"] = directory.path
        environment["BREWMDM_LIFECYCLE_POINT"] = point
        environment["BREWMDM_LIFECYCLE_MODE"] = mode
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let deadline = Date().addingTimeInterval(20)
        while process.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
        if ![0, 91].contains(process.terminationStatus) {
            let diagnostic = (try? output.fileHandleForReading.readToEnd() ?? Data())
                .map { String(bytes: $0, encoding: .utf8) ?? "invalid output" } ?? "unreadable output"
            Issue.record("lifecycle child \(point): \(diagnostic)")
        }
        return process.terminationStatus
    }
}

private final class LifecycleSigningKey: DeviceIdentitySigningKey, @unchecked Sendable {
    let backing = DeviceIdentityKeyBacking.systemKeychainRootHelper
    // Fixed synthetic key, solely to survive the test child process boundary.
    private let key: P256.Signing.PrivateKey
    init() {
        guard let key = try? P256.Signing.PrivateKey(rawRepresentation: Data(repeating: 1, count: 32)) else {
            preconditionFailure("invalid synthetic test key")
        }
        self.key = key
    }
    var publicBytes: Data { key.publicKey.x963Representation }
    func publicKeyX963() async throws -> Data { publicBytes }
    func sign(_ data: Data, purpose _: DeviceIdentitySigningPurpose) async throws -> Data {
        try key.signature(for: data).rawRepresentation
    }
}

private struct LifecycleRecorder: PreauthorisedEnrollmentTransitionRecording {
    let files: LifecycleFiles
    let point: String
    func commit(_ record: PreauthorisedEnrollmentTransitionRecord) throws {
        try files.journal.commit(record)
        let boundary: String? = switch record.phase {
        case .bindingMayHaveDispatched: "prepare-before-dispatch"
        case .claimReceived: "claim-received"
        case .proofMayHaveDispatched: "proof-before-dispatch"
        case .completionChallengeMayHaveDispatched: "challenge-before-dispatch"
        case .completionMayHaveDispatched: "completion-before-dispatch"
        case .approved: "approved"
        case .completionChallengeReceived: "challenge-received"
        case .enrolled: "enrolled"
        case .reconciledTerminalConsumed: "consumed-durable"
        default: nil
        }
        if point == boundary { _exit(91) }
    }
}

private struct LifecyclePlatformValidator: EnrollmentPlatformPrefixValidationProviding {
    func beginValidation() throws -> EnrollmentPlatformPrefixValidation {
        let binding = try EnrollmentPlatformPrefixBinding.currentMacOSAuthority()
        return EnrollmentPlatformPrefixValidation(
            binding: binding, canonicalProposal: try binding.canonicalProposalData(), recheck: {}
        )
    }
}

private struct LifecycleAuthorizer: PreauthorisedEnrollmentRequestAuthorizing {
    func authorizeRequest(
        mode: PreauthorisedEnrollmentRequestMode, instanceId _: String, authorizationId _: String,
        proposedDeviceName _: String, capability: Data?
    ) async throws -> Data {
        var value = LifecycleTransport.coordinate
        value["messageType"] = "preauthorized-prepare-initiation"
        value["prepareMode"] = mode == .first ? "first" : "recover"
        value["trustedResponseSigningEpochs"] = [1]
        value["signature"] = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(repeating: 1, count: 64))
        if let capability { value["preAuthorization"] = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(capability) }
        return try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
    }
    // Explicit helper verification double; real helper signature/epoch validation
    // is tested separately, never inferred from this lifecycle test.
    func verifyResponse(_ response: Data) async throws -> Data { response }
}

private struct LifecycleStarter: BrewMDMEnrollmentStarting {
    let files: LifecycleFiles
    let mode: String
    let point: String
    static let authorizationID = "11223344-5566-7788-99aa-bbccddeeff00"
    static let claimID = "123e4567-e89b-42d3-a456-426614174001"
    static let time: UInt64 = 1_785_751_200
    var recorder: LifecycleRecorder { LifecycleRecorder(files: files, point: point) }
    func begin(
        configuration: BrewMDMEnrollmentConfiguration, signingKey: any DeviceIdentitySigningKey
    ) async throws -> any BrewMDMPendingEnrollment {
        try await begin(configuration: configuration, signingKey: signingKey, preAuthorization: nil, resuming: nil)
    }
    func begin(
        configuration: BrewMDMEnrollmentConfiguration, signingKey: any DeviceIdentitySigningKey,
        preAuthorization: Data?, resuming: PreauthorisedEnrollmentTransitionRecord?
    ) async throws -> any BrewMDMPendingEnrollment {
        if mode != "success" {
            let phase: PreauthorisedEnrollmentTransitionPhase = mode == "terminal"
                ? .reconciledZeroUseTerminal : .reconciledTerminalConsumed
            try recorder.commit(try PreauthorisedEnrollmentTransitionRecord(
                phase: phase, canonicalPayload: Data("{\"syntheticVerifiedDisposition\":true}".utf8)
            ))
            if mode == "terminal" { try files.write("terminal-authority", Data("zero-use".utf8)) }
            throw mode == "terminal" ? PreauthorisedEnrollmentError.refused : .consumed
        }
        let transport = LifecycleTransport(files: files, point: point)
        if point.hasPrefix("prepare-") || point.hasPrefix("claim-") || files.exists("bootstrap") {
            try files.write("bootstrap", Data("initial-reservation".utf8))
            return try await PreauthorisedDeviceEnrollmentClient(
                signingKey: signingKey, authorizer: LifecycleAuthorizer(), transport: transport,
                platformPrefixValidator: LifecyclePlatformValidator(), unixSeconds: { Self.time },
                idempotencyKey: { "resumed-operation-0001" }, transitionRecorder: recorder
            ).begin(
                instanceId: instanceID, authorizationId: Self.authorizationID,
                proposedDeviceName: configuration.proposedDeviceName,
                proposedPlacement: configuration.proposedPlacement,
                capability: preAuthorization, resuming: resuming
            )
        }
        if let resuming {
            return try await PreauthorisedDeviceEnrollmentClient(
                signingKey: signingKey, authorizer: LifecycleAuthorizer(), transport: transport,
                platformPrefixValidator: LifecyclePlatformValidator(), unixSeconds: { Self.time },
                idempotencyKey: { "resumed-operation-0001" }, transitionRecorder: recorder
            ).begin(
                instanceId: instanceID, authorizationId: Self.authorizationID,
                proposedDeviceName: configuration.proposedDeviceName,
                proposedPlacement: configuration.proposedPlacement, capability: nil, resuming: resuming
            )
        }
        guard !files.exists("started") else { throw BrewMDMEnrollmentCustodyError.enrollmentFailed }
        try files.write("started", Data("one-claim".utf8))
        let claim = EnrollmentTrustedClaim(
            claimId: Self.claimID, instanceId: instanceID,
            claimSecret: try DeviceClaimSecret(bytes: Data(repeating: 2, count: 32)),
            deviceId: deviceID, keyId: keyID,
            publicKey: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(try await signingKey.publicKeyX963()),
            deviceName: configuration.proposedDeviceName, placement: configuration.proposedPlacement,
            expiresAt: Self.time + 300,
            preapprovalEnvelope: DeviceAuthenticationSignedEnvelopeV2(
                instanceId: instanceID, proofKind: .enrollmentKeyPossession,
                challenge: LifecycleTransport.encoded(3), challengeId: Self.claimID,
                deviceId: deviceID, keyId: keyID, method: "POST",
                registeredRoute: "/agent/v1/enrollment/complete", issuedAt: Self.time,
                expiresAt: Self.time + 300, bodyDigest: LifecycleTransport.encoded(4)
            ), approvalProvenance: .organisationalAuthorisation, authorizationId: Self.authorizationID
        )
        return PreauthorisedPendingEnrollmentCapability(backing: EnrollmentCapabilityState(
            claim: claim, proofBuilder: DeviceIdentityProofBuilder(signingKey: signingKey), transport: transport,
            platformPrefixValidator: LifecyclePlatformValidator(), unixSeconds: { Self.time },
            idempotencyKey: { "lifecycle-operation-0001" }, transitionRecorder: recorder
        ), preapproved: false)
    }
    func releasePreauthorisedBindingAfterTerminal() async throws {
        guard mode == "terminal", files.exists("terminal-authority"),
            !files.exists("pre-authorisation.v1"), !files.exists("enrolment-transition.v1") else {
            throw BrewMDMRootHelperDeviceIdentityClientError.custodyUnavailable
        }
        if files.exists("helper-custody") { try FileManager.default.removeItem(at: files.url("helper-custody")) }
        try files.write("released", Data("verified-zero-use".utf8))
    }
    func beginInteractive(
        configuration _: BrewMDMEnrollmentConfiguration, signingKey _: any DeviceIdentitySigningKey
    ) async throws -> any BrewMDMPendingEnrollment {
        guard files.exists("released"), !files.exists("helper-custody"),
            !files.exists("enrolment-transition.v1"), !files.exists("pre-authorisation.v1") else {
            throw BrewMDMEnrollmentCustodyError.enrollmentFailed
        }
        try files.write("interactive", Data("permitted".utf8))
        throw CancellationError()
    }
}

private struct LifecycleTransport: EnrollmentHTTPTransport {
    let files: LifecycleFiles
    let point: String
    static var coordinate: [String: Any] {
        let publicKey = LifecycleSigningKey().publicBytes
        return [
            "protocolVersion": 2, "serializerVersion": 1,
            "instanceId": instanceID, "authorizationId": LifecycleStarter.authorizationID,
            "keyFingerprint": DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(SHA256.hash(data: publicKey))),
            "prepareAttemptNonce": encoded(9), "requestNonce": encoded(10),
            "endpointUpdateVariant": BrewMDMAgentBuild.variant.rawValue,
            "proposedDeviceName": "Build Mac",
            "publicKey": DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(publicKey),
        ]
    }
    private static func createdClaim() throws -> [String: Any] {
        let projection: [String: Any] = [
            "authorizationUseId": "123e4567-e89b-42d3-a456-426614174004",
            "claimId": LifecycleStarter.claimID, "challengeId": LifecycleStarter.claimID,
            "deviceId": deviceID, "keyId": keyID,
            "endpointUpdateVariant": BrewMDMAgentBuild.variant.rawValue,
            "proposedDeviceName": "Build Mac", "publicKey": coordinate["publicKey"]!,
        ]
        var projected = Data("brewmdm.pre-authorisation-proof-projection.v1".utf8)
        projected.append(0)
        projected.append(try JSONSerialization.data(withJSONObject: projection, options: [.sortedKeys, .withoutEscapingSlashes]))
        return [
            "messageType": "preauthorized-claim-created", "protocolVersion": 2,
            "instanceId": instanceID, "claimId": LifecycleStarter.claimID,
            "authorizationUseId": projection["authorizationUseId"]!, "claimSecret": encoded(2),
            "expiresAt": LifecycleStarter.time + 300, "proofKind": "enrollment-key-possession",
            "challenge": encoded(3), "challengeId": LifecycleStarter.claimID,
            "deviceId": deviceID, "keyId": keyID, "method": "POST",
            "registeredRoute": "/agent/v1/enrollment/complete", "issuedAt": LifecycleStarter.time,
            "challengeExpiresAt": LifecycleStarter.time + 300,
            "bodyDigest": DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(SHA256.hash(data: projected))),
        ]
    }
    static func encoded(_ byte: UInt8) -> String {
        DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(repeating: byte, count: 32))
    }
    private func dispatch(_ name: String, body: Data) throws {
        if files.exists("\(name).body") {
            guard try files.read("\(name).body") == body else { throw EnrollmentHTTPTransportError.invalidRequest }
        } else { try files.write("\(name).body", body) }
        let count = (try? String(data: files.read("\(name).count"), encoding: .utf8)).flatMap { $0 }.flatMap(Int.init) ?? 0
        try files.write("\(name).count", Data(String(count + 1).utf8))
        if point == "\(name)-after-dispatch" { _exit(91) }
    }
    func preparePreauthorisedEnrollment(body: Data, reconcile: Bool) async throws -> EnrollmentHTTPResponse {
        guard files.exists("bootstrap"), !reconcile else { throw EnrollmentHTTPTransportError.invalidRequest }
        let request = try PreauthorisedEnrollmentProtocolV2.decodeTransport(body)
        for key in ["instanceId", "authorizationId", "keyFingerprint", "prepareAttemptNonce", "publicKey"] {
            guard request[key] as? String == Self.coordinate[key] as? String else {
                throw EnrollmentHTTPTransportError.invalidRequest
            }
        }
        try files.write("prepared", Data("one-coordinate".utf8))
        if point == "prepare-after-dispatch" { _exit(91) }
        var response = Self.coordinate
        response["messageType"] = "preauthorized-prepare-created"
        response["requestMode"] = request["prepareMode"]
        response["prepareOutcome"] = "binding-committed"
        response["disposition"] = "replayable"
        response["continuation"] = files.exists("claim-reserved")
            ? ["phase": "reserved-live", "claimCreated": try Self.createdClaim()] as [String: Any]
            : ["phase": "bound-active"]
        response["signingKeyEpoch"] = 1
        response["serverSignature"] = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(repeating: 2, count: 64))
        return EnrollmentHTTPResponse(statusCode: 201, retryAfter: nil,
            body: try JSONSerialization.data(withJSONObject: response, options: [.sortedKeys, .withoutEscapingSlashes]))
    }
    func createClaim(body: Data) async throws -> EnrollmentHTTPResponse {
        guard files.exists("prepared"), !files.exists("claim-reserved") else { throw EnrollmentHTTPTransportError.invalidRequest }
        if point == "claim-before-dispatch" { _exit(91) }
        _ = try PreauthorisedEnrollmentProtocolV2.decodeTransport(body)
        try files.write("claim-reserved", Data("one-claim".utf8))
        try dispatch("claim", body: body)
        return EnrollmentHTTPResponse(statusCode: 201, retryAfter: nil,
            body: try JSONSerialization.data(withJSONObject: Self.createdClaim(), options: [.sortedKeys, .withoutEscapingSlashes]))
    }
    func provePreapproval(body: Data, claimID _: String, claimSecret _: DeviceClaimSecret) async throws -> EnrollmentHTTPResponse {
        try dispatch("proof", body: body)
        return EnrollmentHTTPResponse(statusCode: 204, retryAfter: nil, body: Data())
    }
    func claimChallenge(body: Data, claimID _: String, claimSecret _: DeviceClaimSecret) async throws -> EnrollmentHTTPResponse {
        try dispatch("challenge", body: body)
        let value: [String: Any] = [
            "messageType": "enrollment-commitment-challenge", "protocolVersion": 1,
            "instanceId": instanceID, "proofKind": "enrollment-commitment",
            "challenge": Self.encoded(5), "challengeId": LifecycleStarter.claimID,
            "deviceId": deviceID, "keyId": keyID, "deviceAuthorityVersion": 1,
            "expectedPolicyKeyEpoch": 1, "platform": "macos", "homebrewPrefix": "/opt/homebrew",
            "method": "POST", "registeredRoute": "/agent/v1/enrollment/complete",
            "issuedAt": LifecycleStarter.time, "expiresAt": LifecycleStarter.time + 300,
            "bodyDigest": DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(SHA256.hash(data: body))),
        ]
        return EnrollmentHTTPResponse(statusCode: 200, retryAfter: nil,
            body: try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]))
    }
    func completeEnrollment(
        body: Data, claimID _: String, claimSecret _: DeviceClaimSecret, idempotencyKey: String
    ) async throws -> EnrollmentHTTPResponse {
        if files.exists("completion.key") {
            guard try files.read("completion.key") == Data(idempotencyKey.utf8) else {
                throw EnrollmentHTTPTransportError.invalidRequest
            }
        } else { try files.write("completion.key", Data(idempotencyKey.utf8)) }
        try dispatch("completion", body: body)
        let receipt: [String: Any] = [
            "instanceId": instanceID, "claimId": LifecycleStarter.claimID, "deviceId": deviceID,
            "keyId": keyID, "sessionId": "123e4567-e89b-42d3-a456-426614174006",
            "deviceName": "Build Mac", "placement": "engineering/macos",
            "deviceAuthorityVersion": 1, "expectedPolicyKeyEpoch": 1,
            "enrolledAt": "2026-08-03T10:00:00.000Z", "sessionIdleExpiresAt": "2026-08-03T10:05:00.000Z",
            "sessionAbsoluteExpiresAt": "2026-08-03T10:15:00.000Z",
        ]
        var value: [String: Any] = ["credentialState": "not-reissued", "receipt": receipt]
        if try files.read("completion.count") == Data("1".utf8) {
            value["credentialState"] = "issued"
            value["session"] = [
                "messageType": "device-session", "protocolVersion": 2, "authorizationScheme": "Bearer",
                "sessionToken": Self.encoded(8), "issuedAt": LifecycleStarter.time,
                "idleExpiresAt": LifecycleStarter.time + 300, "expiresAt": LifecycleStarter.time + 900,
            ] as [String: Any]
        }
        return EnrollmentHTTPResponse(statusCode: 200, retryAfter: nil,
            body: try JSONSerialization.data(withJSONObject: value))
    }
}

final class EnrollmentLifecycleChildTests: XCTestCase {
    func testLifecycle() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["BREWMDM_LIFECYCLE_DIRECTORY"],
              let point = environment["BREWMDM_LIFECYCLE_POINT"],
              let mode = environment["BREWMDM_LIFECYCLE_MODE"] else { throw XCTSkip("subprocess helper only") }
        let files = try LifecycleFiles(directory: URL(filePath: path))
        let configuration = BrewMDMEnrollmentConfiguration(
            origin: try EnrollmentOrigin(URL(string: "https://brewmdm.uk")!),
            proposedDeviceName: "Build Mac", proposedPlacement: "engineering/macos",
            instanceId: instanceID, authorizationId: LifecycleStarter.authorizationID
        )
        let custodian = BrewMDMEnrollmentCustodian(
            configurationReader: LifecycleConfiguration(configuration: configuration),
            keyProvider: LifecycleKeys(),
            enrollmentStarter: LifecycleStarter(files: files, mode: mode, point: point),
            preauthorisationConsumer: files.consumer, transitionJournal: files.journal,
            bindingStore: files.store, sessionMinter: LifecycleMinter(),
            statusUpdater: LifecycleStatus(), sleep: { _ in throw CancellationError() },
            lifecycleBoundary: { boundary in if boundary == point { _exit(91) } }
        )
        do { try await custodian.establishSession() } catch is CancellationError {
            guard mode != "success" else { throw BrewMDMEnrollmentCustodyError.enrollmentFailed }
        }
        if mode == "success" { let active = await custodian.hasActiveSession(); XCTAssertTrue(active) }
    }
}

private struct LifecycleConfiguration: BrewMDMEnrollmentConfigurationReading {
    let configuration: BrewMDMEnrollmentConfiguration
    func read() throws -> BrewMDMEnrollmentConfiguration { configuration }
}
private struct LifecycleKeys: DeviceIdentityKeyProvider {
    func loadOrCreateSigningKey() async throws -> any DeviceIdentitySigningKey { LifecycleSigningKey() }
}
private struct LifecycleStatus: BrewMDMDaemonStatusUpdating {
    func update(_: BrewMDMDaemonStatusSnapshot) {}
}
private struct LifecycleMinter: BrewMDMDeviceSessionMinting {
    func mint(binding: BrewMDMEnrollmentBinding, signingKey: any DeviceIdentitySigningKey) async throws -> DeviceSessionCredential {
        try DeviceSessionCredential(bytes: Data(repeating: 0x55, count: 32))
    }
}
