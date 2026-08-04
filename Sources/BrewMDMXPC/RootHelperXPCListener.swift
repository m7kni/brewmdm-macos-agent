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
    private let peerIdentitySource: any BrewMDMRootHelperPeerIdentitySourcing
    private let exportedObject: @Sendable (BrewMDMTrustedPeerIdentity) -> AnyObject

    public convenience init(
        machServiceName: BrewMDMRootHelperMachServiceName,
        clientIdentity: BrewMDMCodeSigningIdentity,
        exportedObject: @escaping @Sendable (BrewMDMTrustedPeerIdentity) -> AnyObject
    ) {
        self.init(
            machServiceName: machServiceName,
            clientIdentity: clientIdentity,
            peerIdentitySource: BrewMDMSystemRootHelperPeerIdentitySource(),
            exportedObject: exportedObject
        )
    }

    init(
        machServiceName: BrewMDMRootHelperMachServiceName,
        clientIdentity: BrewMDMCodeSigningIdentity,
        peerIdentitySource: any BrewMDMRootHelperPeerIdentitySourcing,
        exportedObject: @escaping @Sendable (BrewMDMTrustedPeerIdentity) -> AnyObject
    ) {
        listener = NSXPCListener(machServiceName: machServiceName.rawValue)
        self.peerIdentitySource = peerIdentitySource
        self.exportedObject = exportedObject
        super.init()
        // The OS checks this before it calls the delegate. A peer cannot select the
        // signer/team requirement through an XPC message.
        listener.setConnectionCodeSigningRequirement(clientIdentity.designatedRequirement)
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
        connection.exportedInterface = NSXPCInterface(with: BrewMDMRootHelperXPCProtocol.self)
        connection.exportedObject = exportedObject(peer)
        connection.activate()
        return true
    }
}
