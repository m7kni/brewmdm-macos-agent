import Foundation
import Testing
import BrewMDMLogging
import BrewMDMProtocol
@testable import BrewMDMRootHelper
@testable import BrewMDMXPC

@Suite("root helper authority boundary")
struct BrewMDMRootHelperTests {
    @Test("helper launch requires root, its fixed signing identifier, and a Team ID")
    func launchConfigurationFailsClosed() throws {
        let signed = SigningInfoFixture(.init(teamIdentifier: "ABCDE12345", bundleIdentifier: BrewMDMExecutableContract.rootHelperBundleIdentifier))
        let configuration = try BrewMDMRootHelperLaunchConfiguration.make(
            signingInfo: signed,
            effectiveUserIdentifier: 0
        )

        #expect(configuration.machServiceName.rawValue == BrewMDMExecutableContract.machServiceName)
        #expect(configuration.clientIdentity.bundleIdentifier == BrewMDMExecutableContract.cliBundleIdentifier)
        #expect(
            configuration.deviceIdentityMachServiceName.rawValue
                == BrewMDMRootHelperDeviceIdentityContract.machServiceName
        )
        #expect(
            configuration.deviceIdentityClientIdentities.bundleIdentifiers == [
                BrewMDMExecutableContract.daemonBundleIdentifier,
                BrewMDMRootHelperDeviceIdentityContract.containmentBundleIdentifier,
                BrewMDMExecutableContract.scriptRunnerBundleIdentifier,
            ]
        )
        #expect(
            configuration.serviceAccountClientIdentities.bundleIdentifiers == [
                BrewMDMExecutableContract.daemonBundleIdentifier,
                BrewMDMRootHelperDeviceIdentityContract.containmentBundleIdentifier,
            ]
        )
        #expect(
            configuration.rootClientIdentity.bundleIdentifier
                == BrewMDMExecutableContract.scriptRunnerBundleIdentifier
        )
        #expect(throws: BrewMDMRootHelperLaunchError.notRoot) {
            try BrewMDMRootHelperLaunchConfiguration.make(signingInfo: signed, effectiveUserIdentifier: 501)
        }
        #expect(throws: BrewMDMRootHelperLaunchError.unexpectedSelfIdentifier) {
            try BrewMDMRootHelperLaunchConfiguration.make(
                signingInfo: SigningInfoFixture(.init(teamIdentifier: "ABCDE12345", bundleIdentifier: BrewMDMExecutableContract.cliBundleIdentifier)),
                effectiveUserIdentifier: 0
            )
        }
        #expect(throws: BrewMDMRootHelperConfigurationError.invalidTeamIdentifier) {
            try BrewMDMRootHelperLaunchConfiguration.make(
                signingInfo: SigningInfoFixture(.init(teamIdentifier: "wrong team", bundleIdentifier: BrewMDMExecutableContract.rootHelperBundleIdentifier)),
                effectiveUserIdentifier: 0
            )
        }
        #expect(throws: SigningInfoFixtureError.failed) {
            try BrewMDMRootHelperLaunchConfiguration.make(
                signingInfo: SigningInfoFixture(error: SigningInfoFixtureError.failed),
                effectiveUserIdentifier: 0
            )
        }
    }

    @Test("the domain service is stateless because status is idempotent")
    func domainServiceIsStateless() {
        let authorizer = RecordingAuthorizer(result: true)
        let operation = RecordingStatusOperation()
        let service = BrewMDMRootHelperService(authorizer: authorizer, statusOperation: operation)

        #expect(service.handleStatus(for: fixturePeer) == .available)
        #expect(service.handleStatus(for: fixturePeer) == .available)

        #expect(operation.callCount == 2)
    }

    @Test("the exported service accepts one request per signed connection")
    func exportedServiceDeniesSameConnectionReplay() {
        let authorizer = RecordingAuthorizer(result: true)
        let logger = EndpointLogRecorder()
        let service = BrewMDMRootHelperXPCService(
            service: BrewMDMRootHelperService(authorizer: authorizer, logger: logger),
            peer: fixturePeer
        )
        var replies: [BrewMDMRootHelperOutcome] = []

        service.status(BrewMDMRootHelperXPCRequest(requestIdentifier: UUID())) { replies.append($0.outcome) }
        service.status(BrewMDMRootHelperXPCRequest(requestIdentifier: UUID())) { replies.append($0.outcome) }

        #expect(replies == [.available, .denied])
        #expect(authorizer.callCount == 1)
        #expect(logger.records == [
            BrewMDMEndpointLogRecord(
                component: .rootHelper,
                event: .rootHelperRequestCompleted,
                disposition: .available
            ),
            BrewMDMEndpointLogRecord(
                component: .rootHelper,
                event: .rootHelperRequestRefused,
                cause: .denied
            ),
        ])
    }

    @Test("concurrent calls admit only one request per exported service")
    func exportedServiceIsConcurrentButSingleUse() async {
        let service = BrewMDMRootHelperXPCService(
            service: BrewMDMRootHelperService(authorizer: RecordingAuthorizer(result: true)),
            peer: fixturePeer
        )
        let outcomes = ReplyOutcomes()

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<2 {
                group.addTask {
                    service.status(BrewMDMRootHelperXPCRequest(requestIdentifier: UUID())) {
                        outcomes.append($0.outcome)
                    }
                }
            }
        }

        #expect(outcomes.values.sorted { $0.rawValue < $1.rawValue } == [.available, .denied])
    }

    @Test("separate connection services never share a forged caller identity")
    func connectionServicesKeepTheirOwnPeerIdentity() {
        let authorizer = RecordingAuthorizer(result: true)
        let domainService = BrewMDMRootHelperService(authorizer: authorizer)
        let otherPeer = BrewMDMTrustedPeerIdentity(
            effectiveUserIdentifier: 502,
            effectiveGroupIdentifier: 20,
            processIdentifier: 99,
            auditSessionIdentifier: 8
        )

        let first = BrewMDMRootHelperXPCService(service: domainService, peer: fixturePeer)
        let second = BrewMDMRootHelperXPCService(service: domainService, peer: otherPeer)
        first.status(BrewMDMRootHelperXPCRequest(requestIdentifier: UUID())) { _ in }
        second.status(BrewMDMRootHelperXPCRequest(requestIdentifier: UUID())) { _ in }

        #expect(authorizer.observedPeers == [fixturePeer, otherPeer])
    }
}

