import BrewMDMDeviceIdentity
import BrewMDMEnrollmentTransport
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
    var presentation: EnrollmentPresentation { get }
    func provePreapproval() async throws
    func complete() async throws -> EnrollmentResult
}

extension PendingEnrollmentCapability: BrewMDMPendingEnrollment {}

package protocol BrewMDMEnrollmentStarting: Sendable {
    func begin(
        configuration: BrewMDMEnrollmentConfiguration,
        signingKey: any DeviceIdentitySigningKey
    ) async throws -> any BrewMDMPendingEnrollment
}

package struct ProductionBrewMDMEnrollmentStarter: BrewMDMEnrollmentStarting {
    package init() {}

    package func begin(
        configuration: BrewMDMEnrollmentConfiguration,
        signingKey: any DeviceIdentitySigningKey
    ) async throws -> any BrewMDMPendingEnrollment {
        let client = InteractiveDeviceEnrollmentClient(
            origin: configuration.origin,
            signingKey: signingKey,
            unixSeconds: {
                let seconds = Date().timeIntervalSince1970
                return seconds >= 0 ? UInt64(seconds.rounded(.down)) : 0
            },
            idempotencyKey: { UUID().uuidString.lowercased() }
        )
        return try await client.begin(
            proposedDeviceName: configuration.proposedDeviceName,
            proposedPlacement: configuration.proposedPlacement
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
