import BrewMDMBuild
import BrewMDMDeviceIdentity
import BrewMDMEnrollmentTransport
import BrewMDMProtocol
import BrewMDMReportingTransport
import BrewMDMXPC
import Foundation
import Security

package enum BrewMDMEnrollmentCustodyError: Error, Equatable, Sendable {
    case concurrentRun
    case bindingConflict
    case keyUnavailable
    case enrollmentFailed
    case sessionUnavailable
}

package protocol BrewMDMPendingEnrollment: Sendable {
    func approvalPresentation() -> EnrollmentPresentation?
    func approvalProvenance() -> EnrollmentApprovalProvenance
    func provePreapproval() async throws
    func complete() async throws -> EnrollmentResult
}

extension BrewMDMPendingEnrollment {
    package func approvalPresentation() -> EnrollmentPresentation? { nil }
    package func approvalProvenance() -> EnrollmentApprovalProvenance { .interactive }
}

extension PendingEnrollmentCapability: BrewMDMPendingEnrollment {
    package func approvalPresentation() -> EnrollmentPresentation? { presentation }
    package func approvalProvenance() -> EnrollmentApprovalProvenance { .interactive }
}

extension PreauthorisedPendingEnrollmentCapability: BrewMDMPendingEnrollment {
    package func approvalPresentation() -> EnrollmentPresentation? { nil }
    package func approvalProvenance() -> EnrollmentApprovalProvenance {
        .organisationalAuthorisation
    }
}

package protocol BrewMDMEnrollmentStarting: Sendable {
    func begin(
        configuration: BrewMDMEnrollmentConfiguration,
        signingKey: any DeviceIdentitySigningKey
    ) async throws -> any BrewMDMPendingEnrollment

    func begin(
        configuration: BrewMDMEnrollmentConfiguration,
        signingKey: any DeviceIdentitySigningKey,
        preAuthorization: Data?
    ) async throws -> any BrewMDMPendingEnrollment

    func beginInteractive(
        configuration: BrewMDMEnrollmentConfiguration,
        signingKey: any DeviceIdentitySigningKey
    ) async throws -> any BrewMDMPendingEnrollment

    func releasePreauthorisedBindingAfterTerminal() async throws

    func beginReusable(
        configuration: BrewMDMEnrollmentConfiguration,
        signingKey: any DeviceIdentitySigningKey,
        token: Data
    ) async throws -> any BrewMDMPendingEnrollment

    func begin(
        configuration: BrewMDMEnrollmentConfiguration,
        signingKey: any DeviceIdentitySigningKey,
        preAuthorization: Data?,
        resuming: PreauthorisedEnrollmentTransitionRecord?
    ) async throws -> any BrewMDMPendingEnrollment
}

extension BrewMDMEnrollmentStarting {
    package func begin(
        configuration: BrewMDMEnrollmentConfiguration,
        signingKey: any DeviceIdentitySigningKey,
        preAuthorization: Data?,
        resuming: PreauthorisedEnrollmentTransitionRecord?
    ) async throws -> any BrewMDMPendingEnrollment {
        guard resuming == nil else { throw BrewMDMEnrollmentCustodyError.enrollmentFailed }
        return try await begin(
            configuration: configuration, signingKey: signingKey,
            preAuthorization: preAuthorization
        )
    }

    package func begin(
        configuration: BrewMDMEnrollmentConfiguration,
        signingKey: any DeviceIdentitySigningKey,
        preAuthorization _: Data?
    ) async throws -> any BrewMDMPendingEnrollment {
        try await begin(configuration: configuration, signingKey: signingKey)
    }

    package func beginInteractive(
        configuration: BrewMDMEnrollmentConfiguration,
        signingKey: any DeviceIdentitySigningKey
    ) async throws -> any BrewMDMPendingEnrollment {
        try await begin(configuration: configuration, signingKey: signingKey)
    }

    package func releasePreauthorisedBindingAfterTerminal() async throws {}

    package func beginReusable(
        configuration _: BrewMDMEnrollmentConfiguration,
        signingKey _: any DeviceIdentitySigningKey,
        token _: Data
    ) async throws -> any BrewMDMPendingEnrollment {
        throw BrewMDMEnrollmentCustodyError.enrollmentFailed
    }
}