@Suite("root-helper device-identity authority boundary")
struct BrewMDMRootHelperDeviceIdentityTests {
    @Test("an ACL-refused existing key is deleted and replaced")
    func aclRefusedExistingKeyIsRecovered() throws {
        let fixture = DeviceIdentityKeyRecoveryFixture(
            existingKey: "orphaned",
            signingStatus: errSecInteractionNotAllowed
        )

        let key = try BrewMDMSystemKeychainDeviceIdentityRecovery.loadOrCreate(
            loadExisting: { fixture.existingKey },
            verifyExisting: { try fixture.verify($0) },
            deleteExisting: { fixture.delete($0) },
            create: { fixture.create() },
            onACLRefusalRecovery: { fixture.recordRecovery() }
        )

        #expect(key == "fresh")
        #expect(fixture.verifiedKeys == ["orphaned"])
        #expect(fixture.deletedKeys == ["orphaned"])
        #expect(fixture.createCount == 1)
        #expect(fixture.recoveryCount == 1)
    }

    @Test("a healthy existing key survives the recovery check")
    func healthyExistingKeyIsUntouched() throws {
        let fixture = DeviceIdentityKeyRecoveryFixture(existingKey: "healthy")

        let key = try BrewMDMSystemKeychainDeviceIdentityRecovery.loadOrCreate(
            loadExisting: { fixture.existingKey },
            verifyExisting: { try fixture.verify($0) },
            deleteExisting: { fixture.delete($0) },
            create: { fixture.create() }
        )

        #expect(key == "healthy")
        #expect(fixture.verifiedKeys == ["healthy"])
        #expect(fixture.deletedKeys.isEmpty)
        #expect(fixture.createCount == 0)
        #expect(fixture.recoveryCount == 0)
    }

