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

/// How a listener checks who signed a peer. Apple calls it an error to set a requirement on one
/// connection twice, so a listener uses one of these and never both.
enum BrewMDMRootHelperPeerRequirement: Sendable {
    /// The OS checks each peer before it calls the delegate.
    case everyPeer(String)
    /// Chosen by the account that the kernel reports for the peer. Nil refuses the peer. The OS
    /// checks every message against it before the message arrives.
    case byAccount(@Sendable (BrewMDMTrustedPeerIdentity) -> String?)
}

public final class BrewMDMRootHelperListener: NSObject, NSXPCListenerDelegate {
    private let listener: NSXPCListener
    private let deviceIdentityService: Bool
    private let peerIdentitySource: any BrewMDMRootHelperPeerIdentitySourcing
    private let requirement: BrewMDMRootHelperPeerRequirement
    private let exportedObject: @Sendable (BrewMDMTrustedPeerIdentity) -> AnyObject

    public convenience init(
        machServiceName: BrewMDMRootHelperMachServiceName,
        clientIdentity: BrewMDMCodeSigningIdentity,
        exportedObject: @escaping @Sendable (BrewMDMTrustedPeerIdentity) -> AnyObject
    ) {
        self.init(
            validatedMachServiceName: machServiceName.rawValue,
            requirement: .everyPeer(clientIdentity.designatedRequirement),
            peerIdentitySource: BrewMDMSystemRootHelperPeerIdentitySource(),
            exportedObject: exportedObject
        )
    }

    /// The service account may connect as one of `clientIdentities`, and root only as `rootIdentity`.
    public convenience init(
        machServiceName: BrewMDMRootHelperDeviceIdentityMachServiceName,
        clientIdentities: BrewMDMCodeSigningIdentitySet,
        rootIdentity: BrewMDMCodeSigningIdentity,
        expectedUserIdentifier: uid_t,
        expectedGroupIdentifier: gid_t,
        exportedObject: @escaping @Sendable (BrewMDMTrustedPeerIdentity) -> AnyObject
    ) {
        self.init(
            validatedMachServiceName: machServiceName.rawValue,
            requirement: .byAccount { peer in
                Self.deviceIdentityRequirement(
                    for: peer,
                    serviceAccount: (expectedUserIdentifier, expectedGroupIdentifier),
                    serviceAccountRequirement: clientIdentities.designatedRequirement,
                    rootRequirement: rootIdentity.designatedRequirement
                )
            },
            peerIdentitySource: BrewMDMSystemRootHelperPeerIdentitySource(),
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
            requirement: .everyPeer(clientIdentity.designatedRequirement),
            peerIdentitySource: peerIdentitySource,
            exportedObject: exportedObject
        )
    }

    init(
        validatedMachServiceName machServiceName: String,
        requirement: BrewMDMRootHelperPeerRequirement,
        peerIdentitySource: any BrewMDMRootHelperPeerIdentitySourcing,
        exportedObject: @escaping @Sendable (BrewMDMTrustedPeerIdentity) -> AnyObject
    ) {
        listener = NSXPCListener(machServiceName: machServiceName)
        deviceIdentityService =
            machServiceName == BrewMDMRootHelperDeviceIdentityContract.machServiceName
        self.peerIdentitySource = peerIdentitySource
        self.requirement = requirement
        self.exportedObject = exportedObject
        super.init()
        // A peer cannot select the signer/team requirement through an XPC message.
        if case let .everyPeer(clientRequirement) = requirement {
            listener.setConnectionCodeSigningRequirement(clientRequirement)
        }
        listener.delegate = self
    }

    public func activate() {
        listener.activate()
    }

    static func deviceIdentityRequirement(
        for peer: BrewMDMTrustedPeerIdentity,
        serviceAccount: (userIdentifier: uid_t, groupIdentifier: gid_t),
        serviceAccountRequirement: String,
        rootRequirement: String
    ) -> String? {
        switch (peer.effectiveUserIdentifier, peer.effectiveGroupIdentifier) {
        case (0, 0): rootRequirement
        case (serviceAccount.userIdentifier, serviceAccount.groupIdentifier): serviceAccountRequirement
        default: nil
        }
    }

    public func listener(
        _: NSXPCListener,
        shouldAcceptNewConnection connection: NSXPCConnection
    ) -> Bool {
        let peer = peerIdentitySource.identity(for: connection)
        if case let .byAccount(choose) = requirement {
            guard let own = choose(peer) else { return false }
            connection.setCodeSigningRequirement(own)
        }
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
