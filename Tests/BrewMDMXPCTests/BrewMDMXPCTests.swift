import Foundation
import Security
import Testing
import CryptoKit
import BrewMDMProtocol
@testable import BrewMDMXPC

@Suite("typed root-helper XPC contract")
struct BrewMDMXPCTests {
    @Test("only the closed status operation can be encoded")
    func onlyStatusOperationIsAccepted() throws {
        let identifier = UUID()
        let request = BrewMDMRootHelperRequest(requestIdentifier: identifier)

        let encoded = try JSONEncoder().encode(request)
        let decoded = try JSONDecoder().decode(BrewMDMRootHelperRequest.self, from: encoded)

        #expect(decoded == request)
        #expect(BrewMDMRootHelperOperation(rawValue: "shell") == nil)
        #expect(BrewMDMRootHelperOperation(rawValue: "run") == nil)
        #expect(BrewMDMRootHelperOperation(rawValue: "path") == nil)
    }

    @Test("a substituted response is rejected before its result is used")
    func rejectsSubstitutedResponse() {
        let requested = UUID()
        let substituted = BrewMDMRootHelperReply(
            requestIdentifier: UUID(),
            outcome: .available
        )

        #expect(throws: BrewMDMRootHelperClientError.replyMismatch) {
            try BrewMDMRootHelperReplyValidator.validate(substituted, for: requested)
        }
    }

    @Test("a reply accepted for one request is rejected as replay for the next request")
    func rejectsReplayedResponse() throws {
        let originalRequest = UUID()
        let laterRequest = UUID()
        let reply = BrewMDMRootHelperReply(
            requestIdentifier: originalRequest,
            outcome: .available
        )

        #expect(try BrewMDMRootHelperReplyValidator.validate(reply, for: originalRequest) == .available)
        #expect(throws: BrewMDMRootHelperClientError.replyMismatch) {
            try BrewMDMRootHelperReplyValidator.validate(reply, for: laterRequest)
        }
    }

    @Test("a denied reply never discloses whether validation or authority failed")
    func deniedReplyIsNonEnumerating() throws {
        let identifier = UUID()
        let reply = BrewMDMRootHelperReply(requestIdentifier: identifier, outcome: .denied)

        #expect(throws: BrewMDMRootHelperClientError.denied) {
            try BrewMDMRootHelperReplyValidator.validate(reply, for: identifier)
        }
    }

    @Test("the signing requirement is generated from an exact team and bundle identity")
    func signingRequirementIsClosed() throws {
        let valid = try BrewMDMCodeSigningIdentity(
            teamIdentifier: "ABCDE12345",
            bundleIdentifier: "uk.brewmdm.test"
        )
        #expect(valid.designatedRequirement == "anchor apple generic and certificate leaf[subject.OU] = \"ABCDE12345\" and identifier \"uk.brewmdm.test\"")
        #expect(throws: BrewMDMRootHelperConfigurationError.invalidTeamIdentifier) {
            try BrewMDMCodeSigningIdentity(teamIdentifier: "bad team", bundleIdentifier: "uk.brewmdm.test")
        }
        #expect(throws: BrewMDMRootHelperConfigurationError.invalidBundleIdentifier) {
            try BrewMDMCodeSigningIdentity(teamIdentifier: "ABCDE12345", bundleIdentifier: "../helper")
        }
    }

    @Test("a signing identity set admits only its exact unique identifiers")
    func signingIdentitySetIsClosed() throws {
        let valid = try BrewMDMCodeSigningIdentitySet(
            teamIdentifier: "ABCDE12345",
            bundleIdentifiers: ["uk.brewmdm.cli", "uk.brewmdm.app"]
        )
        #expect(valid.bundleIdentifiers == ["uk.brewmdm.cli", "uk.brewmdm.app"])
        #expect(
            valid.designatedRequirement
                == "anchor apple generic and certificate leaf[subject.OU] = \"ABCDE12345\" and (identifier \"uk.brewmdm.cli\" or identifier \"uk.brewmdm.app\")"
        )
        #expect(throws: BrewMDMRootHelperConfigurationError.invalidBundleIdentifier) {
            try BrewMDMCodeSigningIdentitySet(
                teamIdentifier: "ABCDE12345",
                bundleIdentifiers: ["uk.brewmdm.app", "uk.brewmdm.app"]
            )
        }
        #expect(throws: BrewMDMRootHelperConfigurationError.invalidBundleIdentifier) {
            try BrewMDMCodeSigningIdentitySet(
                teamIdentifier: "ABCDE12345",
                bundleIdentifiers: ["uk.brewmdm.cli", "uk.brewmdm.*"]
            )
        }
    }

    @Test("self-signing inspection requests the certificate-backed team identifier")
    func selfSigningInspectionRequestsSigningInformation() {
        #expect(
            BrewMDMSecuritySelfSigningInfoProvider.signingInformationFlags.rawValue
                == kSecCSSigningInformation
        )
    }

    @Test("the Mach service name cannot be a path or launch argument")
    func machServiceNameIsClosed() throws {
        let valid = try BrewMDMRootHelperMachServiceName("uk.brewmdm.root-helper")
        #expect(valid.rawValue == "uk.brewmdm.root-helper")
        #expect(throws: BrewMDMRootHelperConfigurationError.invalidMachServiceName) {
            try BrewMDMRootHelperMachServiceName("/tmp/helper")
        }
        #expect(throws: BrewMDMRootHelperConfigurationError.invalidMachServiceName) {
            try BrewMDMRootHelperMachServiceName("uk.brewmdm helper")
        }
    }

    @Test("the XPC bridge carries only a request identifier, never a path or descriptor")
    func bridgeHasNoFileSystemOrDescriptorInput() throws {
        let identifier = UUID()
        let archived = try NSKeyedArchiver.archivedData(
            withRootObject: BrewMDMRootHelperXPCRequest(requestIdentifier: identifier),
            requiringSecureCoding: true
        )
        let unarchived = try NSKeyedUnarchiver.unarchivedObject(
            ofClass: BrewMDMRootHelperXPCRequest.self,
            from: archived
        )
        let decoded = try #require(unarchived)

        #expect(decoded.requestIdentifier == identifier)
    }

    @Test("only one terminal resolution wins when reply and death race")
    func responseResolutionIsSingleShot() async {
        let gate = BrewMDMRootHelperSingleResolution()
        let outcomes = ResolutionOutcomes()

        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                if gate.claim() { outcomes.append(.available) }
            }
            group.addTask {
                if gate.claim() { outcomes.append(.denied) }
            }
        }

        #expect(outcomes.values.count == 1)
    }
}