    @Test("an absent key keeps the create path without a recovery attempt")
    func absentKeyUsesCreatePath() throws {
        let fixture = DeviceIdentityKeyRecoveryFixture(existingKey: nil)

        let key = try BrewMDMSystemKeychainDeviceIdentityRecovery.loadOrCreate(
            loadExisting: { fixture.existingKey },
            verifyExisting: { try fixture.verify($0) },
            deleteExisting: { fixture.delete($0) },
            create: { fixture.create() }
        )

        #expect(key == "fresh")
        #expect(fixture.verifiedKeys.isEmpty)
        #expect(fixture.deletedKeys.isEmpty)
        #expect(fixture.createCount == 1)
        #expect(fixture.recoveryCount == 0)
    }

    @Test("a non-ACL signing failure leaves the existing key intact")
    func nonACLSigningFailureDoesNotRecover() throws {
        let fixture = DeviceIdentityKeyRecoveryFixture(
            existingKey: "unusable",
            signingStatus: errSecParam
        )

        #expect(throws: BrewMDMSystemKeychainDeviceIdentityRecoveryFailure.self) {
            _ = try BrewMDMSystemKeychainDeviceIdentityRecovery.loadOrCreate(
                loadExisting: { fixture.existingKey },
                verifyExisting: { try fixture.verify($0) },
                deleteExisting: { fixture.delete($0) },
                create: { fixture.create() },
                onACLRefusalRecovery: { fixture.recordRecovery() }
            )
        }
        #expect(fixture.verifiedKeys == ["unusable"])
        #expect(fixture.deletedKeys.isEmpty)
        #expect(fixture.createCount == 0)
        #expect(fixture.recoveryCount == 0)
    }

    @Test("the closed authorizer rejects a peer with the wrong effective user identifier")
    func closedAuthorizerRejectsWrongUser() {
        let authorizer = BrewMDMClosedDeviceIdentityAuthorizer(
            expectedUserIdentifier: 501,
            expectedGroupIdentifier: 20
        )
        let wrongUser = BrewMDMTrustedPeerIdentity(
            effectiveUserIdentifier: 502,
            effectiveGroupIdentifier: 20,
            processIdentifier: 42,
            auditSessionIdentifier: 7
        )

        #expect(!authorizer.authorize(peer: wrongUser, operation: .identity, purpose: nil))
    }

    @Test("the closed authorizer rejects a peer with the wrong effective group identifier")
    func closedAuthorizerRejectsWrongGroup() {
        let authorizer = BrewMDMClosedDeviceIdentityAuthorizer(
            expectedUserIdentifier: 501,
            expectedGroupIdentifier: 20
        )
        let wrongGroup = BrewMDMTrustedPeerIdentity(
            effectiveUserIdentifier: 501,
            effectiveGroupIdentifier: 80,
            processIdentifier: 42,
            auditSessionIdentifier: 7
        )

        #expect(!authorizer.authorize(peer: wrongGroup, operation: .identity, purpose: nil))
    }

    @Test("the script runner may read the public key and may not sign")
    func runnerCannotSign() {
        let authorizer = BrewMDMClosedDeviceIdentityAuthorizer(
            expectedUserIdentifier: 501,
            expectedGroupIdentifier: 20
        )
        func peer(_ user: uid_t, _ group: gid_t) -> BrewMDMTrustedPeerIdentity {
            BrewMDMTrustedPeerIdentity(
                effectiveUserIdentifier: user,
                effectiveGroupIdentifier: group,
                processIdentifier: 42,
                auditSessionIdentifier: 7
            )
        }

        #expect(authorizer.authorize(peer: peer(0, 0), operation: .identity, purpose: nil))
        #expect(!authorizer.authorize(peer: peer(0, 0), operation: .sign, purpose: .deviceAuthenticationV2))
        #expect(!authorizer.authorize(peer: peer(0, 0), operation: .identity, purpose: .deviceAuthenticationV2))
        #expect(!authorizer.authorize(peer: peer(0, 20), operation: .identity, purpose: nil))
        #expect(!authorizer.authorize(peer: peer(501, 0), operation: .identity, purpose: nil))
        // The control: the service account signs as before.
        #expect(authorizer.authorize(peer: peer(501, 20), operation: .sign, purpose: .deviceAuthenticationV2))
    }

    @Test("the identity endpoint rejects a signing-shaped request")
    func identityEndpointRejectsWrongOperation() async {
        let authorizer = DeviceIdentityAuthorizerFixture(result: true)
        let custody = DeviceIdentityUnavailableCustody()
        let service = BrewMDMRootHelperDeviceIdentityXPCService(
            service: BrewMDMRootHelperDeviceIdentityService(
                authorizer: authorizer,
                custody: custody
            ),
            peer: fixturePeer
        )
        let identifier = UUID()
        let reply = await identityReply(
            from: service,
            request: BrewMDMRootHelperDeviceIdentityXPCRequest(
                requestIdentifier: identifier,
                purpose: .deviceAuthenticationV2,
                message: Data("wrong endpoint".utf8)
            )
        )

        #expect(reply.requestIdentifier == identifier)
        #expect(reply.outcome == .invalidRequest)
        #expect(custody.callCount == 0)
    }

    @Test("the exported device-identity service denies wrong peer credentials")
    func exportedServiceDeniesWrongPeer() async {
        let authorizer = DeviceIdentityAuthorizerFixture { peer, _, _ in peer == fixturePeer }
        let custody = DeviceIdentityUnavailableCustody()
        let wrongPeer = BrewMDMTrustedPeerIdentity(
            effectiveUserIdentifier: 502,
            effectiveGroupIdentifier: fixturePeer.effectiveGroupIdentifier,
            processIdentifier: fixturePeer.processIdentifier,
            auditSessionIdentifier: fixturePeer.auditSessionIdentifier
        )
        let service = BrewMDMRootHelperDeviceIdentityXPCService(
            service: BrewMDMRootHelperDeviceIdentityService(
                authorizer: authorizer,
                custody: custody
            ),
            peer: wrongPeer
        )
        let identifier = UUID()
        let reply = await identityReply(
            from: service,
            request: BrewMDMRootHelperDeviceIdentityXPCRequest(requestIdentifier: identifier)
        )

        #expect(reply.requestIdentifier == identifier)
        #expect(reply.outcome == .denied)
        #expect(reply.custodyIdentifier == nil)
        #expect(reply.publicKeyX963 == nil)
        #expect(reply.signatureP1363 == nil)
        #expect(custody.callCount == 0)
    }

    @Test("one connection denies a replay and preserves each request identifier")
    func exportedServiceDeniesReplay() async {
        let authorizer = DeviceIdentityAuthorizerFixture(result: true)
        let custody = DeviceIdentityUnavailableCustody()
        let service = BrewMDMRootHelperDeviceIdentityXPCService(
            service: BrewMDMRootHelperDeviceIdentityService(
                authorizer: authorizer,
                custody: custody
            ),
            peer: fixturePeer
        )
        let first = UUID()
        let replay = UUID()
        let firstReply = await identityReply(
            from: service,
            request: BrewMDMRootHelperDeviceIdentityXPCRequest(requestIdentifier: first)
        )
        let replayReply = await identityReply(
            from: service,
            request: BrewMDMRootHelperDeviceIdentityXPCRequest(requestIdentifier: replay)
        )

        #expect([firstReply.requestIdentifier, replayReply.requestIdentifier] == [first, replay])
        #expect([firstReply.outcome, replayReply.outcome] == [.custodyUnavailable, .denied])
        #expect(custody.callCount == 1)
    }

    @Test("signing invokes custody only for a closed purpose")
    func signInvokesCustodyForClosedPurpose() async {
        let authorizer = DeviceIdentityAuthorizerFixture(result: true)
        let custody = DeviceIdentityUnavailableCustody()
        let service = BrewMDMRootHelperDeviceIdentityXPCService(
            service: BrewMDMRootHelperDeviceIdentityService(
                authorizer: authorizer,
                custody: custody
            ),
            peer: fixturePeer
        )
        let identifier = UUID()
        let reply = await signReply(
            from: service,
            request: BrewMDMRootHelperDeviceIdentityXPCRequest(
                requestIdentifier: identifier,
                purpose: .deviceEnrollmentCommitmentV1,
                message: Data("enrollment commitment".utf8)
            )
        )

        #expect(reply.requestIdentifier == identifier)
        #expect(reply.outcome == .custodyUnavailable)
        #expect(reply.custodyIdentifier == nil)
        #expect(reply.publicKeyX963 == nil)
        #expect(reply.signatureP1363 == nil)
        #expect(custody.callCount == 1)
    }

    @Test("a signing custody failure is not reported as a custody availability failure")
    func signMapsSigningFailureExactly() async {
        let authorizer = DeviceIdentityAuthorizerFixture(result: true)
        let custody = DeviceIdentityUnavailableCustody(error: .signingFailed)
        let service = BrewMDMRootHelperDeviceIdentityXPCService(
            service: BrewMDMRootHelperDeviceIdentityService(
                authorizer: authorizer,
                custody: custody
            ),
            peer: fixturePeer
        )
        let identifier = UUID()
        let reply = await signReply(
            from: service,
            request: BrewMDMRootHelperDeviceIdentityXPCRequest(
                requestIdentifier: identifier,
                purpose: .deviceLifecycleV1,
                message: Data("lifecycle signature".utf8)
            )
        )

        #expect(reply.requestIdentifier == identifier)
        #expect(reply.outcome == .signingFailed)
        #expect(reply.custodyIdentifier == nil)
        #expect(reply.publicKeyX963 == nil)
        #expect(reply.signatureP1363 == nil)
        #expect(custody.callCount == 1)
    }

    @Test("signing rejects a message above the protocol's unsigned-body bound")
    func signRejectsOversizedMessage() async {
        let authorizer = DeviceIdentityAuthorizerFixture(result: true)
        let custody = DeviceIdentityUnavailableCustody()
        let service = BrewMDMRootHelperDeviceIdentityXPCService(
            service: BrewMDMRootHelperDeviceIdentityService(
                authorizer: authorizer,
                custody: custody
            ),
            peer: fixturePeer
        )
        let identifier = UUID()
        let reply = await signReply(
            from: service,
            request: BrewMDMRootHelperDeviceIdentityXPCRequest(
                requestIdentifier: identifier,
                purpose: .deviceAuthenticationV2,
                message: Data(
                    repeating: 0xA5,
                    count: DeviceAuthenticationV2Limits.unsignedRequestBodyBytes + 1
                )
            )
        )

        #expect(reply.requestIdentifier == identifier)
        #expect(reply.outcome == .invalidRequest)
        #expect(reply.custodyIdentifier == nil)
        #expect(reply.publicKeyX963 == nil)
        #expect(reply.signatureP1363 == nil)
        #expect(custody.callCount == 0)
    }

    @Test("a failed keychain probe logs a safe class and never the keychain status")
    func keychainProbeRefusalRecordsBoundedDiagnostic() async {
        let logger = EndpointLogRecorder()
        let service = BrewMDMRootHelperDeviceIdentityXPCService(
            service: BrewMDMRootHelperDeviceIdentityService(
                authorizer: DeviceIdentityAuthorizerFixture(result: true),
                custody: DeviceIdentityUnavailableCustody(probeFailure: .signingStatus(-34567)),
                logger: logger
            ),
            peer: fixturePeer
        )

        let reply = await identityReply(
            from: service,
            request: BrewMDMRootHelperDeviceIdentityXPCRequest(requestIdentifier: UUID())
        )

        #expect(reply.outcome == .custodyUnavailable)
        #expect(reply.publicKeyX963 == nil)
        let refusal = "event=root-helper-request-refused stage=device-identity cause=custody-unavailable"
        #expect(logger.records.map(\.message) == ["\(refusal) error-type=keychain-signing-probe"])
    }

    @Test("denied, invalid, custody, and signing outcomes record only closed causes")
    func refusedRequestsRecordOnlyClosedCauses() async {
        let logger = EndpointLogRecorder()

        let denied = BrewMDMRootHelperDeviceIdentityXPCService(
            service: BrewMDMRootHelperDeviceIdentityService(
                authorizer: DeviceIdentityAuthorizerFixture(result: false),
                custody: DeviceIdentityUnavailableCustody(),
                logger: logger
            ),
            peer: fixturePeer
        )
        _ = await identityReply(
            from: denied,
            request: BrewMDMRootHelperDeviceIdentityXPCRequest(requestIdentifier: UUID())
        )

        let invalid = BrewMDMRootHelperDeviceIdentityXPCService(
            service: BrewMDMRootHelperDeviceIdentityService(
                authorizer: DeviceIdentityAuthorizerFixture(result: true),
                custody: DeviceIdentityUnavailableCustody(),
                logger: logger
            ),
            peer: fixturePeer
        )
        _ = await identityReply(
            from: invalid,
            request: BrewMDMRootHelperDeviceIdentityXPCRequest(
                requestIdentifier: UUID(),
                purpose: .deviceAuthenticationV2,
                message: Data("not an identity request".utf8)
            )
        )

        let unavailable = BrewMDMRootHelperDeviceIdentityXPCService(
            service: BrewMDMRootHelperDeviceIdentityService(
                authorizer: DeviceIdentityAuthorizerFixture(result: true),
                custody: DeviceIdentityUnavailableCustody(),
                logger: logger
            ),
            peer: fixturePeer
        )
        _ = await identityReply(
            from: unavailable,
            request: BrewMDMRootHelperDeviceIdentityXPCRequest(requestIdentifier: UUID())
        )

        let signing = BrewMDMRootHelperDeviceIdentityXPCService(
            service: BrewMDMRootHelperDeviceIdentityService(
                authorizer: DeviceIdentityAuthorizerFixture(result: true),
                custody: DeviceIdentityUnavailableCustody(error: .signingFailed),
                logger: logger
            ),
            peer: fixturePeer
        )
        _ = await signReply(
            from: signing,
            request: BrewMDMRootHelperDeviceIdentityXPCRequest(
                requestIdentifier: UUID(),
                purpose: .deviceAuthenticationV2,
                message: Data("closed signing request".utf8)
            )
        )

        #expect(logger.records == [
            BrewMDMEndpointLogRecord(
                component: .rootHelper,
                event: .rootHelperRequestRefused,
                stage: .deviceIdentity,
                cause: .denied
            ),
            BrewMDMEndpointLogRecord(
                component: .rootHelper,
                event: .rootHelperRequestRefused,
                cause: .invalidRequest
            ),
            BrewMDMEndpointLogRecord(
                component: .rootHelper,
                event: .rootHelperRequestRefused,
                stage: .deviceIdentity,
                cause: .custodyUnavailable,
                errorType: .identityCustodyUnavailable
            ),
            BrewMDMEndpointLogRecord(
                component: .rootHelper,
                event: .rootHelperRequestRefused,
                stage: .deviceSign,
                cause: .signingFailed,
                errorType: .identitySigningFailed
            ),
        ])
    }
}

