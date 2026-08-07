import Foundation
import Security

protocol BrewMDMDaemonStatusPeerIdentitySourcing: Sendable {
    func identity(for connection: NSXPCConnection) -> BrewMDMTrustedPeerIdentity
}

protocol BrewMDMDaemonMutationPeerAuthorizing: Sendable {
    func permitsMutation(for connection: NSXPCConnection) -> Bool
}

private struct BrewMDMSystemDaemonMutationPeerAuthorizer:
    BrewMDMDaemonMutationPeerAuthorizing
{
    let identity: BrewMDMCodeSigningIdentity

    func permitsMutation(for connection: NSXPCConnection) -> Bool {
        guard connection.processIdentifier > 0 else { return false }
        let attributes = [
            kSecGuestAttributePid: NSNumber(value: connection.processIdentifier),
        ] as CFDictionary
        var guest: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes, SecCSFlags(), &guest)
                == errSecSuccess,
              let guest
        else {
            return false
        }
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(
                identity.designatedRequirement as CFString,
                SecCSFlags(),
                &requirement
              ) == errSecSuccess,
              let requirement
        else {
            return false
        }
        return SecCodeCheckValidity(guest, SecCSFlags(), requirement) == errSecSuccess
    }
}

private struct BrewMDMDenyDaemonMutationPeerAuthorizer:
    BrewMDMDaemonMutationPeerAuthorizing
{
    func permitsMutation(for _: NSXPCConnection) -> Bool { false }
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
    private let mutationPeerAuthorizer: any BrewMDMDaemonMutationPeerAuthorizing
    private let exportedObject: @Sendable (BrewMDMTrustedPeerIdentity, Bool) -> AnyObject

    public convenience init(
        machServiceName: BrewMDMDaemonStatusMachServiceName,
        clientIdentities: BrewMDMCodeSigningIdentitySet,
        exportedObject: @escaping @Sendable (BrewMDMTrustedPeerIdentity) -> AnyObject
    ) {
        self.init(
            machServiceName: machServiceName,
            clientIdentities: clientIdentities,
            peerIdentitySource: BrewMDMSystemDaemonStatusPeerIdentitySource(),
            mutationPeerAuthorizer: BrewMDMDenyDaemonMutationPeerAuthorizer(),
            exportedObject: { peer, _ in exportedObject(peer) }
        )
    }

    public convenience init(
        machServiceName: BrewMDMDaemonStatusMachServiceName,
        clientIdentities: BrewMDMCodeSigningIdentitySet,
        mutationClientIdentity: BrewMDMCodeSigningIdentity,
        exportedObject: @escaping @Sendable (BrewMDMTrustedPeerIdentity, Bool) -> AnyObject
    ) {
        self.init(
            machServiceName: machServiceName,
            clientIdentities: clientIdentities,
            peerIdentitySource: BrewMDMSystemDaemonStatusPeerIdentitySource(),
            mutationPeerAuthorizer: BrewMDMSystemDaemonMutationPeerAuthorizer(
                identity: mutationClientIdentity
            ),
            exportedObject: exportedObject
        )
    }

    init(
        machServiceName: BrewMDMDaemonStatusMachServiceName,
        clientIdentities: BrewMDMCodeSigningIdentitySet,
        peerIdentitySource: any BrewMDMDaemonStatusPeerIdentitySourcing,
        mutationPeerAuthorizer: any BrewMDMDaemonMutationPeerAuthorizing,
        exportedObject: @escaping @Sendable (BrewMDMTrustedPeerIdentity, Bool) -> AnyObject
    ) {
        listener = NSXPCListener(machServiceName: machServiceName.rawValue)
        self.peerIdentitySource = peerIdentitySource
        self.mutationPeerAuthorizer = mutationPeerAuthorizer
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
        let permitsMutation = mutationPeerAuthorizer.permitsMutation(for: connection)
        connection.exportedInterface = NSXPCInterface(with: BrewMDMDaemonStatusXPCProtocol.self)
        connection.exportedObject = exportedObject(peer, permitsMutation)
        connection.activate()
        return true
    }
}