@Suite("root-helper device-identity XPC contract")
struct BrewMDMRootHelperDeviceIdentityXPCTests {
    @Test("a cancelled root-helper identity request resolves without a reply and rejects a late reply", .timeLimit(.minutes(1)))
    func cancellationResolvesNeverReplyingRequestAndRejectsLateReply() async {
        let resolver = BrewMDMRootHelperDeviceIdentityContinuationResolver<Int>(
            connection: NSXPCConnection(machServiceName: "uk.brewmdm.test.root-helper")
        )
        let request = NeverReplyingIdentityRequest()
        let outcome = IdentityRequestOutcome()
        let resolved = AsyncStream<Void>.makeStream()
        let task = Task {
            defer { resolved.continuation.finish() }
            do {
                let value = try await resolver.waitForReply {
                    request.recordRequest()
                }
                await outcome.recordInstallation(value)
            } catch is CancellationError {
                await outcome.recordCancellation()
            } catch {
                await outcome.recordUnexpectedError()
            }
        }

        await request.waitUntilRequested()
        task.cancel()
        for await _ in resolved.stream {}
        #expect(await outcome.cancelled)
        #expect(await outcome.installations == 0)

        resolver.resume(.success(7))
        await task.value
        #expect(await outcome.installations == 0)
    }

