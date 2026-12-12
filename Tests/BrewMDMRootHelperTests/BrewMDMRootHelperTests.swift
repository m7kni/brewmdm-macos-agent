// The authority-boundary fixtures intentionally remain in one target-local file.
// swiftlint:disable file_length
import Foundation
import Testing
import XCTest
import CryptoKit
import BrewMDMLogging
import BrewMDMProtocol
@testable import BrewMDMRootHelper
@testable import BrewMDMXPC

@Suite("root helper authority boundary")
struct BrewMDMRootHelperTests {
    @Test("only the test package carries the stage enrollment-response root")
    func packagedEnrollmentResponseRootsAreVariantIsolated() throws {
        #expect(BrewMDMPackagedEnrollmentResponseSigningRoots.production.isEmpty)
        let source = try String(contentsOf: URL(filePath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "Sources/BrewMDMRootHelper/PackagedEnrollmentResponseSigningRoots.swift"),
            encoding: .utf8)
        #expect(source.contains("#if " + "BREWMDM_BUILD_" + "VARIANT_TEST"))
        #expect(source.contains("epoch: 1"))
        #expect(source.contains("eligibility: \"test-only\""))
        let encoded =
            "BMb3NFDW8w9t9K9GROxOwcHNmSHx3JiZAkjMS-rFEePWSlxQzQO2XNZjBTeci2kWasXeeanlPUfVZUiVvZOz6Ao"
        #expect(source.contains(encoded))
        let publicKey = try DeviceAuthenticationProtocolV2.decodeCanonicalBase64URL(
            encoded,
            expectedByteCount: DeviceAuthenticationV2Limits.publicKeyBytes
        )
        #expect(
            DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
                Data(SHA256.hash(data: publicKey))
            ) == "I6Vj8FPXbE8g2O2gOblhJ_v7yz5b6GDgbuorQly_No8"
        )
    }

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
            ]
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

    @Test("the structured prepare endpoint returns helper-built signed frames")
    func prepareEndpointUsesStructuredSigner() async throws {
        let fixture = try PrepareBindingDirectoryFixture()
        let custody = DeviceIdentitySigningCustodyFixture()
        let service = BrewMDMRootHelperDeviceIdentityXPCService(
            service: BrewMDMRootHelperDeviceIdentityService(
                authorizer: DeviceIdentityAuthorizerFixture(result: true),
                custody: custody,
                prepareSigner: BrewMDMPreauthorisedPrepareSigner(
                    custody: custody,
                    bindingStore: fixture.store(),
                    epochProvider: StaticPrepareEpochProvider([7, 3])
                ),
                logger: BrewMDMDiscardingEndpointLogger()
            ),
            peer: fixturePeer
        )
        let identifier = UUID()
        let coordinate = try BrewMDMPreauthorisedPrepareRequest(
            mode: .first,
            instanceId: "11111111-1111-4111-8111-111111111111",
            authorizationId: "22222222-2222-4222-8222-222222222222",
            endpointUpdateVariant: "test",
            proposedDeviceName: "Build Mac",
            requestNonce: Data(repeating: 0x21, count: 32),
            capability: Data(repeating: 0x41, count: 32)
        )

        let reply = await prepareReply(
            from: service,
            request: BrewMDMRootHelperDeviceIdentityXPCRequest(
                requestIdentifier: identifier,
                prepareRequest: coordinate
            )
        )
        let result = try BrewMDMRootHelperDeviceIdentityReplyValidator.validatePrepareSignature(
            reply,
            for: identifier,
            request: coordinate
        )
        #expect(result.declaredEpochs == [7, 3])
    }

    @Test("prepare refusal keeps the generic XPC failure but logs only a phase and safe class")
    func prepareRefusalRecordsBoundedDiagnostic() async throws {
        let request = try BrewMDMPreauthorisedPrepareRequest(
            mode: .first,
            instanceId: "11111111-1111-4111-8111-111111111111",
            authorizationId: "22222222-2222-4222-8222-222222222222",
            endpointUpdateVariant: "test",
            proposedDeviceName: "Synthetic diagnostic device",
            requestNonce: Data(repeating: 0x21, count: 32),
            capability: Data(repeating: 0x41, count: 32)
        )
        struct Failure {
            let custody: any BrewMDMRootHelperDeviceIdentityCustody
            let epochs: any BrewMDMPreauthorisedPrepareEpochProviding
            let diagnostic: String
        }

        let failures = [
            Failure(
                custody: DeviceIdentityUnavailableCustody(probeFailure: .signingStatus(-34567)),
                epochs: StaticPrepareEpochProvider([7]),
                diagnostic: "stage=prepare-identity cause=signing-failed error-type=keychain-signing-probe"
            ),
            Failure(
                custody: DeviceIdentitySigningCustodyFixture(),
                epochs: FailingPrepareEpochProvider(),
                diagnostic: "stage=prepare-response-trust cause=signing-failed error-type=unclassified"
            ),
        ]

        for failure in failures {
            let (custody, epochs) = (failure.custody, failure.epochs)
            let diagnostic = failure.diagnostic
            let fixture = try PrepareBindingDirectoryFixture()
            let logger = EndpointLogRecorder()
            let service = BrewMDMRootHelperDeviceIdentityXPCService(
                service: BrewMDMRootHelperDeviceIdentityService(
                    authorizer: DeviceIdentityAuthorizerFixture(result: true),
                    custody: custody,
                    prepareSigner: BrewMDMPreauthorisedPrepareSigner(
                        custody: custody,
                        bindingStore: fixture.store(),
                        epochProvider: epochs
                    ),
                    logger: logger
                ),
                peer: fixturePeer
            )
            let identifier = UUID()
            let reply = await prepareReply(
                from: service,
                request: BrewMDMRootHelperDeviceIdentityXPCRequest(
                    requestIdentifier: identifier,
                    prepareRequest: request
                )
            )
            #expect(reply.requestIdentifier == identifier)
            #expect(reply.outcome == .signingFailed)
            #expect(reply.custodyIdentifier == nil)
            #expect(reply.publicKeyX963 == nil)
            #expect(reply.signatureP1363 == nil)
            #expect(reply.signedFrames == nil)
            #expect(throws: BrewMDMRootHelperDeviceIdentityClientError.signingFailed) {
                try BrewMDMRootHelperDeviceIdentityReplyValidator.validatePrepareSignature(
                    reply, for: identifier, request: request
                )
            }
            #expect(!FileManager.default.fileExists(atPath: fixture.binding.path))
            #expect(logger.records.map(\.message) == ["event=root-helper-request-refused \(diagnostic)"])
        }
    }

    @Test("recover without a stored binding is attributed to the absent binding, not a generic signing refusal")
    func prepareRecoverWithoutBindingRecordsAbsentClass() async throws {
        // A first attempt that never persisted a binding leaves nothing to recover. The
        // helper must still refuse with the generic XPC outcome, but its log has to say why.
        let request = try BrewMDMPreauthorisedPrepareRequest(
            mode: .recover,
            instanceId: "11111111-1111-4111-8111-111111111111",
            authorizationId: "22222222-2222-4222-8222-222222222222",
            endpointUpdateVariant: "test",
            proposedDeviceName: "Synthetic diagnostic device",
            requestNonce: Data(repeating: 0x21, count: 32),
            capability: nil
        )
        let fixture = try PrepareBindingDirectoryFixture()
        let custody = DeviceIdentitySigningCustodyFixture()
        let logger = EndpointLogRecorder()
        let service = BrewMDMRootHelperDeviceIdentityXPCService(
            service: BrewMDMRootHelperDeviceIdentityService(
                authorizer: DeviceIdentityAuthorizerFixture(result: true),
                custody: custody,
                prepareSigner: BrewMDMPreauthorisedPrepareSigner(
                    custody: custody,
                    bindingStore: fixture.store(),
                    epochProvider: StaticPrepareEpochProvider([7])
                ),
                logger: logger
            ),
            peer: fixturePeer
        )
        let identifier = UUID()
        let reply = await prepareReply(
            from: service,
            request: BrewMDMRootHelperDeviceIdentityXPCRequest(
                requestIdentifier: identifier,
                prepareRequest: request
            )
        )
        #expect(reply.outcome == .signingFailed)
        #expect(reply.signatureP1363 == nil)
        #expect(reply.signedFrames == nil)
        #expect(!FileManager.default.fileExists(atPath: fixture.binding.path))
        let refusal = "event=root-helper-request-refused stage=prepare-binding cause=signing-failed"
        #expect(logger.records.map(\.message) == ["\(refusal) error-type=prepare-binding-absent"])
    }

    @Test("prepare release refusal reports the binding error class without releasing custody",
          arguments: [false, true])
    func prepareReleaseRefusalRecordsBoundedDiagnostic(blockedLock: Bool) async throws {
        let fixture = try PrepareBindingDirectoryFixture()
        let sentinel = Data("synthetic unreleased binding".utf8)
        try sentinel.write(to: fixture.binding)
        // With no terminal record the store must refuse release. A directory at
        // the lock path instead makes the store fail before it checks the record.
        if blockedLock {
            let lock = fixture.directory.appending(path: BrewMDMPreauthorisedCustodyLayout.prepareLockName)
            try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: false)
        }
        let trustFixture = try EnrollmentResponseTrustDirectoryFixture()
        let custody = DeviceIdentityUnavailableCustody()
        let logger = EndpointLogRecorder()
        let service = BrewMDMRootHelperDeviceIdentityXPCService(
            service: BrewMDMRootHelperDeviceIdentityService(
                authorizer: DeviceIdentityAuthorizerFixture(result: true),
                custody: custody,
                prepareVerifier: BrewMDMPreauthorisedResponseVerifier(
                    trust: trustFixture.store(roots: []),
                    bindingStore: fixture.store()
                ),
                logger: logger
            ),
            peer: fixturePeer
        )
        let identifier = UUID()
        let request = BrewMDMRootHelperDeviceIdentityXPCRequest(
            releasePrepareBindingAfterTerminal: identifier
        )
        let reply: BrewMDMRootHelperDeviceIdentityXPCReply = await withCheckedContinuation { continuation in
            service.releasePrepareBindingAfterTerminal(request) { continuation.resume(returning: $0) }
        }

        #expect(throws: BrewMDMRootHelperDeviceIdentityClientError.custodyUnavailable) {
            try BrewMDMRootHelperDeviceIdentityReplyValidator.validatePrepareRelease(reply, for: identifier)
        }
        #expect(custody.callCount == 0)
        #expect(try Data(contentsOf: fixture.binding) == sentinel)
        let errorClass = blockedLock ? "prepare-binding-persistence" : "prepare-binding-conflict"
        let refusal = "event=root-helper-request-refused stage=prepare-release cause=custody-unavailable"
        #expect(logger.records.map(\.message) == ["\(refusal) error-type=\(errorClass)"])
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