private struct SigningInfoFixture: BrewMDMSelfSigningInfoProviding {
    let result: Result<BrewMDMSelfSigningInfo, Error>

    init(_ value: BrewMDMSelfSigningInfo) {
        result = .success(value)
    }

    init(error: Error) {
        result = .failure(error)
    }

    func selfSigningInfo() throws -> BrewMDMSelfSigningInfo {
        try result.get()
    }
}

private enum SigningInfoFixtureError: Error {
    case failed
}

private let fixturePeer = BrewMDMTrustedPeerIdentity(
    effectiveUserIdentifier: 501,
    effectiveGroupIdentifier: 20,
    processIdentifier: 42,
    auditSessionIdentifier: 7
)

private final class RecordingAuthorizer: BrewMDMRootHelperAuthorizing, @unchecked Sendable {
    private let result: Bool
    private(set) var callCount = 0
    private(set) var observedPeers: [BrewMDMTrustedPeerIdentity] = []

    init(result: Bool) {
        self.result = result
    }

    func authorize(_ peer: BrewMDMTrustedPeerIdentity, for operation: BrewMDMRootHelperOperation) -> Bool {
        callCount += 1
        observedPeers.append(peer)
        return result
    }
}

private final class ReplyOutcomes: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var values: [BrewMDMRootHelperOutcome] = []

    func append(_ value: BrewMDMRootHelperOutcome) {
        lock.lock()
        values.append(value)
        lock.unlock()
    }
}

