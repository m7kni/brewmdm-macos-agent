import BrewMDMXPC
import Darwin
import Foundation

public enum BrewMDMRootHelperLaunchError: Error, Equatable, Sendable {
    case notRoot
    case unexpectedSelfIdentifier
}

public struct BrewMDMRootHelperLaunchConfiguration: Sendable {
    public let machServiceName: BrewMDMRootHelperMachServiceName
    public let clientIdentity: BrewMDMCodeSigningIdentity

    public static func make(
        signingInfo: any BrewMDMSelfSigningInfoProviding,
        effectiveUserIdentifier: uid_t
    ) throws -> Self {
        guard effectiveUserIdentifier == 0 else {
            throw BrewMDMRootHelperLaunchError.notRoot
        }
        let selfIdentity = try signingInfo.selfSigningInfo()
        guard selfIdentity.bundleIdentifier == BrewMDMExecutableContract.rootHelperBundleIdentifier else {
            throw BrewMDMRootHelperLaunchError.unexpectedSelfIdentifier
        }
        return try Self(
            machServiceName: BrewMDMRootHelperMachServiceName(BrewMDMExecutableContract.machServiceName),
            clientIdentity: BrewMDMCodeSigningIdentity(
                teamIdentifier: selfIdentity.teamIdentifier,
                bundleIdentifier: BrewMDMExecutableContract.cliBundleIdentifier
            )
        )
    }
}

public struct BrewMDMClosedStatusAuthorizer: BrewMDMRootHelperAuthorizing {
    public init() {}

    public func authorize(
        _: BrewMDMTrustedPeerIdentity,
        for operation: BrewMDMRootHelperOperation
    ) -> Bool {
        operation == .status
    }
}

@main
enum BrewMDMRootHelperMain {
    static func main() {
        do {
            let configuration = try BrewMDMRootHelperLaunchConfiguration.make(
                signingInfo: BrewMDMSecuritySelfSigningInfoProvider(),
                effectiveUserIdentifier: geteuid()
            )
            let service = BrewMDMRootHelperService(authorizer: BrewMDMClosedStatusAuthorizer())
            let listener = BrewMDMRootHelperListener(
                machServiceName: configuration.machServiceName,
                clientIdentity: configuration.clientIdentity
            ) { peer in
                BrewMDMRootHelperXPCService(service: service, peer: peer)
            }
            listener.activate()
            RunLoop.current.run()
        } catch {
            exit(EXIT_FAILURE)
        }
    }
}
