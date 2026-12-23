import BrewMDMBuild
import BrewMDMDeviceIdentity
import BrewMDMEnrollmentTransport
import BrewMDMInventoryCollector
import BrewMDMProtocol
import BrewMDMReportingTransport
import Foundation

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
    func completionWasSent() async -> Bool
}

extension BrewMDMPendingEnrollment {
    package func approvalPresentation() -> EnrollmentPresentation? { nil }
    package func approvalProvenance() -> EnrollmentApprovalProvenance { .interactive }
    package func completionWasSent() async -> Bool { false }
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
    func beginManaged(
        configuration: BrewMDMEnrollmentConfiguration,
        signingKey: any DeviceIdentitySigningKey,
        token: Data
    ) async throws -> any BrewMDMPendingEnrollment

    func begin(
        configuration: BrewMDMEnrollmentConfiguration,
        signingKey: any DeviceIdentitySigningKey
    ) async throws -> any BrewMDMPendingEnrollment
}

extension BrewMDMEnrollmentStarting {
    package func beginManaged(
        configuration _: BrewMDMEnrollmentConfiguration,
        signingKey _: any DeviceIdentitySigningKey,
        token _: Data
    ) async throws -> any BrewMDMPendingEnrollment {
        throw BrewMDMEnrollmentCustodyError.enrollmentFailed
    }
}

package struct ProductionBrewMDMEnrollmentStarter: BrewMDMEnrollmentStarting {
    package init() {}

    package func begin(
        configuration: BrewMDMEnrollmentConfiguration,
        signingKey: any DeviceIdentitySigningKey
    ) async throws -> any BrewMDMPendingEnrollment {
        let client = Self.interactiveClient(configuration: configuration, signingKey: signingKey)
        return try await client.begin(
            proposedDeviceName: configuration.proposedDeviceName,
            proposedPlacement: configuration.proposedPlacement
        )
    }

    package func beginManaged(
        configuration: BrewMDMEnrollmentConfiguration,
        signingKey: any DeviceIdentitySigningKey,
        token: Data
    ) async throws -> any BrewMDMPendingEnrollment {
        let client = Self.interactiveClient(configuration: configuration, signingKey: signingKey)
        return try await client.beginManaged(
            token: token, proposedDeviceName: configuration.proposedDeviceName,
            proposedPlacement: configuration.proposedPlacement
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
            macIdentity: macIdentity(),
            unixSeconds: now,
            idempotencyKey: { UUID().uuidString.lowercased() }
        )
    }

    /// Read from the IORegistry, which needs no privilege.
    static func macIdentity() -> EnrollmentMacIdentity? {
        EnrollmentMacIdentity(serialNumber: platformSerialNumber(), hardwareUUID: platformHardwareUUID())
    }

    private static func now() -> UInt64 {
        let seconds = Date().timeIntervalSince1970
        return seconds >= 0 ? UInt64(seconds.rounded(.down)) : 0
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