    @Test("device identity exposes exactly the two closed operations")
    func operationsAreClosed() {
        #expect(BrewMDMRootHelperDeviceIdentityOperation.identity.rawValue == "identity")
        #expect(BrewMDMRootHelperDeviceIdentityOperation.sign.rawValue == "sign")
        for retired in ["prepare-sign", "prepare-verify", "prepare-release", "status", "shell", "run"] {
            #expect(BrewMDMRootHelperDeviceIdentityOperation(rawValue: retired) == nil)
        }
    }

    @Test("signing accepts only the protocol purposes owned by the root helper")
    func signingPurposesAreClosed() {
        #expect(
            BrewMDMRootHelperDeviceIdentitySigningPurpose.deviceAuthenticationV2.rawValue
                == "device-authentication-v2"
        )
        #expect(
            BrewMDMRootHelperDeviceIdentitySigningPurpose.deviceLifecycleV1.rawValue
                == "device-lifecycle-v1"
        )
        #expect(
            BrewMDMRootHelperDeviceIdentitySigningPurpose.deviceEnrollmentCommitmentV1.rawValue
                == "device-enrollment-commitment-v1"
        )
        #expect(
            BrewMDMRootHelperDeviceIdentitySigningPurpose.deviceEnrollmentCommitmentV2.rawValue
                == "device-enrollment-commitment-v2"
        )
        #expect(
            BrewMDMRootHelperDeviceIdentitySigningPurpose.deviceEnrollmentBindingV5.rawValue
                == "device-enrollment-binding-v5"
        )
        #expect(
            BrewMDMRootHelperDeviceIdentitySigningPurpose.endpointLogBatchV1.rawValue
                == "endpoint-log-batch-v1"
        )
        #expect(
            BrewMDMRootHelperDeviceIdentitySigningPurpose.versionLockApplicationReceiptV1.rawValue
                == "version-lock-application-receipt-v1"
        )
        #expect(BrewMDMRootHelperDeviceIdentitySigningPurpose(rawValue: "status") == nil)
        #expect(BrewMDMRootHelperDeviceIdentitySigningPurpose(rawValue: "arbitrary") == nil)
    }

    @Test("commitment v2 admission rejects foreign custody, v1 bytes, invalid keys, and malformed bytes")
    func commitmentV2AdmitsOnlyOwnCustodyAndValidFormat() throws {
        let key = P256.Signing.PrivateKey().publicKey.x963Representation
        let macCommitment = try SigningAdmissionFixtures.commitmentV2(
            platform: "macos",
            custody: BrewMDMRootHelperDeviceIdentityContract.custodyIdentifier,
            prefix: "/opt/homebrew"
        )
        let linuxCommitment = try SigningAdmissionFixtures.commitmentV2(
            platform: "linux",
            custody: "root-key-file-root-signer/v1",
            prefix: "/home/linuxbrew/.linuxbrew"
        )
        let v1Commitment = try SigningAdmissionFixtures.commitmentV1()
        let bindingV5 = try SigningAdmissionFixtures.bindingV5(
            publicKey: key,
            platform: "macos",
            custody: BrewMDMRootHelperDeviceIdentityContract.custodyIdentifier,
            prefix: "/opt/homebrew"
        )

        let purpose = BrewMDMRootHelperDeviceIdentitySigningPurpose.deviceEnrollmentCommitmentV2
        #expect(purpose.admits(macCommitment, publicKey: key))
        #expect(!purpose.admits(linuxCommitment, publicKey: key))
        #expect(!purpose.admits(macCommitment, publicKey: Data()))
        #expect(!purpose.admits(macCommitment, publicKey: Data(repeating: 0x04, count: 32)))
        #expect(!purpose.admits(v1Commitment, publicKey: key))
        #expect(!purpose.admits(bindingV5, publicKey: key))
        #expect(!purpose.admits(Data(), publicKey: key))
        #expect(!purpose.admits(Data("malformed".utf8), publicKey: key))
        #expect(!purpose.admits(macCommitment + Data([0]), publicKey: key))
        #expect(!purpose.admits(Data(macCommitment.dropLast()), publicKey: key))
    }

    @Test("binding v5 admission rejects foreign custody, wrong key fingerprint, and malformed bytes")
    func bindingV5AdmitsOnlyOwnCustodyAndKeyFingerprint() throws {
        let key = P256.Signing.PrivateKey().publicKey.x963Representation
        let otherKey = P256.Signing.PrivateKey().publicKey.x963Representation
        let macBinding = try SigningAdmissionFixtures.bindingV5(
            publicKey: key,
            platform: "macos",
            custody: BrewMDMRootHelperDeviceIdentityContract.custodyIdentifier,
            prefix: "/opt/homebrew"
        )
        let linuxBinding = try SigningAdmissionFixtures.bindingV5(
            publicKey: key,
            platform: "linux",
            custody: "root-key-file-root-signer/v1",
            prefix: "/home/linuxbrew/.linuxbrew"
        )
        let macCommitment = try SigningAdmissionFixtures.commitmentV2(
            platform: "macos",
            custody: BrewMDMRootHelperDeviceIdentityContract.custodyIdentifier,
            prefix: "/opt/homebrew"
        )

        let purpose = BrewMDMRootHelperDeviceIdentitySigningPurpose.deviceEnrollmentBindingV5
        #expect(purpose.admits(macBinding, publicKey: key))
        #expect(!purpose.admits(macBinding, publicKey: otherKey))
        #expect(!purpose.admits(linuxBinding, publicKey: key))
        #expect(!purpose.admits(macCommitment, publicKey: key))
        #expect(!purpose.admits(Data(), publicKey: key))
        #expect(!purpose.admits(macBinding + Data([0]), publicKey: key))
        #expect(!purpose.admits(Data(macBinding.dropLast()), publicKey: key))
    }

    @Test("no other signing purpose admits commitment v2 or binding v5 payloads")
    func crossPurposeSigningIsRefused() throws {
        let key = P256.Signing.PrivateKey().publicKey.x963Representation
        let otherKey = P256.Signing.PrivateKey().publicKey.x963Representation
        let macCommitment = try SigningAdmissionFixtures.commitmentV2(
            platform: "macos",
            custody: BrewMDMRootHelperDeviceIdentityContract.custodyIdentifier,
            prefix: "/opt/homebrew"
        )
        let linuxCommitment = try SigningAdmissionFixtures.commitmentV2(
            platform: "linux",
            custody: "root-key-file-root-signer/v1",
            prefix: "/home/linuxbrew/.linuxbrew"
        )
        let macBinding = try SigningAdmissionFixtures.bindingV5(
            publicKey: key,
            platform: "macos",
            custody: BrewMDMRootHelperDeviceIdentityContract.custodyIdentifier,
            prefix: "/opt/homebrew"
        )
        let linuxBinding = try SigningAdmissionFixtures.bindingV5(
            publicKey: key,
            platform: "linux",
            custody: "root-key-file-root-signer/v1",
            prefix: "/home/linuxbrew/.linuxbrew"
        )

        for purpose in BrewMDMRootHelperDeviceIdentitySigningPurpose.allCases {
            if purpose != .deviceEnrollmentCommitmentV2 {
                #expect(!purpose.admits(macCommitment, publicKey: key), "\(purpose.rawValue)")
                #expect(!purpose.admits(linuxCommitment, publicKey: key), "\(purpose.rawValue)")
            }
            if purpose != .deviceEnrollmentBindingV5 {
                #expect(!purpose.admits(macBinding, publicKey: key), "\(purpose.rawValue)")
                #expect(!purpose.admits(macBinding, publicKey: otherKey), "\(purpose.rawValue)")
                #expect(!purpose.admits(linuxBinding, publicKey: key), "\(purpose.rawValue)")
            }
        }

        // Controls: every other purpose still admits its own exact protocol framing.
        #expect(BrewMDMRootHelperDeviceIdentitySigningPurpose.deviceAuthenticationV2.admits(
            try SigningAdmissionFixtures.authenticationV2(), publicKey: key
        ))
        #expect(BrewMDMRootHelperDeviceIdentitySigningPurpose.deviceLifecycleV1.admits(
            try SigningAdmissionFixtures.lifecycleV1(publicKey: key), publicKey: key
        ))
        #expect(BrewMDMRootHelperDeviceIdentitySigningPurpose.deviceEnrollmentCommitmentV1.admits(
            try SigningAdmissionFixtures.commitmentV1(), publicKey: key
        ))
        #expect(BrewMDMRootHelperDeviceIdentitySigningPurpose.deviceEnrollmentCommitmentV1.admits(
            Data("brewmdm/enrollment-binding/v4".utf8) + Data([0, 0x42, 0x4d, 0x42, 0x04]),
            publicKey: key
        ))
        #expect(BrewMDMRootHelperDeviceIdentitySigningPurpose.endpointLogBatchV1.admits(
            SigningAdmissionFixtures.endpointLogBatchV1(), publicKey: key
        ))
        let receipt = try SigningAdmissionFixtures.versionLockReceiptV1(publicKey: key)
        #expect(BrewMDMRootHelperDeviceIdentitySigningPurpose.versionLockApplicationReceiptV1.admits(
            receipt, publicKey: key
        ))
        #expect(!BrewMDMRootHelperDeviceIdentitySigningPurpose.versionLockApplicationReceiptV1.admits(
            receipt, publicKey: otherKey
        ))
    }

    @Test("device identity reports only terminal custody outcomes")
    func outcomesAreClosed() {
        #expect(BrewMDMRootHelperDeviceIdentityOutcome.success.rawValue == "success")
        #expect(BrewMDMRootHelperDeviceIdentityOutcome.denied.rawValue == "denied")
        #expect(
            BrewMDMRootHelperDeviceIdentityOutcome.invalidRequest.rawValue == "invalid-request"
        )
        #expect(
            BrewMDMRootHelperDeviceIdentityOutcome.custodyUnavailable.rawValue
                == "custody-unavailable"
        )
        #expect(BrewMDMRootHelperDeviceIdentityOutcome.signingFailed.rawValue == "signing-failed")
        #expect(BrewMDMRootHelperDeviceIdentityOutcome(rawValue: "available") == nil)
        #expect(BrewMDMRootHelperDeviceIdentityOutcome(rawValue: "error") == nil)
    }

    @Test("identity requests carry only an exact correlation identifier")
    func identityRequestIsCorrelationOnly() throws {
        let identifier = UUID()
        let request = BrewMDMRootHelperDeviceIdentityXPCRequest(requestIdentifier: identifier)

        #expect(request.requestIdentifier == identifier)
        #expect(request.operation == .identity)

        let archived = try NSKeyedArchiver.archivedData(
            withRootObject: request,
            requiringSecureCoding: true
        )
        let unarchived = try NSKeyedUnarchiver.unarchivedObject(
            ofClass: BrewMDMRootHelperDeviceIdentityXPCRequest.self,
            from: archived
        )
        let decoded = try #require(unarchived)
        #expect(decoded.requestIdentifier == identifier)
    }

    @Test("sign requests preserve the purpose and exact message without generic inputs")
    func signRequestPreservesItsClosedInput() throws {
        let identifier = UUID()
        let message = Data("root-helper-signature-input".utf8)
        let request = BrewMDMRootHelperDeviceIdentityXPCRequest(
            requestIdentifier: identifier,
            purpose: .endpointLogBatchV1,
            message: message
        )

        #expect(request.requestIdentifier == identifier)
        #expect(request.operation == .sign)
        #expect(request.purpose == .endpointLogBatchV1)
        #expect(request.message == message)

        let archived = try NSKeyedArchiver.archivedData(
            withRootObject: request,
            requiringSecureCoding: true
        )
        let unarchived = try NSKeyedUnarchiver.unarchivedObject(
            ofClass: BrewMDMRootHelperDeviceIdentityXPCRequest.self,
            from: archived
        )
        let decoded = try #require(unarchived)
        #expect(decoded.requestIdentifier == identifier)
        #expect(decoded.purpose == .endpointLogBatchV1)
        #expect(decoded.message == message)
    }

    @Test("successful replies preserve X9.63, P1363, and the fixed custody identifier")
    func successfulReplyPreservesCryptoMaterial() throws {
        let identifier = UUID()
        let publicKeyX963 = Data([0x04] + Array(repeating: 0xA5, count: 64))
        let signatureP1363 = Data(repeating: 0x5A, count: 64)
        let reply = BrewMDMRootHelperDeviceIdentityXPCReply(
            requestIdentifier: identifier,
            outcome: .success,
            custodyIdentifier: "system-keychain-root-helper/v1",
            publicKeyX963: publicKeyX963,
            signatureP1363: signatureP1363
        )

        #expect(reply.requestIdentifier == identifier)
        #expect(reply.outcome == .success)
        #expect(reply.custodyIdentifier == "system-keychain-root-helper/v1")
        #expect(reply.publicKeyX963 == publicKeyX963)
        #expect(reply.signatureP1363 == signatureP1363)

        let archived = try NSKeyedArchiver.archivedData(
            withRootObject: reply,
            requiringSecureCoding: true
        )
        let unarchived = try NSKeyedUnarchiver.unarchivedObject(
            ofClass: BrewMDMRootHelperDeviceIdentityXPCReply.self,
            from: archived
        )
        let decoded = try #require(unarchived)
        #expect(decoded.requestIdentifier == identifier)
        #expect(decoded.outcome == .success)
        #expect(decoded.custodyIdentifier == "system-keychain-root-helper/v1")
        #expect(decoded.publicKeyX963 == publicKeyX963)
        #expect(decoded.signatureP1363 == signatureP1363)
    }

    @Test("denied replies disclose no custody or cryptographic material")
    func deniedReplyContainsNoMaterial() {
        let reply = BrewMDMRootHelperDeviceIdentityXPCReply(
            requestIdentifier: UUID(),
            outcome: .denied,
            custodyIdentifier: nil,
            publicKeyX963: nil,
            signatureP1363: nil
        )

        #expect(reply.outcome == .denied)
        #expect(reply.custodyIdentifier == nil)
        #expect(reply.publicKeyX963 == nil)
        #expect(reply.signatureP1363 == nil)
    }

    @Test("identity and signing validation accept exact X9.63 and P1363 output")
    func validatorsAcceptExactCryptographicOutput() throws {
        let key = P256.Signing.PrivateKey()
        let publicKey = key.publicKey.x963Representation
        let message = Data("signed by the root helper".utf8)
        let signature = try key.signature(for: message).rawRepresentation

        let identityIdentifier = UUID()
        let identityResult = try BrewMDMRootHelperDeviceIdentityReplyValidator.validateIdentity(
            BrewMDMRootHelperDeviceIdentityXPCReply(
                requestIdentifier: identityIdentifier,
                outcome: .success,
                custodyIdentifier: "system-keychain-root-helper/v1",
                publicKeyX963: publicKey
            ),
            for: identityIdentifier
        )
        #expect(identityResult.custodyIdentifier == "system-keychain-root-helper/v1")
        #expect(identityResult.publicKeyX963 == publicKey)

        let signingIdentifier = UUID()
        let signingResult = try BrewMDMRootHelperDeviceIdentityReplyValidator.validateSignature(
            BrewMDMRootHelperDeviceIdentityXPCReply(
                requestIdentifier: signingIdentifier,
                outcome: .success,
                custodyIdentifier: "system-keychain-root-helper/v1",
                publicKeyX963: publicKey,
                signatureP1363: signature
            ),
            for: signingIdentifier,
            message: message
        )
        #expect(signingResult.custodyIdentifier == "system-keychain-root-helper/v1")
        #expect(signingResult.publicKeyX963 == publicKey)
        #expect(signingResult.signatureP1363 == signature)
    }

    @Test("substituted device-identity replies are rejected before custody data is used")
    func validatorRejectsSubstitutedReply() {
        #expect(throws: BrewMDMRootHelperDeviceIdentityClientError.replyMismatch) {
            try BrewMDMRootHelperDeviceIdentityReplyValidator.validateIdentity(
                BrewMDMRootHelperDeviceIdentityXPCReply(
                    requestIdentifier: UUID(),
                    outcome: .denied
                ),
                for: UUID()
            )
        }
    }
}

