import BrewMDMDeviceIdentity
import BrewMDMXPC
import Foundation

package enum BrewMDMDaemonDeviceIdentityConfigurationError: Error, Equatable,
    Sendable
{
    case unexpectedSelfIdentifier
}

package final class DarwinBrewMDMDaemonDeviceIdentityKeyProvider: DeviceIdentityKeyProvider,
    Sendable
{
    private let provider: ProductionDeviceIdentityKeyProvider

    package convenience init() throws {
        try self.init(signingInfo: BrewMDMSecuritySelfSigningInfoProvider())
    }

    package convenience init(
        signingInfo: any BrewMDMSelfSigningInfoProviding
    ) throws {
        let selfIdentity = try signingInfo.selfSigningInfo()
        guard [
            BrewMDMExecutableContract.daemonBundleIdentifier,
            BrewMDMRootHelperDeviceIdentityContract.containmentBundleIdentifier,
        ].contains(selfIdentity.bundleIdentifier)
        else {
            throw BrewMDMDaemonDeviceIdentityConfigurationError
                .unexpectedSelfIdentifier
        }
        let client = BrewMDMRootHelperDeviceIdentityClient(
            machServiceName: try BrewMDMRootHelperDeviceIdentityMachServiceName(
                BrewMDMRootHelperDeviceIdentityContract.machServiceName
            ),
            rootHelperIdentity: try BrewMDMCodeSigningIdentity(
                teamIdentifier: selfIdentity.teamIdentifier,
                bundleIdentifier: BrewMDMExecutableContract.rootHelperBundleIdentifier
            )
        )
        self.init(rootHelperSigner: BrewMDMRootHelperDeviceIdentitySigningAdapter(
            client: client
        ))
    }

    package init(rootHelperSigner: any DeviceIdentityRootHelperSigning) {
        provider = ProductionDeviceIdentityKeyProvider(
            rootHelperSigner: rootHelperSigner
        )
    }

    package func loadOrCreateSigningKey() async throws -> any DeviceIdentitySigningKey {
        try await provider.loadOrCreateSigningKey()
    }
}

private struct BrewMDMRootHelperDeviceIdentitySigningAdapter:
    DeviceIdentityRootHelperSigning
{
    let client: any BrewMDMRootHelperDeviceIdentityRequesting

    func loadOrCreateDeviceIdentityPublicKeyX963() async throws -> Data {
        try await client.identity().publicKeyX963
    }

    func signDeviceIdentity(
        _ message: Data,
        purpose: DeviceIdentitySigningPurpose
    ) async throws -> Data {
        let xpcPurpose: BrewMDMRootHelperDeviceIdentitySigningPurpose
        switch purpose {
        case .deviceAuthenticationV2:
            xpcPurpose = .deviceAuthenticationV2
        case .deviceLifecycleV1:
            xpcPurpose = .deviceLifecycleV1
        case .deviceEnrollmentCommitmentV1:
            xpcPurpose = .deviceEnrollmentCommitmentV1
        case .deviceEnrollmentCommitmentV2:
            xpcPurpose = .deviceEnrollmentCommitmentV2
        case .deviceEnrollmentBindingV5:
            xpcPurpose = .deviceEnrollmentBindingV5
        case .endpointLogBatchV1:
            xpcPurpose = .endpointLogBatchV1
        case .versionLockApplicationReceiptV1:
            xpcPurpose = .versionLockApplicationReceiptV1
        }
        return try await client.sign(
            message: message,
            purpose: xpcPurpose
        ).signatureP1363
    }
}