private final class RecordingStatusOperation: BrewMDMRootHelperStatusPerforming, @unchecked Sendable {
    private(set) var callCount = 0

    func performStatus() -> BrewMDMRootHelperOutcome {
        callCount += 1
        return .available
    }
}

private final class EndpointLogRecorder: BrewMDMEndpointLogging, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [BrewMDMEndpointLogRecord] = []

    var records: [BrewMDMEndpointLogRecord] {
        lock.withLock { stored }
    }

    func record(_ record: BrewMDMEndpointLogRecord) {
        lock.withLock { stored.append(record) }
    }
}

private final class DeviceIdentityAuthorizerFixture: BrewMDMRootHelperDeviceIdentityAuthorizing,
    @unchecked Sendable
{
    private let result: @Sendable (
        BrewMDMTrustedPeerIdentity,
        BrewMDMRootHelperDeviceIdentityOperation,
        BrewMDMRootHelperDeviceIdentitySigningPurpose?
    ) -> Bool

    init(result: Bool) {
        self.result = { _, _, _ in result }
    }

    init(
        result: @escaping @Sendable (
            BrewMDMTrustedPeerIdentity,
            BrewMDMRootHelperDeviceIdentityOperation,
            BrewMDMRootHelperDeviceIdentitySigningPurpose?
        ) -> Bool
    ) {
        self.result = result
    }

    func authorize(
        peer: BrewMDMTrustedPeerIdentity,
        operation: BrewMDMRootHelperDeviceIdentityOperation,
        purpose: BrewMDMRootHelperDeviceIdentitySigningPurpose?
    ) -> Bool {
        result(peer, operation, purpose)
    }
}