package struct ProductionBrewMDMEnrollmentStarter: BrewMDMEnrollmentStarting {
    private let transitionRecorder: any PreauthorisedEnrollmentTransitionRecording

    package init(
        transitionRecorder: any PreauthorisedEnrollmentTransitionRecording =
            DiscardingPreauthorisedEnrollmentTransitionRecorder()
    ) {
        self.transitionRecorder = transitionRecorder
    }

    package func begin(
        configuration: BrewMDMEnrollmentConfiguration,
        signingKey: any DeviceIdentitySigningKey
    ) async throws -> any BrewMDMPendingEnrollment {
        try await begin(
            configuration: configuration,
            signingKey: signingKey,
            preAuthorization: nil
        )
    }

    package func begin(
        configuration: BrewMDMEnrollmentConfiguration,
        signingKey: any DeviceIdentitySigningKey,
        preAuthorization: Data?
    ) async throws -> any BrewMDMPendingEnrollment {
        try await begin(
            configuration: configuration, signingKey: signingKey,
            preAuthorization: preAuthorization, resuming: nil
        )
    }

    package func begin(
        configuration: BrewMDMEnrollmentConfiguration,
        signingKey: any DeviceIdentitySigningKey,
        preAuthorization: Data?,
        resuming: PreauthorisedEnrollmentTransitionRecord?
    ) async throws -> any BrewMDMPendingEnrollment {
        guard !configuration.usesReusableToken else {
            throw BrewMDMEnrollmentCustodyError.enrollmentFailed
        }
        if let instanceId = configuration.instanceId,
           let authorizationId = configuration.authorizationId
        {
            let client = PreauthorisedDeviceEnrollmentClient(
                origin: configuration.origin,
                signingKey: signingKey,
                authorizer: ProductionBrewMDMPreauthorisedEnrollmentAuthorizer(),
                unixSeconds: Self.now,
                idempotencyKey: { UUID().uuidString.lowercased() },
                transitionRecorder: transitionRecorder
            )
            return try await client.begin(
                instanceId: instanceId,
                authorizationId: authorizationId,
                proposedDeviceName: configuration.proposedDeviceName,
                proposedPlacement: configuration.proposedPlacement,
                capability: preAuthorization,
                resuming: resuming
            )
        }
        guard resuming == nil else { throw BrewMDMEnrollmentCustodyError.enrollmentFailed }
        return try await beginInteractive(configuration: configuration, signingKey: signingKey)
    }

    package func beginInteractive(
        configuration: BrewMDMEnrollmentConfiguration,
        signingKey: any DeviceIdentitySigningKey
    ) async throws -> any BrewMDMPendingEnrollment {
        let client = Self.interactiveClient(configuration: configuration, signingKey: signingKey)
        return try await client.begin(
            proposedDeviceName: configuration.proposedDeviceName,
            proposedPlacement: configuration.proposedPlacement
        )
    }

    package func beginReusable(
        configuration: BrewMDMEnrollmentConfiguration,
        signingKey: any DeviceIdentitySigningKey,
        token: Data
    ) async throws -> any BrewMDMPendingEnrollment {
        guard configuration.usesReusableToken,
              configuration.instanceId == nil, configuration.authorizationId == nil
        else { throw BrewMDMEnrollmentCustodyError.enrollmentFailed }
        try DarwinBrewMDMPreauthorisationConsumer.requireNoLegacyPrepareBinding()
        return try await Self.interactiveClient(configuration: configuration, signingKey: signingKey)
            .beginReusable(
                token: token,
                proposedDeviceName: configuration.proposedDeviceName,
                expectedPlacement: configuration.proposedPlacement
            )
    }

    /// The only construction of the interactive client, so every interactive start
    /// carries the configured approval origin.
    static func interactiveClient(
        configuration: BrewMDMEnrollmentConfiguration,
        signingKey: any DeviceIdentitySigningKey
    ) -> InteractiveDeviceEnrollmentClient {
        InteractiveDeviceEnrollmentClient(
            origin: configuration.origin,
            approvalOrigin: configuration.approvalOrigin,
            signingKey: signingKey,
            unixSeconds: now,
            idempotencyKey: { UUID().uuidString.lowercased() }
        )
    }

    package func releasePreauthorisedBindingAfterTerminal() async throws {
        try await ProductionBrewMDMPreauthorisedEnrollmentAuthorizer().client()
            .releasePrepareBindingAfterTerminal()
    }

    private static func now() -> UInt64 {
        let seconds = Date().timeIntervalSince1970
        return seconds >= 0 ? UInt64(seconds.rounded(.down)) : 0
    }
}

