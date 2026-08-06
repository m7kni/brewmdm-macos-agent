import Foundation

protocol BrewMDMDaemonStatusPeerIdentitySourcing: Sendable {
    func identity(for connection: NSXPCConnection) -> BrewMDMTrustedPeerIdentity
}

private struct BrewMDMSystemDaemonStatusPeerIdentitySource:
    BrewMDMDaemonStatusPeerIdentitySourcing
{
    func identity(for connection: NSXPCConnection) -> BrewMDMTrustedPeerIdentity {
        BrewMDMTrustedPeerIdentity(
            effectiveUserIdentifier: connection.effectiveUserIdentifier,
            effectiveGroupIdentifier: connection.effectiveGroupIdentifier,
            processIdentifier: connection.processIdentifier,
            auditSessionIdentifier: connection.auditSessionIdentifier
        )
    }
}

public final class BrewMDMDaemonStatusListener: NSObject, NSXPCListenerDelegate {
    private let listener: NSXPCListener
    private let peerIdentitySource: any BrewMDMDaemonStatusPeerIdentitySourcing
    private let exportedObject: @Sendable (BrewMDMTrustedPeerIdentity) -> AnyObject

    public convenience init(
        machServiceName: BrewMDMDaemonStatusMachServiceName,
        clientIdentities: BrewMDMCodeSigningIdentitySet,
        exportedObject: @escaping @Sendable (BrewMDMTrustedPeerIdentity) -> AnyObject
    ) {
        self.init(
            machServiceName: machServiceName,
            clientIdentities: clientIdentities,
            peerIdentitySource: BrewMDMSystemDaemonStatusPeerIdentitySource(),
            exportedObject: exportedObject
        )
    }

    init(
        machServiceName: BrewMDMDaemonStatusMachServiceName,
        clientIdentities: BrewMDMCodeSigningIdentitySet,
        peerIdentitySource: any BrewMDMDaemonStatusPeerIdentitySourcing,
        exportedObject: @escaping @Sendable (BrewMDMTrustedPeerIdentity) -> AnyObject
    ) {
        listener = NSXPCListener(machServiceName: machServiceName.rawValue)
        self.peerIdentitySource = peerIdentitySource
        self.exportedObject = exportedObject
        super.init()
        listener.setConnectionCodeSigningRequirement(clientIdentities.designatedRequirement)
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
        connection.exportedInterface = NSXPCInterface(with: BrewMDMDaemonStatusXPCProtocol.self)
        connection.exportedObject = exportedObject(peer)
        connection.activate()
        return true
    }
}
