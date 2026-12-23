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
    /// The code signing requirement for one peer, or nil to refuse it. The listener's own
    /// requirement has already passed.
    private let peerRequirement: @Sendable (BrewMDMTrustedPeerIdentity) -> String?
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
            peerRequirement: { _ in clientIdentity.designatedRequirement },
            exportedObject: exportedObject
        )
    }

    /// The service account may connect as one of its programs, and root only as `rootIdentity`.
    public convenience init(
        machServiceName: BrewMDMRootHelperDeviceIdentityMachServiceName,
        clientIdentities: BrewMDMCodeSigningIdentitySet,
        serviceAccountIdentities: BrewMDMCodeSigningIdentitySet,
        rootIdentity: BrewMDMCodeSigningIdentity,
        expectedUserIdentifier: uid_t,
        expectedGroupIdentifier: gid_t,
        exportedObject: @escaping @Sendable (BrewMDMTrustedPeerIdentity) -> AnyObject
    ) {
        self.init(
            validatedMachServiceName: machServiceName.rawValue,
            clientRequirement: clientIdentities.designatedRequirement,
            peerIdentitySource: BrewMDMSystemRootHelperPeerIdentitySource(),
            peerRequirement: { peer in
                Self.deviceIdentityRequirement(
                    for: peer,
                    serviceAccount: (expectedUserIdentifier, expectedGroupIdentifier),
                    serviceAccountRequirement: serviceAccountIdentities.designatedRequirement,
                    rootRequirement: rootIdentity.designatedRequirement
                )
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
            peerRequirement: { _ in clientIdentity.designatedRequirement },
            exportedObject: exportedObject
        )
    }

    init(
        validatedMachServiceName machServiceName: String,
        clientRequirement: String,
        peerIdentitySource: any BrewMDMRootHelperPeerIdentitySourcing,
        peerRequirement: @escaping @Sendable (BrewMDMTrustedPeerIdentity) -> String?,
        exportedObject: @escaping @Sendable (BrewMDMTrustedPeerIdentity) -> AnyObject
    ) {
        listener = NSXPCListener(machServiceName: machServiceName)
        deviceIdentityService =
            machServiceName == BrewMDMRootHelperDeviceIdentityContract.machServiceName
        self.peerIdentitySource = peerIdentitySource
        self.peerRequirement = peerRequirement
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
        guard let requirement = peerRequirement(peer) else { return false }
        connection.setCodeSigningRequirement(requirement)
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
