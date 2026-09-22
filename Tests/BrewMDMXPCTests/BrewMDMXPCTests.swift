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
    @Test("a cancelled root-helper identity request resolves without a reply and rejects a late reply")
    func cancellationResolvesNeverReplyingRequestAndRejectsLateReply() async {
        let resolver = BrewMDMRootHelperDeviceIdentityContinuationResolver<Int>(
            connection: NSXPCConnection(machServiceName: "uk.brewmdm.test.root-helper")
        )
        let request = NeverReplyingIdentityRequest()
        let outcome = IdentityRequestOutcome()
        let task = Task {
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
        try? await Task.sleep(for: .milliseconds(80))
        #expect(await outcome.cancelled)
        #expect(await outcome.installations == 0)

        resolver.resume(.success(7))
        await task.value
        #expect(await outcome.installations == 0)
    }

    @Test("device identity exposes exactly the five closed operations")
    func operationsAreClosed() {
        #expect(BrewMDMRootHelperDeviceIdentityOperation.identity.rawValue == "identity")
        #expect(BrewMDMRootHelperDeviceIdentityOperation.sign.rawValue == "sign")
        #expect(BrewMDMRootHelperDeviceIdentityOperation.prepareSign.rawValue == "prepare-sign")
        #expect(BrewMDMRootHelperDeviceIdentityOperation.prepareVerify.rawValue == "prepare-verify")
        #expect(BrewMDMRootHelperDeviceIdentityOperation.prepareRelease.rawValue == "prepare-release")
        #expect(BrewMDMRootHelperDeviceIdentityOperation(rawValue: "status") == nil)
        #expect(BrewMDMRootHelperDeviceIdentityOperation(rawValue: "shell") == nil)
        #expect(BrewMDMRootHelperDeviceIdentityOperation(rawValue: "run") == nil)
    }

    @Test("structured prepare requests preserve only the frozen daemon-owned fields")
    func prepareRequestRoundTripsWithoutEpochInput() throws {
        let identifier = UUID()
        let coordinate = try prepareRequest()
        let request = BrewMDMRootHelperDeviceIdentityXPCRequest(
            requestIdentifier: identifier,
            prepareRequest: coordinate
        )

        #expect(request.operation == .prepareSign)
        #expect(request.purpose == nil)
        #expect(request.message == nil)

        let archived = try NSKeyedArchiver.archivedData(
            withRootObject: request,
            requiringSecureCoding: true
        )
        let unarchived = try NSKeyedUnarchiver.unarchivedObject(
            ofClass: BrewMDMRootHelperDeviceIdentityXPCRequest.self,
            from: archived
        )
        let decoded = try #require(unarchived)
        #expect(decoded.prepareRequest == coordinate)
    }

    @Test("structured reconciliation requests cannot carry capability material")
    func reconciliationRequestIsCapabilityFree() throws {
        let request = try BrewMDMPreauthorisedPrepareRequest(
            mode: .reconcile,
            instanceId: "11111111-1111-4111-8111-111111111111",
            authorizationId: "22222222-2222-4222-8222-222222222222",
            endpointUpdateVariant: "test",
            proposedDeviceName: "Build Mac",
            requestNonce: Data(repeating: 0x31, count: 32),
            capability: nil
        )

        #expect(request.mode == .reconcile)
        #expect(request.capability == nil)
        #expect(throws: BrewMDMRootHelperDeviceIdentityClientError.invalidRequest) {
            _ = try BrewMDMPreauthorisedPrepareRequest(
                mode: .reconcile,
                instanceId: request.instanceId,
                authorizationId: request.authorizationId,
                endpointUpdateVariant: request.endpointUpdateVariant,
                proposedDeviceName: request.proposedDeviceName,
                requestNonce: request.requestNonce,
                capability: Data(repeating: 0x41, count: 32)
            )
        }
    }

    @Test("prepare verification carries only the bounded response and correlation")
    func prepareVerificationRoundTrips() throws {
        let identifier = UUID()
        let response = Data(#"{"messageType":"preauthorized-prepare-created"}"#.utf8)
        let request = BrewMDMRootHelperDeviceIdentityXPCRequest(
            requestIdentifier: identifier,
            prepareResponse: response
        )
        #expect(request.operation == .prepareVerify)
        #expect(request.purpose == nil)
        #expect(request.message == nil)
        #expect(request.prepareRequest == nil)

        let archived = try NSKeyedArchiver.archivedData(
            withRootObject: request,
            requiringSecureCoding: true
        )
        let unarchived = try NSKeyedUnarchiver.unarchivedObject(
            ofClass: BrewMDMRootHelperDeviceIdentityXPCRequest.self,
            from: archived
        )
        let decoded = try #require(unarchived)
        #expect(decoded.prepareResponse == response)

        let reply = BrewMDMRootHelperDeviceIdentityXPCReply(
            requestIdentifier: identifier,
            outcome: .success,
            verifiedPrepareResponse: response
        )
        #expect(
            try BrewMDMRootHelperDeviceIdentityReplyValidator.validatePrepareResponse(
                reply,
                for: identifier,
                response: response
            ) == response
        )
    }

    @Test("terminal release carries no daemon-controlled authority material")
    func prepareReleaseRoundTrips() throws {
        let identifier = UUID()
        let request = BrewMDMRootHelperDeviceIdentityXPCRequest(
            releasePrepareBindingAfterTerminal: identifier
        )
        #expect(request.operation == .prepareRelease)
        #expect(request.purpose == nil)
        #expect(request.message == nil)
        #expect(request.prepareRequest == nil)
        #expect(request.prepareResponse == nil)

        let archived = try NSKeyedArchiver.archivedData(
            withRootObject: request,
            requiringSecureCoding: true
        )
        let unarchived = try NSKeyedUnarchiver.unarchivedObject(
            ofClass: BrewMDMRootHelperDeviceIdentityXPCRequest.self,
            from: archived
        )
        let decoded = try #require(unarchived)
        #expect(decoded.operation == .prepareRelease)
        let reply = BrewMDMRootHelperDeviceIdentityXPCReply(
            requestIdentifier: identifier,
            outcome: .success
        )
        #expect(throws: Never.self) {
            try BrewMDMRootHelperDeviceIdentityReplyValidator.validatePrepareRelease(
                reply,
                for: identifier
            )
        }
    }

    @Test("prepare reply validation binds frame 14 to the helper-declared epoch array")
    func prepareReplyRejectsForgedEpochArrays() throws {
        let requestIdentifier = UUID()
        let request = try prepareRequest()
        let key = P256.Signing.PrivateKey()
        let publicKey = key.publicKey.x963Representation
        let fingerprint = Data(SHA256.hash(data: publicKey))
        let attemptNonce = Data(repeating: 0x31, count: 32)
        let helperEpochs: [UInt64] = [7, 3]
        let placeholder = try DeviceAuthenticationProtocolV2.normalizeP1363Signature(
            DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
                key.signature(for: Data("placeholder".utf8)).rawRepresentation
            )
        )
        let frames = try PreauthorisedEnrollmentProtocolV2.buildRequestSignedBytes([
            "messageType": "preauthorized-prepare-initiation",
            "protocolVersion": 2,
            "serializerVersion": 1,
            "prepareMode": request.mode.rawValue,
            "instanceId": request.instanceId,
            "authorizationId": request.authorizationId,
            "keyFingerprint": DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(fingerprint),
            "prepareAttemptNonce": DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(attemptNonce),
            "requestNonce": DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(request.requestNonce),
            "endpointUpdateVariant": request.endpointUpdateVariant,
            "proposedDeviceName": request.proposedDeviceName,
            "publicKey": DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(publicKey),
            "trustedResponseSigningEpochs": helperEpochs.map(NSNumber.init(value:)),
            "preAuthorization": DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(request.capability!),
            "signature": placeholder,
        ])
        let signatureText = try DeviceAuthenticationProtocolV2.normalizeP1363Signature(
            DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
                key.signature(for: frames).rawRepresentation
            )
        )
        let signature = try DeviceAuthenticationProtocolV2.decodeCanonicalBase64URL(
            signatureText,
            expectedByteCount: DeviceAuthenticationV2Limits.signatureBytes
        )

        let accepted = BrewMDMRootHelperDeviceIdentityXPCReply(
            requestIdentifier: requestIdentifier,
            outcome: .success,
            custodyIdentifier: BrewMDMRootHelperDeviceIdentityContract.custodyIdentifier,
            publicKeyX963: publicKey,
            signatureP1363: signature,
            signedFrames: frames,
            declaredEpochs: helperEpochs,
            prepareAttemptNonce: attemptNonce
        )
        #expect(throws: Never.self) {
            try BrewMDMRootHelperDeviceIdentityReplyValidator.validatePrepareSignature(
                accepted,
                for: requestIdentifier,
                request: request
            )
        }

        for forged in [[], [1, 2], [1], [99]] as [[UInt64]] {
            let reply = BrewMDMRootHelperDeviceIdentityXPCReply(
                requestIdentifier: requestIdentifier,
                outcome: .success,
                custodyIdentifier: BrewMDMRootHelperDeviceIdentityContract.custodyIdentifier,
                publicKeyX963: publicKey,
                signatureP1363: signature,
                signedFrames: frames,
                declaredEpochs: forged,
                prepareAttemptNonce: attemptNonce
            )
            #expect(throws: BrewMDMRootHelperDeviceIdentityClientError.invalidReply) {
                try BrewMDMRootHelperDeviceIdentityReplyValidator.validatePrepareSignature(
                    reply,
                    for: requestIdentifier,
                    request: request
                )
            }
        }
    }

    private func prepareRequest() throws -> BrewMDMPreauthorisedPrepareRequest {
        try BrewMDMPreauthorisedPrepareRequest(
            mode: .first,
            instanceId: "11111111-1111-4111-8111-111111111111",
            authorizationId: "22222222-2222-4222-8222-222222222222",
            endpointUpdateVariant: "test",
            proposedDeviceName: "Build Mac",
            requestNonce: Data(repeating: 0x21, count: 32),
            capability: Data(repeating: 0x41, count: 32)
        )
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

private final class NeverReplyingIdentityRequest: @unchecked Sendable {
    private let requested = DispatchSemaphore(value: 0)

    func recordRequest() { requested.signal() }

    func waitUntilRequested() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async { [requested] in
                requested.wait()
                continuation.resume()
            }
        }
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