@Suite("root-helper structured pre-authorised prepare signing")
struct BrewMDMPreauthorisedPrepareSigningTests {
    @Test("helper derives protected frames and preserves its binding nonce across restart")
    func helperOwnsEpochsAndDurableAttemptNonce() throws {
        let fixture = try PrepareBindingDirectoryFixture()
        let custody = DeviceIdentitySigningCustodyFixture()
        let request = try prepareRequest(requestNonceByte: 0x21)
        let forgedDaemonArrays: [[UInt64]] = [[], [1, 2], [1], [99]]

        var first: BrewMDMPreauthorisedPrepareSigningResult?
        for _ in forgedDaemonArrays {
            let signer = BrewMDMPreauthorisedPrepareSigner(
                custody: custody,
                bindingStore: fixture.store(),
                epochProvider: StaticPrepareEpochProvider([7, 3])
            )
            let result = try signer.sign(request)
            let parsed = try PreauthorisedEnrollmentProtocolV2.parseRequestSignedBytes(
                result.signedFrames
            )
            #expect(
                (parsed["trustedResponseSigningEpochs"] as? [NSNumber])?.map(\.uint64Value)
                    == [7, 3]
            )
            #expect(
                parsed["requestNonce"] as? String
                    == DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(request.requestNonce)
            )
            if let first {
                #expect(result.prepareAttemptNonce == first.prepareAttemptNonce)
            } else {
                first = result
            }
        }
    }

    @Test("recover keeps the durable binding and emits an empty capability frame")
    func recoverUsesExistingBinding() throws {
        let fixture = try PrepareBindingDirectoryFixture()
        let custody = DeviceIdentitySigningCustodyFixture()
        let signer = BrewMDMPreauthorisedPrepareSigner(
            custody: custody,
            bindingStore: fixture.store(),
            epochProvider: StaticPrepareEpochProvider([7, 3])
        )
        let first = try signer.sign(prepareRequest(requestNonceByte: 0x21))
        let recover = try signer.sign(BrewMDMPreauthorisedPrepareRequest(
            mode: .recover,
            instanceId: "11111111-1111-4111-8111-111111111111",
            authorizationId: "22222222-2222-4222-8222-222222222222",
            endpointUpdateVariant: "test",
            proposedDeviceName: "Build Mac",
            requestNonce: Data(repeating: 0x22, count: 32),
            capability: nil
        ))
        let parsed = try PreauthorisedEnrollmentProtocolV2.parseRequestSignedBytes(
            recover.signedFrames
        )

        #expect(recover.prepareAttemptNonce == first.prepareAttemptNonce)
        #expect(parsed["prepareMode"] as? String == "recover")
        #expect(parsed["preAuthorization"] == nil)
    }

    @Test("reconciliation reuses the durable binding and emits the dedicated signed route")
    func reconciliationUsesExistingBinding() throws {
        let fixture = try PrepareBindingDirectoryFixture()
        let custody = DeviceIdentitySigningCustodyFixture()
        let signer = BrewMDMPreauthorisedPrepareSigner(
            custody: custody,
            bindingStore: fixture.store(),
            epochProvider: StaticPrepareEpochProvider([7, 3])
        )
        let first = try signer.sign(prepareRequest(requestNonceByte: 0x21))
        let reconcile = try signer.sign(BrewMDMPreauthorisedPrepareRequest(
            mode: .reconcile,
            instanceId: "11111111-1111-4111-8111-111111111111",
            authorizationId: "22222222-2222-4222-8222-222222222222",
            endpointUpdateVariant: "test",
            proposedDeviceName: "Build Mac",
            requestNonce: Data(repeating: 0x23, count: 32),
            capability: nil
        ))
        let parsed = try PreauthorisedEnrollmentProtocolV2.parseRequestSignedBytes(
            reconcile.signedFrames
        )

        #expect(reconcile.prepareAttemptNonce == first.prepareAttemptNonce)
        #expect(parsed["messageType"] as? String == "preauthorized-reconciliation-request")
        #expect(parsed["prepareMode"] == nil)
        #expect(parsed["preAuthorization"] == nil)
        let publicKey = try P256.Signing.PublicKey(
            x963Representation: reconcile.publicKeyX963
        )
        let signature = try P256.Signing.ECDSASignature(
            rawRepresentation: reconcile.signatureP1363
        )
        #expect(publicKey.isValidSignature(signature, for: reconcile.signedFrames))
    }

    @Test("recover cannot create a binding and a changed coordinate cannot replace one")
    func recoveryRequiresExactExistingBinding() throws {
        let fixture = try PrepareBindingDirectoryFixture()
        let custody = DeviceIdentitySigningCustodyFixture()
        let signer = makeSigner(custody: custody, fixture: fixture)
        let recover = try BrewMDMPreauthorisedPrepareRequest(
            mode: .recover,
            instanceId: "11111111-1111-4111-8111-111111111111",
            authorizationId: "22222222-2222-4222-8222-222222222222",
            endpointUpdateVariant: "test",
            proposedDeviceName: "Build Mac",
            requestNonce: Data(repeating: 0x22, count: 32),
            capability: nil
        )
        #expect(throws: BrewMDMPreauthorisedPrepareBindingError.absent) {
            try signer.sign(recover)
        }

        _ = try signer.sign(prepareRequest(requestNonceByte: 0x21))
        let substituted = try BrewMDMPreauthorisedPrepareRequest(
            mode: .recover,
            instanceId: recover.instanceId,
            authorizationId: "33333333-3333-4333-8333-333333333333",
            endpointUpdateVariant: recover.endpointUpdateVariant,
            proposedDeviceName: recover.proposedDeviceName,
            requestNonce: recover.requestNonce,
            capability: nil
        )
        #expect(throws: BrewMDMPreauthorisedPrepareBindingError.conflict) {
            try signer.sign(substituted)
        }
    }

    @Test("signed prepare persists and reopens both helper records under the custody layout")
    func signedPrepareUsesCustodyLayout() throws {
        let fixture = try PrepareBindingDirectoryFixture(directoryMode: 0o1770)
        let responseKey = P256.Signing.PrivateKey()
        let root = EnrollmentResponseSigningRootV1(
            epoch: 7,
            eligibility: "test-only",
            publicKey: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(responseKey.publicKey.x963Representation)
        )
        let epochProvider = DarwinBrewMDMEnrollmentResponseTrustStore(
            packageRoots: [root], eligibility: "test-only", testDirectory: fixture.directory.path,
            directoryOwner: geteuid(), directoryGroup: getegid(), directoryMode: 0o1770,
            fileOwner: geteuid(), fileGroup: getegid()
        )
        let custody = DeviceIdentitySigningCustodyFixture()
        let signer = BrewMDMPreauthorisedPrepareSigner(
            custody: custody, bindingStore: fixture.store(), epochProvider: epochProvider
        )
        let first = try signer.sign(prepareRequest(requestNonceByte: 0x21))
        let restarted = BrewMDMPreauthorisedPrepareSigner(
            custody: custody, bindingStore: fixture.store(), epochProvider: epochProvider
        )
        let second = try restarted.sign(prepareRequest(requestNonceByte: 0x22))
        #expect(first.declaredEpochs == [7])
        #expect(second.prepareAttemptNonce == first.prepareAttemptNonce)
        #expect(second.signedFrames != first.signedFrames)
        let key = try P256.Signing.PublicKey(x963Representation: second.publicKeyX963)
        let signature = try P256.Signing.ECDSASignature(rawRepresentation: second.signatureP1363)
        #expect(key.isValidSignature(signature, for: second.signedFrames))
        let trust = fixture.directory.appending(path: "enrollment-response-trust.v1")
        for file in [fixture.binding, trust] {
            var record = stat()
            try #require(lstat(file.path, &record) == 0)
            #expect(record.st_mode & 0o7777 == 0o600)
        }
    }

    @Test("unavailable epochs cannot create a durable prepare binding")
    func unavailableEpochsLeaveNoBinding() throws {
        let fixture = try PrepareBindingDirectoryFixture()
        let custody = DeviceIdentitySigningCustodyFixture()
        let signer = BrewMDMPreauthorisedPrepareSigner(
            custody: custody,
            bindingStore: fixture.store(),
            epochProvider: StaticPrepareEpochProvider([])
        )

        #expect(throws: BrewMDMPreauthorisedPrepareBindingError.unavailable) {
            try signer.sign(prepareRequest(requestNonceByte: 0x21))
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.binding.path))
    }

    @Test("tampered or metadata-substituted binding records fail closed")
    func bindingRecordIntegrityAndMetadataAreEnforced() throws {
        let custody = DeviceIdentitySigningCustodyFixture()

        let tampered = try PrepareBindingDirectoryFixture()
        _ = try makeSigner(custody: custody, fixture: tampered)
            .sign(prepareRequest(requestNonceByte: 0x21))
        var bytes = try Data(contentsOf: tampered.binding)
        bytes[bytes.index(before: bytes.endIndex)] ^= 0xff
        try bytes.write(to: tampered.binding)
        #expect(throws: BrewMDMPreauthorisedPrepareBindingError.corrupt) {
            try makeSigner(custody: custody, fixture: tampered)
                .sign(prepareRequest(requestNonceByte: 0x22))
        }

        let wrongMode = try PrepareBindingDirectoryFixture()
        _ = try makeSigner(custody: custody, fixture: wrongMode)
            .sign(prepareRequest(requestNonceByte: 0x21))
        #expect(chmod(wrongMode.binding.path, 0o644) == 0)
        #expect(throws: BrewMDMPreauthorisedPrepareBindingError.unsafeRecord) {
            try makeSigner(custody: custody, fixture: wrongMode)
                .sign(prepareRequest(requestNonceByte: 0x22))
        }

        let hardLinked = try PrepareBindingDirectoryFixture()
        _ = try makeSigner(custody: custody, fixture: hardLinked)
            .sign(prepareRequest(requestNonceByte: 0x21))
        let secondName = hardLinked.directory.appending(path: "binding-link")
        #expect(link(hardLinked.binding.path, secondName.path) == 0)
        #expect(throws: BrewMDMPreauthorisedPrepareBindingError.unsafeRecord) {
            try makeSigner(custody: custody, fixture: hardLinked)
                .sign(prepareRequest(requestNonceByte: 0x22))
        }
    }

    @Test("a pre-existing unsafe lock is refused without being repaired")
    func prepareBindingRefusesUnsafeExistingLock() throws {
        let fixture = try PrepareBindingDirectoryFixture()
        let lock = fixture.directory.appending(path: ".preauthorised-prepare-binding.v1.lock")
        #expect(FileManager.default.createFile(atPath: lock.path, contents: Data()))
        #expect(chmod(lock.path, 0o644) == 0)

        #expect(throws: BrewMDMPreauthorisedPrepareBindingError.persistence) {
            try makeSigner(custody: DeviceIdentitySigningCustodyFixture(), fixture: fixture)
                .sign(prepareRequest(requestNonceByte: 0x21))
        }

        var status = stat()
        #expect(lstat(lock.path, &status) == 0)
        #expect((status.st_mode & 0o7777) == 0o644)
    }

    @Test("a hard-linked lock is refused without changing the linked inode")
    func prepareBindingRefusesHardLinkedLock() throws {
        let fixture = try PrepareBindingDirectoryFixture()
        let retained = fixture.directory.appending(path: "retained-file")
        let lock = fixture.directory.appending(path: ".preauthorised-prepare-binding.v1.lock")
        #expect(FileManager.default.createFile(atPath: retained.path, contents: Data("retained".utf8)))
        #expect(chmod(retained.path, 0o644) == 0)
        #expect(link(retained.path, lock.path) == 0)

        #expect(throws: BrewMDMPreauthorisedPrepareBindingError.persistence) {
            try makeSigner(custody: DeviceIdentitySigningCustodyFixture(), fixture: fixture)
                .sign(prepareRequest(requestNonceByte: 0x21))
        }

        var status = stat()
        #expect(lstat(retained.path, &status) == 0)
        #expect(status.st_nlink == 2)
        #expect((status.st_mode & 0o7777) == 0o644)
        #expect(try Data(contentsOf: retained) == Data("retained".utf8))
    }

    private func makeSigner(
        custody: DeviceIdentitySigningCustodyFixture,
        fixture: PrepareBindingDirectoryFixture
    ) -> BrewMDMPreauthorisedPrepareSigner {
        BrewMDMPreauthorisedPrepareSigner(
            custody: custody,
            bindingStore: fixture.store(),
            epochProvider: StaticPrepareEpochProvider([7, 3])
        )
    }

    private func prepareRequest(requestNonceByte: UInt8) throws
        -> BrewMDMPreauthorisedPrepareRequest
    {
        try BrewMDMPreauthorisedPrepareRequest(
            mode: .first,
            instanceId: "11111111-1111-4111-8111-111111111111",
            authorizationId: "22222222-2222-4222-8222-222222222222",
            endpointUpdateVariant: "test",
            proposedDeviceName: "Build Mac",
            requestNonce: Data(repeating: requestNonceByte, count: 32),
            capability: Data(repeating: 0x41, count: 32)
        )
    }
}