package struct ProductionBrewMDMPreauthorisedEnrollmentAuthorizer:
    PreauthorisedEnrollmentRequestAuthorizing
{
    package init() {}

    package func authorizeRequest(
        mode: PreauthorisedEnrollmentRequestMode,
        instanceId: String,
        authorizationId: String,
        proposedDeviceName: String,
        capability: Data?
    ) async throws -> Data {
        var nonce = Data(count: DeviceAuthenticationV2Limits.credentialBytes)
        let status = nonce.withUnsafeMutableBytes {
            SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!)
        }
        guard status == errSecSuccess else {
            throw EnrollmentTransportError.terminal
        }
        let requestMode: BrewMDMPreauthorisedPrepareMode = switch mode {
            case .first: .first
            case .recover: .recover
            case .reconcile: .reconcile
            }
        let request = try BrewMDMPreauthorisedPrepareRequest(
            mode: requestMode,
            instanceId: instanceId,
            authorizationId: authorizationId,
            endpointUpdateVariant: BrewMDMAgentBuild.variant.endpointUpdateVariant.rawValue,
            proposedDeviceName: proposedDeviceName,
            requestNonce: nonce,
            capability: capability
        )
        let signed = try await client().prepareSign(request)
        var value = try PreauthorisedEnrollmentProtocolV2.parseRequestSignedBytes(
            signed.signedFrames
        )
        value["signature"] = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
            signed.signatureP1363
        )
        let body = try JSONSerialization.data(
            withJSONObject: value,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )
        _ = try PreauthorisedEnrollmentProtocolV2.decodeTransport(body)
        return body
    }

    package func verifyResponse(_ response: Data) async throws -> Data {
        try await client().verifyPrepareResponse(response)
    }

    package func client() throws -> BrewMDMRootHelperDeviceIdentityClient {
        let identity = try BrewMDMSecuritySelfSigningInfoProvider().selfSigningInfo()
        return BrewMDMRootHelperDeviceIdentityClient(
            machServiceName: try BrewMDMRootHelperDeviceIdentityMachServiceName(
                BrewMDMRootHelperDeviceIdentityContract.machServiceName
            ),
            rootHelperIdentity: try BrewMDMCodeSigningIdentity(
                teamIdentifier: identity.teamIdentifier,
                bundleIdentifier: BrewMDMExecutableContract.rootHelperBundleIdentifier
            )
        )
    }
}

package protocol BrewMDMDeviceSessionMinting: Sendable {
    func mint(
        binding: BrewMDMEnrollmentBinding,
        signingKey: any DeviceIdentitySigningKey
    ) async throws -> DeviceSessionCredential
}

package struct ProductionBrewMDMDeviceSessionMinter: BrewMDMDeviceSessionMinting {
    package init() {}

    package func mint(
        binding: BrewMDMEnrollmentBinding,
        signingKey: any DeviceIdentitySigningKey
    ) async throws -> DeviceSessionCredential {
        guard let origin = URL(string: binding.origin), origin.absoluteString == binding.origin else {
            throw BrewMDMEnrollmentCustodyError.bindingConflict
        }
        let transport = try URLSessionAgentHTTPTransport(baseOrigin: origin)
        let client = DeviceSessionClient(
            instanceId: binding.instanceID,
            deviceId: binding.deviceID,
            keyId: binding.keyID,
            proofBuilder: DeviceIdentityProofBuilder(signingKey: signingKey),
            transport: transport,
            idempotencyKey: { UUID().uuidString.lowercased() }
        )
        return try await client.acquireSession()
    }
}
