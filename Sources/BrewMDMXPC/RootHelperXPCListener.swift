import Foundation

protocol BrewMDMRootHelperPeerIdentitySourcing: Sendable {
    func identity(for connection: NSXPCConnection) -> BrewMDMTrustedPeerIdentity
}

struct BrewMDMSystemRootHelperPeerIdentitySource: BrewMDMRootHelperPeerIdentitySourcing {
    init() {}

    func identity(for connection: NSXPCConnection) -> BrewMDMTrustedPeerIdentity {
        // Foundation's public NSXPC API does not expose audit_token_t. These are the
        // strongest supported, peer-bound identity properties; they are never taken
        // from an XPC argument and are deliberately not re-resolved by PID.
        BrewMDMTrustedPeerIdentity(
            effectiveUserIdentifier: connection.effectiveUserIdentifier,
            effectiveGroupIdentifier: connection.effectiveGroupIdentifier,
            processIdentifier: connection.processIdentifier,
            auditSessionIdentifier: connection.auditSessionIdentifier
        )
    }
}

public final class BrewMDMRootHelperListener: NSObject, NSXPCListenerDelegate {
    private let listener: NSXPCListener
    private let deviceIdentityService: Bool
    private let peerIdentitySource: any BrewMDMRootHelperPeerIdentitySourcing
    private let peerValidator: @Sendable (BrewMDMTrustedPeerIdentity) -> Bool
    private let exportedObject: @Sendable (BrewMDMTrustedPeerIdentity) -> AnyObject

    public convenience init(
        machServiceName: BrewMDMRootHelperMachServiceName,
        clientIdentity: BrewMDMCodeSigningIdentity,
        exportedObject: @escaping @Sendable (BrewMDMTrustedPeerIdentity) -> AnyObject
    ) {
        self.init(
            validatedMachServiceName: machServiceName.rawValue,
            clientRequirement: clientIdentity.designatedRequirement,
            peerIdentitySource: BrewMDMSystemRootHelperPeerIdentitySource(),
            peerValidator: { _ in true },
            exportedObject: exportedObject
        )
    }

    public convenience init(
        machServiceName: BrewMDMRootHelperDeviceIdentityMachServiceName,
        clientIdentities: BrewMDMCodeSigningIdentitySet,
        expectedUserIdentifier: uid_t,
        expectedGroupIdentifier: gid_t,
        exportedObject: @escaping @Sendable (BrewMDMTrustedPeerIdentity) -> AnyObject
    ) {
        self.init(
            validatedMachServiceName: machServiceName.rawValue,
            clientRequirement: clientIdentities.designatedRequirement,
            peerIdentitySource: BrewMDMSystemRootHelperPeerIdentitySource(),
            peerValidator: { peer in
                peer.effectiveUserIdentifier == expectedUserIdentifier
                    && peer.effectiveGroupIdentifier == expectedGroupIdentifier
            },
            exportedObject: exportedObject
        )
    }

    convenience init(
        machServiceName: BrewMDMRootHelperMachServiceName,
        clientIdentity: BrewMDMCodeSigningIdentity,
        peerIdentitySource: any BrewMDMRootHelperPeerIdentitySourcing,
        exportedObject: @escaping @Sendable (BrewMDMTrustedPeerIdentity) -> AnyObject
    ) {
        self.init(
            validatedMachServiceName: machServiceName.rawValue,
            clientRequirement: clientIdentity.designatedRequirement,
            peerIdentitySource: peerIdentitySource,
            peerValidator: { _ in true },
            exportedObject: exportedObject
        )
    }

    init(
        validatedMachServiceName machServiceName: String,
        clientRequirement: String,
        peerIdentitySource: any BrewMDMRootHelperPeerIdentitySourcing,
        peerValidator: @escaping @Sendable (BrewMDMTrustedPeerIdentity) -> Bool,
        exportedObject: @escaping @Sendable (BrewMDMTrustedPeerIdentity) -> AnyObject
    ) {
        listener = NSXPCListener(machServiceName: machServiceName)
        deviceIdentityService =
            machServiceName == BrewMDMRootHelperDeviceIdentityContract.machServiceName
        self.peerIdentitySource = peerIdentitySource
        self.peerValidator = peerValidator
        self.exportedObject = exportedObject
        super.init()
        // The OS checks this before it calls the delegate. A peer cannot select the
        // signer/team requirement through an XPC message.
        listener.setConnectionCodeSigningRequirement(clientRequirement)
        listener.delegate = self
    }

    public func activate() {
        listener.activate()
    }

    public func listener(
        _: NSXPCListener,
        shouldAcceptNewConnection connection: NSXPCConnection
    ) -> Bool {
        let peer = peerIdentitySource.identity(for: connection)
        guard peerValidator(peer) else { return false }
        if deviceIdentityService {
            connection.exportedInterface = NSXPCInterface(
                with: BrewMDMRootHelperDeviceIdentityXPCProtocol.self
            )
        } else {
            connection.exportedInterface = NSXPCInterface(with: BrewMDMRootHelperXPCProtocol.self)
        }
        connection.exportedObject = exportedObject(peer)
        connection.activate()
        return true
    }
}