private final class DeviceIdentityUnavailableCustody: BrewMDMRootHelperDeviceIdentityCustody,
    @unchecked Sendable
{
    private let error: any Error
    private(set) var callCount = 0

    init(error: BrewMDMRootHelperDeviceIdentityCustodyError = .custodyUnavailable) {
        self.error = error
    }

    init(probeFailure: BrewMDMSystemKeychainDeviceIdentityRecoveryFailure) {
        error = probeFailure
    }

    func identity() throws -> BrewMDMRootHelperDeviceIdentityResult {
        callCount += 1
        throw error
    }

    func sign(
        message _: Data,
        purpose _: BrewMDMRootHelperDeviceIdentitySigningPurpose
    ) throws -> BrewMDMRootHelperDeviceIdentitySigningResult {
        callCount += 1
        throw error
    }
}

private final class DeviceIdentityKeyRecoveryFixture: @unchecked Sendable {
    let existingKey: String?
    private let signingStatus: OSStatus?
    private(set) var verifiedKeys = [String]()
    private(set) var deletedKeys = [String]()
    private(set) var createCount = 0
    private(set) var recoveryCount = 0

    init(existingKey: String?, signingStatus: OSStatus? = nil) {
        self.existingKey = existingKey
        self.signingStatus = signingStatus
    }

    func verify(_ key: String) throws {
        verifiedKeys.append(key)
        if let signingStatus {
            throw BrewMDMSystemKeychainDeviceIdentityRecoveryFailure
                .signingStatus(signingStatus)
        }
    }

    func delete(_ key: String) {
        deletedKeys.append(key)
    }

    func create() -> String {
        createCount += 1
        return "fresh"
    }

    func recordRecovery() {
        recoveryCount += 1
    }
}

private func identityReply(
    from service: BrewMDMRootHelperDeviceIdentityXPCService,
    request: BrewMDMRootHelperDeviceIdentityXPCRequest
) async -> BrewMDMRootHelperDeviceIdentityXPCReply {
    await withCheckedContinuation { continuation in
        service.identity(request) { continuation.resume(returning: $0) }
    }
}

private func signReply(
    from service: BrewMDMRootHelperDeviceIdentityXPCService,
    request: BrewMDMRootHelperDeviceIdentityXPCRequest
) async -> BrewMDMRootHelperDeviceIdentityXPCReply {
    await withCheckedContinuation { continuation in
        service.sign(request) { continuation.resume(returning: $0) }
    }
}