private final class ResolutionOutcomes: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var values: [BrewMDMRootHelperOutcome] = []

    func append(_ value: BrewMDMRootHelperOutcome) {
        lock.lock()
        values.append(value)
        lock.unlock()
    }
}

private final class NeverReplyingIdentityRequest: Sendable {
    private let requested = AsyncStream<Void>.makeStream()

    func recordRequest() { requested.continuation.finish() }

    func waitUntilRequested() async {
        for await _ in requested.stream {}
    }
}

private actor IdentityRequestOutcome {
    private(set) var cancelled = false
    private(set) var installations = 0
    private(set) var unexpectedErrors = 0

    func recordCancellation() { cancelled = true }
    func recordInstallation(_: Int) { installations += 1 }
    func recordUnexpectedError() { unexpectedErrors += 1 }
}

private enum SigningAdmissionFixtures {
    private static let instanceID = "00112233-4455-6677-8899-aabbccddeeff"
    private static let claimID = "44556677-8899-aabb-ccdd-eeff00112233"
    private static let deviceID = "22334455-6677-8899-aabb-ccddeeff0011"
    private static let keyID = "33445566-7788-99aa-bbcc-ddeeff001122"
    private static let challengeID = "11223344-5566-7788-99aa-bbccddeeff00"
    private static let operationID = "55667788-99aa-bbcc-ddee-ff0011223344"
    private static let receiptID = "66778899-aabb-ccdd-eeff-001122334455"
    private static let challenge = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(repeating: 0x11, count: 32))
    private static let digest = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(repeating: 0x22, count: 32))

    static func commitmentV1() throws -> Data {
        try DeviceEnrollmentCommitmentProtocolV1.buildSignedBytes(
            DeviceEnrollmentCommitmentSignedEnvelopeV1(
                instanceId: instanceID, challenge: challenge, challengeId: challengeID,
                deviceId: deviceID, keyId: keyID, deviceAuthorityVersion: 7,
                expectedPolicyKeyEpoch: 3, platform: "macos", homebrewPrefix: "/opt/homebrew",
                issuedAt: 1_785_888_000, expiresAt: 1_785_888_300, bodyDigest: digest
            )
        )
    }

    static func commitmentV2(platform: String, custody: String, prefix: String) throws -> Data {
        var fields = DeviceEnrollmentCommitmentSignedEnvelopeV1(
            instanceId: instanceID, challenge: challenge, challengeId: challengeID,
            deviceId: deviceID, keyId: keyID, deviceAuthorityVersion: 7,
            expectedPolicyKeyEpoch: 3, platform: platform, homebrewPrefix: prefix,
            issuedAt: 1_785_888_000, expiresAt: 1_785_888_300, bodyDigest: digest
        )
        fields.protocolVersion = DeviceEnrollmentCommitmentV2Limits.protocolVersion
        return try DeviceEnrollmentCommitmentProtocolV2.buildSignedBytes(
            DeviceEnrollmentCommitmentSignedEnvelopeV2(signedFields: fields, deviceIdentityCustody: custody)
        )
    }

    static func bindingV5(publicKey: Data, platform: String, custody: String, prefix: String) throws -> Data {
        let fingerprint = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(SHA256.hash(data: publicKey)))
        let json = """
        {"protocolVersion":5,"origin":"https://mdm.example.test","instanceId":"\(instanceID)",\
        "claimId":"\(claimID)","deviceId":"\(deviceID)","keyId":"\(keyID)",\
        "deviceKeyFingerprint":"\(fingerprint)","deviceAuthorityVersion":7,\
        "expectedPolicyKeyEpoch":3,"platform":"\(platform)","deviceIdentityCustody":"\(custody)",\
        "homebrewPrefix":"\(prefix)","approvalSource":"preauthorized"}
        """
        let binding = try JSONDecoder().decode(DeviceEnrollmentBindingV5.self, from: Data(json.utf8))
        return try DeviceEnrollmentBindingProtocolV5.buildSignedBytes(binding)
    }

    static func authenticationV2() throws -> Data {
        try DeviceAuthenticationProtocolV2.buildSignedBytes(
            DeviceAuthenticationSignedEnvelopeV2(
                instanceId: instanceID, proofKind: .deviceSession, challenge: challenge,
                challengeId: challengeID, deviceId: deviceID, keyId: keyID, method: "POST",
                registeredRoute: "/agent/v1/authentication/session",
                issuedAt: 1_785_888_000, expiresAt: 1_785_888_300, bodyDigest: digest
            )
        )
    }

    static func lifecycleV1(publicKey: Data) throws -> Data {
        let fingerprint = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(SHA256.hash(data: publicKey)))
        return try DeviceLifecycleProtocolV1.buildSignedBytes(
            DeviceLifecycleSignedEnvelopeV1(
                proofKind: .deviceKeyRotationAuthorize, challenge: challenge,
                challengeId: challengeID, operationId: operationID, deviceId: deviceID,
                currentKeyId: keyID, newKeyId: claimID, expectedAuthorityVersion: 1,
                expectedGeneration: 1, proposedKeyFingerprint: fingerprint, method: "POST",
                registeredRoute: "/agent/v1/device-key-rotation/complete",
                issuedAt: 1_785_888_000, expiresAt: 1_785_888_300, bodyDigest: digest
            )
        )
    }

    static func endpointLogBatchV1() -> Data {
        let frames: [Data] = [
            Data(EndpointLogStreamV1Constants.batchSchemaId.utf8),
            Data(repeating: 0x01, count: 16),
            Data([0, 0, 0, 0, 0, 0, 0, 1]),
            Data([0, 0, 0, 0, 0, 0, 0, 1]),
            Data([0, 0, 0, 0, 0, 0, 0, 1]),
            Data(repeating: 0x22, count: 32),
            Data(repeating: 0x33, count: 32),
        ]
        var output = Data()
        for frame in frames {
            var length = UInt16(frame.count).bigEndian
            withUnsafeBytes(of: &length) { output.append(contentsOf: $0) }
            output.append(frame)
        }
        return output
    }

    static func versionLockReceiptV1(publicKey: Data) throws -> Data {
        let fingerprint = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(SHA256.hash(data: publicKey)))
        let signature = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(repeating: 1, count: 64))
        return try VersionLockProtocolV1.buildReceiptSignedBytes(
            VersionLockApplicationReceiptV1(
                instanceId: instanceID, deviceId: deviceID, deviceKeyId: keyID,
                deviceKeyFingerprint: fingerprint, deviceAuthorityVersion: 7,
                receiptId: receiptID, effectiveRevision: 12,
                manifestDigest: String(repeating: "a", count: 64),
                outcome: .applied, reason: nil, occurredAt: "2026-08-12T10:15:30.123Z",
                signature: .init(value: signature)
            )
        )
    }
}
