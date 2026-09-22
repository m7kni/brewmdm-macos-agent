import BrewMDMXPC
import BrewMDMBuild
import BrewMDMDiagnostics
import BrewMDMLogging
import BrewMDMProtocol
import Darwin
import Foundation

public enum BrewMDMRootHelperLaunchError: Error, Equatable, Sendable {
    case notRoot
    case unexpectedSelfIdentifier
    case serviceAccountUnavailable
}

public struct BrewMDMRootHelperLaunchConfiguration: Sendable {
    public let machServiceName: BrewMDMRootHelperMachServiceName
    public let clientIdentity: BrewMDMCodeSigningIdentity
    public let deviceIdentityMachServiceName: BrewMDMRootHelperDeviceIdentityMachServiceName
    public let deviceIdentityClientIdentities: BrewMDMCodeSigningIdentitySet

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
            ),
            deviceIdentityMachServiceName: BrewMDMRootHelperDeviceIdentityMachServiceName(
                BrewMDMRootHelperDeviceIdentityContract.machServiceName
            ),
            deviceIdentityClientIdentities: BrewMDMCodeSigningIdentitySet(
                teamIdentifier: selfIdentity.teamIdentifier,
                bundleIdentifiers: [
                    BrewMDMExecutableContract.daemonBundleIdentifier,
                    BrewMDMRootHelperDeviceIdentityContract.containmentBundleIdentifier,
                ]
            )
        )
    }
}

public struct BrewMDMRootHelperServiceAccountIdentity: Equatable, Sendable {
    public let userIdentifier: uid_t
    public let groupIdentifier: gid_t

    public init(userIdentifier: uid_t, groupIdentifier: gid_t) {
        self.userIdentifier = userIdentifier
        self.groupIdentifier = groupIdentifier
    }
}

public protocol BrewMDMRootHelperServiceAccountIdentityResolving: Sendable {
    func resolve() throws -> BrewMDMRootHelperServiceAccountIdentity
}

public struct BrewMDMSystemRootHelperServiceAccountIdentityResolver:
    BrewMDMRootHelperServiceAccountIdentityResolving
{
    private static let accountName = "brewmdm"

    public init() {}

    public func resolve() throws -> BrewMDMRootHelperServiceAccountIdentity {
        guard let user = getpwnam(Self.accountName) else {
            throw BrewMDMRootHelperLaunchError.serviceAccountUnavailable
        }
        let userIdentifier = user.pointee.pw_uid
        let primaryGroupIdentifier = user.pointee.pw_gid
        guard let group = getgrnam(Self.accountName),
              group.pointee.gr_gid == primaryGroupIdentifier
        else {
            throw BrewMDMRootHelperLaunchError.serviceAccountUnavailable
        }
        return BrewMDMRootHelperServiceAccountIdentity(
            userIdentifier: userIdentifier,
            groupIdentifier: group.pointee.gr_gid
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
            let logger = DarwinDiagnosticsLevelLogger(
                component: .rootHelper,
                base: BrewMDMSystemEndpointLogger(),
                now: currentUnixSeconds
            )
            let configuration = try BrewMDMRootHelperLaunchConfiguration.make(
                signingInfo: BrewMDMSecuritySelfSigningInfoProvider(),
                effectiveUserIdentifier: geteuid()
            )
            let service = BrewMDMRootHelperService(
                authorizer: BrewMDMClosedStatusAuthorizer(),
                logger: logger
            )
            let statusListener = BrewMDMRootHelperListener(
                machServiceName: configuration.machServiceName,
                clientIdentity: configuration.clientIdentity
            ) { peer in
                BrewMDMRootHelperXPCService(service: service, peer: peer)
            }
            let account = try BrewMDMSystemRootHelperServiceAccountIdentityResolver().resolve()
            let deviceIdentityCustody = BrewMDMSystemKeychainDeviceIdentityCustody(
                recoveryObserver: {
                    logger.record(BrewMDMEndpointLogRecord(
                        component: .rootHelper,
                        event: .deviceIdentityKeyRecovered,
                        cause: .deviceIdentityACLRefused
                    ))
                }
            )
            let responseTrust: DarwinBrewMDMEnrollmentResponseTrustStore
            switch BrewMDMAgentBuild.variant {
            case .production:
                responseTrust = DarwinBrewMDMEnrollmentResponseTrustStore(
                    packageRoots: BrewMDMPackagedEnrollmentResponseSigningRoots.production,
                    eligibility: "production",
                    serviceAccountGroup: account.groupIdentifier
                )
            case .test:
                #if BREWMDM_BUILD_VARIANT_TEST
                responseTrust = DarwinBrewMDMEnrollmentResponseTrustStore(
                    packageRoots: BrewMDMPackagedEnrollmentResponseSigningRoots.test,
                    eligibility: "test-only",
                    serviceAccountGroup: account.groupIdentifier
                )
                #else
                preconditionFailure("test variant root helper compiled without test trust")
                #endif
            }
            let outstandingResponse = BrewMDMPreauthorisedOutstandingResponse()
            let prepareBindingStore = DarwinBrewMDMPreauthorisedPrepareBindingStore(
                serviceAccountGroup: account.groupIdentifier
            )
            let deviceIdentityService = BrewMDMRootHelperDeviceIdentityService(
                authorizer: BrewMDMClosedDeviceIdentityAuthorizer(
                    expectedUserIdentifier: account.userIdentifier,
                    expectedGroupIdentifier: account.groupIdentifier
                ),
                custody: deviceIdentityCustody,
                prepareSigner: BrewMDMPreauthorisedPrepareSigner(
                    custody: deviceIdentityCustody,
                    bindingStore: prepareBindingStore,
                    epochProvider: responseTrust,
                    outstandingResponse: outstandingResponse
                ),
                prepareVerifier: BrewMDMPreauthorisedResponseVerifier(
                    trust: responseTrust,
                    outstanding: outstandingResponse,
                    bindingStore: prepareBindingStore
                ),
                logger: logger
            )
            let deviceIdentityListener = BrewMDMRootHelperListener(
                machServiceName: configuration.deviceIdentityMachServiceName,
                clientIdentities: configuration.deviceIdentityClientIdentities,
                expectedUserIdentifier: account.userIdentifier,
                expectedGroupIdentifier: account.groupIdentifier
            ) { peer in
                BrewMDMRootHelperDeviceIdentityXPCService(
                    service: deviceIdentityService,
                    peer: peer
                )
            }
            statusListener.activate()
            deviceIdentityListener.activate()
            logger.record(BrewMDMEndpointLogRecord(
                component: .rootHelper,
                event: .rootHelperStarted
            ))
            RunLoop.current.run()
        } catch {
            exit(EXIT_FAILURE)
        }
    }
}

private func currentUnixSeconds() -> UInt64 {
    let seconds = Date().timeIntervalSince1970
    return seconds >= 0 ? UInt64(seconds.rounded(.down)) : 0
}