@Suite("root-helper enrollment response trust")
struct BrewMDMEnrollmentResponseTrustTests {
    @Test("package roots bootstrap a monotonic union that survives package rollback")
    func packageBootstrapIsUnionNeverReplace() throws {
        let fixture = try EnrollmentResponseTrustDirectoryFixture()
        let firstKey = P256.Signing.PrivateKey()
        let secondKey = P256.Signing.PrivateKey()

        #expect(try fixture.store(roots: [root(epoch: 3, key: firstKey)]).declaredEpochs() == [3])
        #expect(
            try fixture.store(roots: [root(epoch: 7, key: secondKey)]).declaredEpochs()
                == [7, 3]
        )
        #expect(try fixture.store(roots: [root(epoch: 3, key: firstKey)]).declaredEpochs() == [7, 3])
    }

    @Test("record fsync boundary crashes restart on exactly the old complete trust set")
    func recordFsyncBoundaryCrashesPreserveOneCompleteSet() throws {
        for point in BrewMDMEnrollmentResponseTrustPersistenceFaultPoint.allCases {
            let fixture = try EnrollmentResponseTrustDirectoryFixture()
            let oldKey = P256.Signing.PrivateKey()
            let newKey = P256.Signing.PrivateKey()
            #expect(try fixture.store(roots: [root(epoch: 3, key: oldKey)]).declaredEpochs() == [3])
            let oldRecord = try Data(contentsOf: fixture.record)

            #expect(
                try EnrollmentResponseTrustCrashHelper.run(
                    directory: fixture.directory,
                    point: point,
                    publicKey: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
                        newKey.publicKey.x963Representation
                    )
                ) == 91
            )

            #expect(try Data(contentsOf: fixture.record) == oldRecord)
            #expect(try fixture.store(roots: [root(epoch: 3, key: oldKey)]).declaredEpochs() == [3])
            #expect(
                try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path)
                    .filter { $0.contains(".tmp.") }
                    .count == 1
            )
        }
    }

    @Test("empty, cross-variant, conflicting, and corrupt roots fail closed")
    func unsafeTrustCannotBeDeclared() throws {
        let empty = try EnrollmentResponseTrustDirectoryFixture()
        #expect(throws: BrewMDMEnrollmentResponseTrustError.unavailable) {
            try empty.store(roots: []).declaredEpochs()
        }

        let crossVariant = try EnrollmentResponseTrustDirectoryFixture()
        let testKey = P256.Signing.PrivateKey()
        #expect(throws: BrewMDMEnrollmentResponseTrustError.unavailable) {
            try crossVariant.store(roots: [root(epoch: 3, eligibility: "test-only", key: testKey)])
                .declaredEpochs()
        }

        let conflict = try EnrollmentResponseTrustDirectoryFixture()
        let firstKey = P256.Signing.PrivateKey()
        let secondKey = P256.Signing.PrivateKey()
        _ = try conflict.store(roots: [root(epoch: 3, key: firstKey)]).declaredEpochs()
        #expect(throws: BrewMDMEnrollmentResponseTrustError.conflict) {
            try conflict.store(roots: [root(epoch: 3, key: secondKey)]).declaredEpochs()
        }

        var bytes = try Data(contentsOf: conflict.record)
        bytes[bytes.index(before: bytes.endIndex)] ^= 0xff
        try bytes.write(to: conflict.record)
        #expect(throws: BrewMDMEnrollmentResponseTrustError.corrupt) {
            try conflict.store(roots: [root(epoch: 3, key: firstKey)]).declaredEpochs()
        }
    }

    @Test("unsafe existing lock metadata is refused without mutation")
    func unsafeExistingLockIsNotRepaired() throws {
        let fixture = try EnrollmentResponseTrustDirectoryFixture()
        let lock = fixture.directory.appending(path: ".enrollment-response-trust.v1.lock")
        #expect(FileManager.default.createFile(atPath: lock.path, contents: Data()))
        #expect(chmod(lock.path, 0o644) == 0)

        #expect(throws: BrewMDMEnrollmentResponseTrustError.persistence) {
            try fixture.store(roots: [root(epoch: 3, key: P256.Signing.PrivateKey())])
                .declaredEpochs()
        }

        var status = stat()
        #expect(lstat(lock.path, &status) == 0)
        #expect((status.st_mode & 0o7777) == 0o644)
    }

    @Test("hard-linked lock is refused without changing the linked inode")
    func hardLinkedLockIsNotMutated() throws {
        let fixture = try EnrollmentResponseTrustDirectoryFixture()
        let retained = fixture.directory.appending(path: "retained-file")
        let lock = fixture.directory.appending(path: ".enrollment-response-trust.v1.lock")
        #expect(FileManager.default.createFile(atPath: retained.path, contents: Data("retained".utf8)))
        #expect(chmod(retained.path, 0o644) == 0)
        #expect(link(retained.path, lock.path) == 0)

        #expect(throws: BrewMDMEnrollmentResponseTrustError.persistence) {
            try fixture.store(roots: [root(epoch: 3, key: P256.Signing.PrivateKey())])
                .declaredEpochs()
        }

        var status = stat()
        #expect(lstat(retained.path, &status) == 0)
        #expect(status.st_nlink == 2)
        #expect((status.st_mode & 0o7777) == 0o644)
        #expect(try Data(contentsOf: retained) == Data("retained".utf8))
    }

    @Test("verification accepts only the outstanding array and its durable pinned key")
    func responseVerificationFailsClosedOnUnknownEpoch() throws {
        let fixture = try EnrollmentResponseTrustDirectoryFixture()
        let trustedKey = P256.Signing.PrivateKey()
        let unknownKey = P256.Signing.PrivateKey()
        let store = fixture.store(roots: [root(epoch: 7, key: trustedKey)])
        #expect(try store.declaredEpochs() == [7])
        let expectation = try responseExpectation(declaredEpochs: [7])
        let verifier = BrewMDMPreauthorisedResponseVerifier(trust: store)

        let accepted = try verifier.verify(
            response(epoch: 7, serverKey: trustedKey, expectation: expectation),
            expectation: expectation
        )
        #expect(accepted["signingKeyEpoch"] as? NSNumber == 7)

        #expect(throws: BrewMDMEnrollmentResponseTrustError.unknownEpoch) {
            try verifier.verify(
                response(epoch: 9, serverKey: unknownKey, expectation: expectation),
                expectation: expectation
            )
        }
        let widened = try responseExpectation(declaredEpochs: [9, 7])
        #expect(throws: BrewMDMEnrollmentResponseTrustError.unknownEpoch) {
            try verifier.verify(
                response(epoch: 9, serverKey: unknownKey, expectation: widened),
                expectation: widened
            )
        }
    }

    @Test("a newly signed request replaces the in-memory response expectation")
    func signerRegistersOnlyTheLatestOutstandingNonce() throws {
        let trustFixture = try EnrollmentResponseTrustDirectoryFixture()
        let serverKey = P256.Signing.PrivateKey()
        let trust = trustFixture.store(roots: [root(epoch: 7, key: serverKey)])
        let bindingFixture = try PrepareBindingDirectoryFixture()
        let custody = DeviceIdentitySigningCustodyFixture()
        let outstanding = BrewMDMPreauthorisedOutstandingResponse()
        let signer = BrewMDMPreauthorisedPrepareSigner(
            custody: custody,
            bindingStore: bindingFixture.store(),
            epochProvider: trust,
            outstandingResponse: outstanding
        )
        let firstRequest = try prepareRequest(nonce: 0x21)
        let first = try signer.sign(firstRequest)
        let firstExpectation = try BrewMDMPreauthorisedResponseExpectation(
            request: firstRequest,
            publicKeyX963: first.publicKeyX963,
            prepareAttemptNonce: first.prepareAttemptNonce,
            declaredEpochs: first.declaredEpochs
        )
        let firstResponse = try response(
            epoch: 7,
            serverKey: serverKey,
            expectation: firstExpectation
        )
        let verifier = BrewMDMPreauthorisedResponseVerifier(
            trust: trust,
            outstanding: outstanding
        )
        #expect(throws: Never.self) { try verifier.verify(firstResponse) }

        _ = try signer.sign(prepareRequest(nonce: 0x22))
        #expect(throws: BrewMDMEnrollmentResponseTrustError.invalidResponse) {
            try verifier.verify(firstResponse)
        }
    }

    @Test("verified terminal response retains helper custody until durable terminal release")
    func verifiedTerminalResponseAwaitsDurableRelease() throws {
        let trustFixture = try EnrollmentResponseTrustDirectoryFixture()
        let serverKey = P256.Signing.PrivateKey()
        let trust = trustFixture.store(roots: [root(epoch: 7, key: serverKey)])
        let bindingFixture = try PrepareBindingDirectoryFixture()
        let bindingStore = bindingFixture.store()
        let custody = DeviceIdentitySigningCustodyFixture()
        let outstanding = BrewMDMPreauthorisedOutstandingResponse()
        let request = try prepareRequest(nonce: 0x41)
        let signed = try BrewMDMPreauthorisedPrepareSigner(
            custody: custody,
            bindingStore: bindingStore,
            epochProvider: trust,
            outstandingResponse: outstanding
        ).sign(request)
        #expect(FileManager.default.fileExists(atPath: bindingFixture.binding.path))
        let expectation = try BrewMDMPreauthorisedResponseExpectation(
            request: request,
            publicKeyX963: signed.publicKeyX963,
            prepareAttemptNonce: signed.prepareAttemptNonce,
            declaredEpochs: signed.declaredEpochs
        )
        let verifier = BrewMDMPreauthorisedResponseVerifier(
            trust: trust,
            outstanding: outstanding,
            bindingStore: bindingStore
        )

        _ = try verifier.verify(response(
            epoch: 7,
            serverKey: serverKey,
            expectation: expectation,
            disposition: "revoked"
        ))

        #expect(FileManager.default.fileExists(atPath: bindingFixture.binding.path))
        try verifier.releaseAfterDurableTerminal()
        #expect(!FileManager.default.fileExists(atPath: bindingFixture.binding.path))
    }

    private func root(
        epoch: UInt64,
        eligibility: String = "production",
        key: P256.Signing.PrivateKey
    ) -> EnrollmentResponseSigningRootV1 {
        EnrollmentResponseSigningRootV1(
            epoch: epoch,
            eligibility: eligibility,
            publicKey: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
                key.publicKey.x963Representation
            )
        )
    }

    private func responseExpectation(
        declaredEpochs: [UInt64]
    ) throws -> BrewMDMPreauthorisedResponseExpectation {
        let deviceKey = P256.Signing.PrivateKey()
        return try BrewMDMPreauthorisedResponseExpectation(
            request: BrewMDMPreauthorisedPrepareRequest(
                mode: .first,
                instanceId: "11111111-1111-4111-8111-111111111111",
                authorizationId: "22222222-2222-4222-8222-222222222222",
                endpointUpdateVariant: "production",
                proposedDeviceName: "Build Mac",
                requestNonce: Data(repeating: 0x21, count: 32),
                capability: Data(repeating: 0x41, count: 32)
            ),
            publicKeyX963: deviceKey.publicKey.x963Representation,
            prepareAttemptNonce: Data(repeating: 0x31, count: 32),
            declaredEpochs: declaredEpochs
        )
    }

    private func prepareRequest(nonce: UInt8) throws -> BrewMDMPreauthorisedPrepareRequest {
        try BrewMDMPreauthorisedPrepareRequest(
            mode: .first,
            instanceId: "11111111-1111-4111-8111-111111111111",
            authorizationId: "22222222-2222-4222-8222-222222222222",
            endpointUpdateVariant: "production",
            proposedDeviceName: "Build Mac",
            requestNonce: Data(repeating: nonce, count: 32),
            capability: Data(repeating: 0x41, count: 32)
        )
    }

    private func response(
        epoch: UInt64,
        serverKey: P256.Signing.PrivateKey,
        expectation: BrewMDMPreauthorisedResponseExpectation,
        disposition: String = "terminal-consumed"
    ) throws -> Data {
        let publicKey = expectation.publicKeyX963
        var value: [String: Any] = [
            "messageType": "preauthorized-prepare-created",
            "protocolVersion": 2,
            "serializerVersion": 1,
            "instanceId": expectation.instanceId,
            "authorizationId": expectation.authorizationId,
            "keyFingerprint": DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
                Data(SHA256.hash(data: publicKey))
            ),
            "prepareAttemptNonce": DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
                expectation.prepareAttemptNonce
            ),
            "requestNonce": DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
                expectation.requestNonce
            ),
            "endpointUpdateVariant": expectation.endpointUpdateVariant,
            "proposedDeviceName": expectation.proposedDeviceName,
            "publicKey": DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(publicKey),
            "requestMode": expectation.mode.rawValue,
            "prepareOutcome": "binding-committed",
            "disposition": disposition,
            "signingKeyEpoch": NSNumber(value: epoch),
            "serverSignature": try normalizedSignature(
                serverKey,
                message: Data("placeholder".utf8)
            ),
        ]
        let signed = try PreauthorisedEnrollmentProtocolV2.buildResponseSignedBytes(value)
        value["serverSignature"] = try normalizedSignature(serverKey, message: signed)
        return try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    }

    private func normalizedSignature(
        _ key: P256.Signing.PrivateKey,
        message: Data
    ) throws -> String {
        let raw = try key.signature(for: message).rawRepresentation
        return try DeviceAuthenticationProtocolV2.normalizeP1363Signature(
            DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(raw)
        )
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

private final class DeviceIdentitySigningCustodyFixture: BrewMDMRootHelperDeviceIdentityCustody,
    @unchecked Sendable
{
    private let key = P256.Signing.PrivateKey()

    func identity() throws -> BrewMDMRootHelperDeviceIdentityResult {
        BrewMDMRootHelperDeviceIdentityResult(
            custodyIdentifier: BrewMDMRootHelperDeviceIdentityContract.custodyIdentifier,
            publicKeyX963: key.publicKey.x963Representation
        )
    }

    func sign(
        message: Data,
        purpose _: BrewMDMRootHelperDeviceIdentitySigningPurpose
    ) throws -> BrewMDMRootHelperDeviceIdentitySigningResult {
        BrewMDMRootHelperDeviceIdentitySigningResult(
            custodyIdentifier: BrewMDMRootHelperDeviceIdentityContract.custodyIdentifier,
            publicKeyX963: key.publicKey.x963Representation,
            signatureP1363: try key.signature(for: message).rawRepresentation
        )
    }
}

private struct StaticPrepareEpochProvider: BrewMDMPreauthorisedPrepareEpochProviding {
    let values: [UInt64]

    init(_ values: [UInt64]) { self.values = values }

    func declaredEpochs() throws -> [UInt64] { values }
}

private struct FailingPrepareEpochProvider: BrewMDMPreauthorisedPrepareEpochProviding {
    func declaredEpochs() throws -> [UInt64] {
        throw NSError(domain: "synthetic-do-not-log", code: 9123)
    }
}

private final class PrepareBindingDirectoryFixture {
    let directory: URL
    let directoryMode: mode_t
    var binding: URL {
        directory.appending(path: "preauthorised-prepare-binding.v1")
    }

    init(directoryMode: mode_t = 0o700) throws {
        self.directoryMode = directoryMode
        directory = URL(filePath: "/private/tmp", directoryHint: .isDirectory).appending(
            path: "brewmdm-prepare-binding-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        guard chown(directory.path, geteuid(), getegid()) == 0,
              chmod(directory.path, directoryMode) == 0
        else { throw BrewMDMPreauthorisedPrepareBindingError.persistence }
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func store() -> DarwinBrewMDMPreauthorisedPrepareBindingStore {
        DarwinBrewMDMPreauthorisedPrepareBindingStore(
            testDirectory: directory.path,
            directoryOwner: geteuid(),
            directoryGroup: getegid(),
            directoryMode: directoryMode,
            fileOwner: geteuid(),
            fileGroup: getegid()
        )
    }
}

private enum EnrollmentResponseTrustCrashHelper {
    static let directoryVariable = "BREWMDM_TRUST_CRASH_DIRECTORY"
    static let pointVariable = "BREWMDM_TRUST_CRASH_POINT"
    static let publicKeyVariable = "BREWMDM_TRUST_CRASH_PUBLIC_KEY"

    static func run(
        directory: URL,
        point: BrewMDMEnrollmentResponseTrustPersistenceFaultPoint,
        publicKey: String
    ) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/xcrun")
        process.arguments = [
            "xctest",
            "-XCTest",
            "BrewMDMRootHelperTests.EnrollmentResponseTrustCrashHelperTests/testCrashAtRecordFsync",
            Bundle(for: EnrollmentResponseTrustCrashHelperTests.self).bundlePath,
        ]
        var environment = ProcessInfo.processInfo.environment
        environment[directoryVariable] = directory.path
        environment[pointVariable] = point.rawValue
        environment[publicKeyVariable] = publicKey
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationReason == .exit else {
            throw BrewMDMEnrollmentResponseTrustError.persistence
        }
        return process.terminationStatus
    }
}

final class EnrollmentResponseTrustCrashHelperTests: XCTestCase {
    func testCrashAtRecordFsync() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let directory = environment[EnrollmentResponseTrustCrashHelper.directoryVariable],
              let rawPoint = environment[EnrollmentResponseTrustCrashHelper.pointVariable],
              let point = BrewMDMEnrollmentResponseTrustPersistenceFaultPoint(rawValue: rawPoint),
              let publicKey = environment[EnrollmentResponseTrustCrashHelper.publicKeyVariable]
        else {
            throw XCTSkip("isolated trust-store crash helper only")
        }
        let systemCalls = DarwinBrewMDMEnrollmentResponseTrustStoreSystemCalls(
            fsync: { Darwin.fsync($0) },
            shouldInterrupt: { observed in
                if observed == point { _exit(91) }
                return false
            }
        )
        let store = DarwinBrewMDMEnrollmentResponseTrustStore(
            packageRoots: [EnrollmentResponseSigningRootV1(
                epoch: 7,
                eligibility: "production",
                publicKey: publicKey
            )],
            eligibility: "production",
            testDirectory: directory,
            directoryOwner: geteuid(),
            directoryGroup: getegid(),
            directoryMode: 0o700,
            fileOwner: geteuid(),
            fileGroup: getegid(),
            systemCalls: systemCalls
        )
        _ = try store.declaredEpochs()
        XCTFail("fault boundary returned instead of terminating the helper")
    }
}

private final class EnrollmentResponseTrustDirectoryFixture {
    let directory: URL
    var record: URL { directory.appending(path: "enrollment-response-trust.v1") }

    init() throws {
        directory = URL(filePath: "/private/tmp", directoryHint: .isDirectory).appending(
            path: "brewmdm-enrollment-response-trust-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        guard chown(directory.path, geteuid(), getegid()) == 0,
              chmod(directory.path, 0o700) == 0
        else { throw BrewMDMEnrollmentResponseTrustError.persistence }
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func store(
        roots: [EnrollmentResponseSigningRootV1],
        systemCalls: DarwinBrewMDMEnrollmentResponseTrustStoreSystemCalls = .live
    ) -> DarwinBrewMDMEnrollmentResponseTrustStore {
        DarwinBrewMDMEnrollmentResponseTrustStore(
            packageRoots: roots,
            eligibility: "production",
            testDirectory: directory.path,
            directoryOwner: geteuid(),
            directoryGroup: getegid(),
            directoryMode: 0o700,
            fileOwner: geteuid(),
            fileGroup: getegid(),
            systemCalls: systemCalls
        )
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

private func prepareReply(
    from service: BrewMDMRootHelperDeviceIdentityXPCService,
    request: BrewMDMRootHelperDeviceIdentityXPCRequest
) async -> BrewMDMRootHelperDeviceIdentityXPCReply {
    await withCheckedContinuation { continuation in
        service.prepareSign(request) { continuation.resume(returning: $0) }
    }
}
